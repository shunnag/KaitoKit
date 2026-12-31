import AppleArchive
import Compression
import CryptoKit
import Foundation
import Synchronization
import System

/// Apple Archive（`.aar` / `.yaa`）の reader。
///
/// 非圧縮の `AA01` / `YAA1` stream と、`ArchiveByteStream.compressionStream` / `/usr/bin/aa` が作る
/// 並列圧縮 stream（`pbze` LZFSE、`pbz4` LZ4、`pbzx` LZMA、`pbzz` Zlib、`pbzb` LZBitmap）を読む。
/// 圧縮 stream は `ArchiveByteStream.randomAccessDecompressionStream` 経由で header の位置だけを読み、
/// 本文の展開を遅延させる。
///
/// 参照: macOS SDK の公開 header（AppleArchive/AADefs.h・AAByteStream.h・AAFlagSet.h）と
/// AppleArchive.framework（2026-12-01 の判断 7 で利用を認めた）。header の解釈は framework の
/// `ArchiveHeader(withAAEncodedData:)` に任せ、ここでは field の意味づけと上限の照合、framework が trap する
/// 値の検査だけを行う。
///
/// - `DAT` を持たない通常 file は、同じ `HLC` / `CLC` / `SLC` cluster の `DAT` を持つ entry の中身を
///   共有する。共有先が無く `SIZ` が 0 より大きいとき（`aa manifest` の出力など）は一覧に出し、
///   読取は `unsupportedMethod` にする。この entry は本文を出せないので、`uncompressedSize` は nil にして
///   出力の上限に数えず、`SIZ` は `formatSpecific["declaredSize"]` に出す。
/// - `CKS` は POSIX 1003.2 の cksum（`/usr/bin/cksum` と同じ CRC）。読取の終わりに照合する。
final class AppleArchiveReader: FormatReader {
    static let rawMagics: [[UInt8]] = [
        [0x41, 0x41, 0x30, 0x31], // AA01
        [0x59, 0x41, 0x41, 0x31]  // YAA1
    ]

    /// `pbzx` を除く Apple Archive 並列圧縮 stream の署名と方式名。
    static let dedicatedCompressedMagics: [([UInt8], String)] = [
        ([0x70, 0x62, 0x7A, 0x65], "LZFSE"),    // pbze
        ([0x70, 0x62, 0x7A, 0x34], "LZ4"),      // pbz4
        ([0x70, 0x62, 0x7A, 0x7A], "Zlib"),     // pbzz
        ([0x70, 0x62, 0x7A, 0x62], "LZBitmap")  // pbzb
    ]

    static let allCompressedMagics: [([UInt8], String)] = dedicatedCompressedMagics + [
        ([0x70, 0x62, 0x7A, 0x78], "LZMA")      // pbzx
    ]

    /// AAByteStream.h: random-access 展開 stream が受け付ける block size の上限（現在 128 MiB）。
    static let maxBlockSize: UInt64 = 128 * 1_024 * 1_024
    private static let defaultAllocationCap: UInt64 = 32 * 1_024 * 1_024
    /// 検出時に先頭 block の展開へ渡す圧縮 byte の上限。これで先頭 10 byte を得られなければ判断を保留する。
    private static let probeInputLimit = 4 * 1_024 * 1_024

    /// 一覧に使う field の key。比較のたびに文字列から作り直さないよう、header の走査の前に一度だけ作る。
    private struct FieldKeys {
        let typ = ArchiveHeader.FieldKey("TYP")
        let dat = ArchiveHeader.FieldKey("DAT")
        let lnk = ArchiveHeader.FieldKey("LNK")
        let mod = ArchiveHeader.FieldKey("MOD")
        let mtm = ArchiveHeader.FieldKey("MTM")
        let uid = ArchiveHeader.FieldKey("UID")
        let gid = ArchiveHeader.FieldKey("GID")
        let hlc = ArchiveHeader.FieldKey("HLC")
        let clc = ArchiveHeader.FieldKey("CLC")
        let slc = ArchiveHeader.FieldKey("SLC")
        let siz = ArchiveHeader.FieldKey("SIZ")
        let xat = ArchiveHeader.FieldKey("XAT")
        let acl = ArchiveHeader.FieldKey("ACL")
        let sh2 = ArchiveHeader.FieldKey("SH2")
        let cks = ArchiveHeader.FieldKey("CKS")
    }

    /// 符号化された header を先頭から辿り、field の key を一つずつ確かめる。
    ///
    /// framework の parser は key の 3 byte を調べずに header を受け入れるが、Swift の `ArchiveHeader` は
    /// 制御文字（0x00〜0x1F）か ASCII でない byte を含む key の field を取り出すと trap する。field を
    /// 取り出す直前に同じ field をここで確かめ、それより前の field の誤りが先に出る順を保つ。
    private struct FieldKeyCheck {
        private let header: [UInt8]
        private var position = 6

        init(header: [UInt8]) { self.header = header }

        mutating func checkNext() throws {
            guard header.count - position >= 4 else { throw Self.undecodable }
            guard header[position..<(position + 3)].allSatisfy({ (0x20...0x7F).contains($0) }) else {
                throw KaitoError.malformed("Apple Archive entry header field key is invalid")
            }
            let valueSize: Int
            switch header[position + 3] {
            case UInt8(ascii: "*"): valueSize = 0  // flag
            case UInt8(ascii: "1"): valueSize = 1  // uint
            case UInt8(ascii: "2"): valueSize = 2
            case UInt8(ascii: "4"): valueSize = 4
            case UInt8(ascii: "8"): valueSize = 8
            case UInt8(ascii: "A"): valueSize = 2  // blob の大きさ
            case UInt8(ascii: "B"): valueSize = 4
            case UInt8(ascii: "C"): valueSize = 8
            case UInt8(ascii: "F"): valueSize = 4  // hash（CRC32・SHA-1・SHA-256・SHA-384・SHA-512）
            case UInt8(ascii: "G"): valueSize = 20
            case UInt8(ascii: "H"): valueSize = 32
            case UInt8(ascii: "I"): valueSize = 48
            case UInt8(ascii: "J"): valueSize = 64
            case UInt8(ascii: "S"): valueSize = 8  // timespec（秒だけ・秒と nanosecond）
            case UInt8(ascii: "T"): valueSize = 12
            case UInt8(ascii: "P"):                // string（16 bit の長さが先に付く）
                guard header.count - position >= 6 else { throw Self.undecodable }
                valueSize = 2 + Int(LittleEndian.uint16(header, at: position + 4))
            default:
                throw Self.undecodable
            }
            position += 4 + valueSize
        }

        /// framework が header を受け入れないときの誤り。受け入れた header をここで辿れないとき（今の framework では
        /// 起きない）も同じにする。
        static let undecodable = KaitoError.malformed("Apple Archive entry header could not be decoded")
    }

    private struct BlobRecord: Sendable {
        let offset: UInt64
        let size: UInt64
        let cksum: UInt32?
        let sha256Hex: String?
    }

    /// 一覧の 1 件と、その中身の在処。
    private enum Content: Sendable {
        case none
        case blob(BlobRecord)
        /// `DAT` が無く、同じ cluster の共有先も無い。
        case missing
    }

    /// `DAT` の無い entry の一覧上の印と、読取時の error の文。
    private static let missingDataReason = "Apple Archive entry without data (DAT)"

    /// `HLC` / `CLC` / `SLC` の cluster。種類ごとに header の最初の値だけを使う。
    private struct ClusterKey: Hashable, Sendable {
        let kind: UInt8
        let id: UInt64
    }

    private struct SharedIndex: Sendable {
        let entries: [ArchiveEntry]
        let contents: [Content]
        let isCompressed: Bool
        let blockSize: UInt64
        let decompressedLength: UInt64
    }

    let format: ArchiveFormat = .appleArchive
    var entries: [ArchiveEntry] { index.entries }
    var nameCodec: ArchiveNameEncoding? { .foundation(.utf8) }

    private let source: any ByteSource
    private let index: SharedIndex
    private let streamBox: CompressedStreamBox?

    /// 非圧縮 `AA01` / `YAA1` header の先頭 6 byte として最低限の形か（reader 内の各 header の照合用）。
    static func isRawHeader(_ prefix: [UInt8]) -> Bool {
        guard prefix.count >= 6 else { return false }
        let magic = Array(prefix[..<4])
        guard rawMagics.contains(magic) else { return false }
        let headerSize = LittleEndian.uint16(prefix, at: 4)
        return headerSize >= 6
    }

    /// 検出用の判定。magic に加え、header 長が 10 byte 以上で入力に収まり、最初の field の key が
    /// 英大文字・数字 3 文字 + 型文字（英大文字・数字・`*`）であることを求める（実際の書庫は `TYP1` で始まる）。
    static func isPlausibleRawArchive(_ prefix: [UInt8], sourceLength: UInt64) -> Bool {
        guard prefix.count >= 10, isRawHeader(prefix) else { return false }
        let headerSize = UInt64(LittleEndian.uint16(prefix, at: 4))
        guard headerSize >= 10, headerSize <= sourceLength else { return false }
        func keyCharacter(_ byte: UInt8) -> Bool { (0x41...0x5A).contains(byte) || (0x30...0x39).contains(byte) }
        return keyCharacter(prefix[6]) && keyCharacter(prefix[7]) && keyCharacter(prefix[8])
            && (keyCharacter(prefix[9]) || prefix[9] == 0x2A)
    }

    /// `pbze` / `pbz4` / `pbzz` / `pbzb` の magic と 12 byte の header がそろっているか（block size は問わない）。
    static func hasDedicatedCompressedMagic(_ prefix: [UInt8]) -> Bool {
        prefix.count >= 12 && dedicatedCompressedMagics.contains { $0.0 == Array(prefix[..<4]) }
    }

    /// 並列圧縮 stream の 12 byte header（magic + big-endian の block size）なら方式名を返す。
    static func compressedStreamName(_ prefix: [UInt8]) -> String? {
        guard prefix.count >= 12 else { return nil }
        let magic = Array(prefix[..<4])
        guard let match = allCompressedMagics.first(where: { $0.0 == magic }) else { return nil }
        let blockSize = BigEndian.uint64(prefix, at: 4)
        return blockSize > 0 && blockSize <= maxBlockSize ? match.1 : nil
    }

    enum CompressedProbe: Equatable {
        /// 先頭 block の展開結果が Apple Archive の header。
        case archive
        /// 展開できたが Apple Archive ではない（pbzx の cpio payload など）。
        case notArchive
        /// 先頭 block を上限内で展開できず判断できない。
        case undecided
    }

    /// 並列圧縮 stream の先頭 block だけを展開し、先頭 10 byte が Apple Archive の header か調べる。
    /// stream 全体の索引は作らない。`pbzx` は KaitoKit の XZ decoder を `ReadLimits` の辞書上限で使い、
    /// 他の方式は Apple Compression の streaming decoder に高々 `probeInputLimit` byte を渡す。
    static func probeCompressedStream(source: any ByteSource, prefix: [UInt8], limits: ReadLimits) -> CompressedProbe {
        guard let name = compressedStreamName(prefix), source.length >= 28,
              let blockHeader = try? readByteRange(source: source, offset: 12, count: 16) else {
            return .undecided
        }
        let blockSize = BigEndian.uint64(prefix, at: 4)
        let rawSize = BigEndian.uint64(blockHeader, at: 0)
        let packedSize = BigEndian.uint64(blockHeader, at: 8)
        guard rawSize > 0, rawSize <= blockSize, packedSize > 0, packedSize <= source.length - 28 else {
            return .undecided
        }
        guard rawSize >= 10 else { return .notArchive }
        let head: [UInt8]?
        if packedSize == rawSize {
            head = try? readByteRange(source: source, offset: 28, count: 10)
        } else if name == "LZMA" {
            head = try? probeHead(XZDecompressor(
                source: BoundedByteSource(source: source, baseOffset: 28, length: packedSize), limits: limits
            ))
        } else if name == "Zlib" {
            // pbzz の block は zlib 形式（2 byte の header 付き）。
            head = try? probeHead(DeflateDecompressor(
                source: source, offset: 28, compressedSize: packedSize, zlibWrapped: true
            ))
        } else if name == "LZBitmap" {
            // LZBitmap は streaming の展開に対応しないので、block 全体（高々 probeInputLimit）を一括で展開し、
            // 出力は先頭 10 byte で打ち切る。
            head = probeBuffer(source: source, length: packedSize, algorithm: COMPRESSION_LZBITMAP)
        } else {
            let algorithm = name == "LZFSE" ? COMPRESSION_LZFSE : COMPRESSION_LZ4
            head = probeCompression(source: source, length: packedSize, algorithm: algorithm)
        }
        guard let head, head.count == 10 else { return .undecided }
        return isPlausibleRawArchive(head, sourceLength: .max) ? .archive : .notArchive
    }

    private static func probeHead(_ decoder: any Decompressor) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 10)
        var produced = 0
        while produced < 10 {
            let count = try output.withUnsafeMutableBytes { buffer in
                try decoder.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[produced...]))
            }
            if count == 0 { break }
            produced += count
        }
        return Array(output[..<produced])
    }

    private static func probeBuffer(source: any ByteSource, length: UInt64, algorithm: compression_algorithm) -> [UInt8]? {
        guard length <= UInt64(probeInputLimit),
              let input = try? readByteRange(source: source, offset: 28, count: Int(length)) else { return nil }
        var output = [UInt8](repeating: 0, count: 10)
        let count = input.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                compression_decode_buffer(dst.baseAddress!, dst.count, src.baseAddress!, src.count, nil, algorithm)
            }
        }
        return Array(output[..<count])
    }

    private static func probeCompression(source: any ByteSource, length: UInt64, algorithm: compression_algorithm) -> [UInt8]? {
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil
        )
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(&stream) }
        let total = Int(min(length, UInt64(probeInputLimit)))
        guard let input = try? readByteRange(source: source, offset: 28, count: total) else { return nil }
        var output = [UInt8](repeating: 0, count: 10)
        let status = input.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                stream.src_ptr = src.baseAddress!
                stream.src_size = src.count
                stream.dst_ptr = dst.baseAddress!
                stream.dst_size = dst.count
                return compression_stream_process(&stream, total == Int(length) ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
            }
        }
        guard status != COMPRESSION_STATUS_ERROR else { return nil }
        return Array(output[..<(10 - stream.dst_size)])
    }

    init(source: any ByteSource, options: ReaderOptions) throws {
        let limits = options.limits
        guard source.length >= 6 else { throw KaitoError.truncated }
        let prefixCount = try Checked.toInt(min(source.length, 12))
        let prefix = try readByteRange(source: source, offset: 0, count: prefixCount)

        let compressionName: String?
        let isCompressed: Bool
        var blockSize: UInt64 = 0
        if Self.isRawHeader(prefix) {
            compressionName = nil
            isCompressed = false
        } else if prefix.count >= 4, let match = Self.allCompressedMagics.first(where: { $0.0 == Array(prefix[..<4]) }) {
            guard prefix.count >= 12 else { throw KaitoError.truncated }
            blockSize = BigEndian.uint64(prefix, at: 4)
            try Self.checkBlockSize(blockSize, limits: limits)
            compressionName = match.1
            isCompressed = true
        } else {
            throw KaitoError.unsupportedFormat
        }

        let box: CompressedStreamBox?
        let decompressedLength: UInt64
        if isCompressed {
            let opened = try Self.openStream(source: source, options: options)
            decompressedLength = opened.length
            box = opened
        } else {
            decompressedLength = source.length
            box = nil
        }

        // 展開後の長さを絶対上限と入力比の上限（expansionLimit）の小さい方と照合する。
        try Checked.size(decompressedLength, limit: options.outputLimit(forInputBytes: source.length))

        let readAt: (UInt64, Int) throws -> [UInt8] = { offset, count in
            if let box {
                return try box.readRange(offset: offset, count: count)
            }
            return try readByteRange(source: source, offset: offset, count: count)
        }

        let methodLabel = compressionName.map { "Apple Archive (\($0))" } ?? "Apple Archive (raw)"
        // header は entry ごとに 1 個。一覧から省く root directory・metadata header の分を
        // maxMetadataRecordCount で見込む（RAR5QuickOpen と同じ形）。
        let maximumHeaders = try Checked.add(
            UInt64(max(0, limits.maxEntryCount)), UInt64(max(0, limits.maxMetadataRecordCount))
        )

        /// header 1 件分の解析結果。DAT の無い file の中身は全 header を読んだ後で決める。
        struct Draft {
            let rawNameBytes: [UInt8]
            let name: String
            let components: [String]
            let kind: EntryKind
            let modificationDate: Date?
            let posixPermissions: UInt16?
            let specific: [String: String]
            let blob: BlobRecord?
            /// 通常 file の cluster（種類ごとに高々 1 個）。
            let clusters: [ClusterKey]
            let declaredSize: UInt64?
            let cksum: UInt32?
            let sha256Hex: String?
        }
        let keys = FieldKeys()
        var drafts: [Draft] = []
        var metadataBytes: UInt64 = 0
        var offset: UInt64 = 0
        var headerCount: UInt64 = 0

        while offset < decompressedLength {
            try checkCancellation(every: Int(truncatingIfNeeded: headerCount))
            headerCount += 1
            guard headerCount <= maximumHeaders else {
                throw KaitoError.limitExceeded("Apple Archive header count")
            }
            guard try Checked.add(offset, 6) <= decompressedLength else { throw KaitoError.truncated }
            let head = try readAt(offset, 6)
            guard Self.isRawHeader(head) else {
                throw KaitoError.malformed("Apple Archive entry header signature is invalid")
            }
            let headerLength = Int(LittleEndian.uint16(head, at: 4))
            guard try Checked.add(offset, UInt64(headerLength)) <= decompressedLength else {
                throw KaitoError.truncated
            }
            let headerBytes = try readAt(offset, headerLength)
            guard let header = headerBytes.withUnsafeBufferPointer({ ArchiveHeader(withAAEncodedData: $0) }) else {
                throw FieldKeyCheck.undecodable
            }

            // blob 領域を header 内の定義順に走査し、DAT 位置と次 header 位置を確定する。
            var cursor = try Checked.add(offset, UInt64(headerLength))
            var dataOffset: UInt64?
            var dataSize: UInt64 = 0
            var hasXattr = false
            var hasACL = false
            var linkPath: String?
            var hardLinkCluster: UInt64?
            var cloneCluster: UInt64?
            var sameContentCluster: UInt64?
            var declaredSize: UInt64?
            var posixMode: UInt16?
            var modDate: Date?
            var uid: UInt64?
            var gid: UInt64?
            var expectedCksum: UInt32?
            var expectedSHA256: String?

            var keyCheck = FieldKeyCheck(header: headerBytes)
            for index in header.indices {
                try keyCheck.checkNext()
                switch header[index] {
                case let .blob(key, size, _):
                    let next = try Checked.add(cursor, size)
                    guard next <= decompressedLength else { throw KaitoError.truncated }
                    if key == keys.dat {
                        dataOffset = cursor
                        dataSize = size
                    } else if key == keys.xat {
                        hasXattr = true
                    } else if key == keys.acl {
                        hasACL = true
                    }
                    cursor = next
                case let .string(key, value):
                    if key == keys.lnk { linkPath = value }
                case let .uint(key, value):
                    if key == keys.mod { posixMode = UInt16(value & 0o7777) }
                    else if key == keys.uid { uid = value }
                    else if key == keys.gid { gid = value }
                    else if key == keys.siz { declaredSize = value }
                    else if key == keys.hlc { hardLinkCluster = hardLinkCluster ?? value }
                    else if key == keys.clc { cloneCluster = cloneCluster ?? value }
                    else if key == keys.slc { sameContentCluster = sameContentCluster ?? value }
                case let .timespec(key, value):
                    if key == keys.mtm {
                        let seconds = Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000.0
                        modDate = Date(timeIntervalSince1970: seconds)
                    }
                case let .hash(key, hashFunction, bytes):
                    if key == keys.sh2, hashFunction == .sha256, bytes.count == 32 {
                        expectedSHA256 = HexEncoding.lowercase(bytes)
                    } else if key == keys.cks, hashFunction == .crc32, bytes.count == 4 {
                        // AADefs.h: POSIX 1003.2-1992 の 32 bit CRC。little-endian で格納される。
                        expectedCksum = LittleEndian.uint32(Array(bytes), at: 0)
                    }
                case .flag:
                    break
                @unknown default:
                    break
                }
            }
            offset = cursor

            let entryType = try Self.entryType(of: header, key: keys.typ)
            let rawPath = header.entryPath?.string ?? ""
            // `/usr/bin/aa archive -d dir` が先頭に出力する空 path の root directory と metadata entry は一覧から省く。
            if entryType == .metadata || (entryType == .directory && rawPath.isEmpty) {
                metadataBytes = try Checked.add(metadataBytes, UInt64(headerLength))
                try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)
                continue
            }

            guard drafts.count < limits.maxEntryCount else {
                throw KaitoError.limitExceeded("archive entry count")
            }

            let kind: EntryKind
            switch entryType {
            case .regularFile: kind = .file
            case .directory: kind = .directory
            case .link: kind = .symlink
            default: kind = .other
            }

            let trimmedPath = rawPath.hasPrefix("/") ? String(rawPath.drop(while: { $0 == "/" })) : rawPath
            let components = try ArchivePath.components(
                of: trimmedPath,
                limit: limits.maxPathComponentCount,
                label: "Apple Archive path component count"
            )
            guard !components.isEmpty else {
                throw KaitoError.malformed("Apple Archive entry path is empty")
            }
            let normalizedName = kind == .directory ? components.joined(separator: "/") + "/" : components.joined(separator: "/")
            let rawNameBytes = Array(normalizedName.utf8)

            var specific: [String: String] = [:]
            if let compressionName { specific["appleArchiveCompression"] = compressionName }
            if let uid { specific["uid"] = String(uid) }
            if let gid { specific["gid"] = String(gid) }
            if hasXattr { specific["hasExtendedAttributes"] = "true" }
            if hasACL { specific["hasACL"] = "true" }
            if let hardLinkCluster { specific["hardLinkCluster"] = String(hardLinkCluster) }
            if let expectedSHA256 { specific["sha256"] = expectedSHA256 }

            if kind == .symlink, let target = linkPath {
                try ArchivePath.validateComponentCount(
                    of: target,
                    limit: limits.maxPathComponentCount,
                    label: "Apple Archive symlink target component count"
                )
                specific["linkPath"] = target
            }

            var entryCost = try Checked.add(UInt64(headerLength), 256 + 64)
            entryCost = try Checked.add(entryCost, UInt64(rawNameBytes.count))
            entryCost = try Checked.add(entryCost, Checked.mul(UInt64(components.count), UInt64(MemoryLayout<String>.stride)))
            for component in components { entryCost = try Checked.add(entryCost, UInt64(component.utf8.count)) }
            for (k, v) in specific { entryCost = try Checked.add(entryCost, Checked.add(UInt64(k.utf8.count), UInt64(v.utf8.count))) }
            metadataBytes = try Checked.add(metadataBytes, entryCost)
            try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)

            let clusters = kind == .file ? [
                hardLinkCluster.map { ClusterKey(kind: 0, id: $0) },
                cloneCluster.map { ClusterKey(kind: 1, id: $0) },
                sameContentCluster.map { ClusterKey(kind: 2, id: $0) },
            ].compactMap { $0 } : []
            let blob = kind == .file ? dataOffset.map {
                BlobRecord(offset: $0, size: dataSize, cksum: expectedCksum, sha256Hex: expectedSHA256)
            } : nil
            drafts.append(Draft(
                rawNameBytes: rawNameBytes, name: normalizedName, components: components, kind: kind,
                modificationDate: modDate, posixPermissions: posixMode, specific: specific, blob: blob,
                clusters: clusters, declaredSize: declaredSize,
                cksum: expectedCksum, sha256Hex: expectedSHA256
            ))
        }

        // DAT を持つ通常 file を cluster ごとに覚え（最初の 1 件）、DAT の無い file は同じ cluster の中身を
        // 共有する（AA_FLAG_ARCHIVE_DEDUPLICATE_DAT で書いた書庫は cluster の 1 件だけが DAT を持つ）。
        var clusterBlobs: [ClusterKey: BlobRecord] = [:]
        for draft in drafts {
            guard let blob = draft.blob else { continue }
            for cluster in draft.clusters where clusterBlobs[cluster] == nil {
                clusterBlobs[cluster] = blob
            }
        }

        var entries: [ArchiveEntry] = []
        var contents: [Content] = []
        entries.reserveCapacity(drafts.count)
        contents.reserveCapacity(drafts.count)
        var totalUncompressed: UInt64 = 0
        for draft in drafts {
            var specific = draft.specific
            let content: Content
            var size: UInt64? = 0
            if draft.kind != .file {
                content = .none
            } else if let blob = draft.blob {
                // 空の DAT も CKS / SH2 があれば照合する。
                size = blob.size
                content = blob.size > 0 || blob.cksum != nil || blob.sha256Hex != nil ? .blob(blob) : .none
            } else if let shared = draft.clusters.lazy.compactMap({ clusterBlobs[$0] })
                .first(where: { shared in draft.declaredSize.map { $0 == shared.size } ?? true }) {
                // SIZ と大きさの合う共有先を使い、自分の CKS / SH2 があればそれで照合する。
                size = shared.size
                content = .blob(BlobRecord(
                    offset: shared.offset, size: shared.size,
                    cksum: draft.cksum ?? shared.cksum, sha256Hex: draft.sha256Hex ?? shared.sha256Hex
                ))
            } else if draft.declaredSize == 0 || (draft.declaredSize == nil && draft.clusters.isEmpty) {
                // 中身の無い空 file。CKS / SH2 があれば空の入力に対して照合する。
                content = draft.cksum != nil || draft.sha256Hex != nil
                    ? .blob(BlobRecord(offset: 0, size: 0, cksum: draft.cksum, sha256Hex: draft.sha256Hex))
                    : .none
            } else {
                // SIZ が 0 より大きいのに DAT も共有先も無い（aa manifest の出力など）。本文を出せないので
                // 大きさは不明として出力の上限に数えず、SIZ は formatSpecific に残す。
                size = nil
                if let declared = draft.declaredSize { specific["declaredSize"] = String(declared) }
                specific["unsupported"] = Self.missingDataReason
                content = .missing
            }
            if let size {
                try Checked.size(size, limit: limits.maxEntrySize)
                totalUncompressed = try Checked.add(totalUncompressed, size)
                try Checked.size(totalUncompressed, limit: limits.maxTotalUncompressedSize)
            }
            entries.append(ArchiveEntry(
                index: entries.count,
                rawName: RawName(bytes: draft.rawNameBytes, declaredEncoding: .utf8, isDirectoryHint: draft.kind == .directory),
                name: draft.name,
                pathComponents: draft.components,
                kind: draft.kind,
                uncompressedSize: size,
                // DAT を共有する file と中身の無い file は自分の圧縮 byte を持たない。
                compressedSize: isCompressed ? nil : (draft.kind == .file && draft.blob == nil && size != 0 ? nil : size),
                modificationDate: draft.modificationDate,
                posixPermissions: draft.posixPermissions,
                isEncrypted: false,
                solidGroup: -1,
                crc32: nil,
                methodDescription: methodLabel,
                formatSpecific: specific
            ))
            contents.append(content)
        }

        self.source = source
        self.index = SharedIndex(
            entries: entries,
            contents: contents,
            isCompressed: isCompressed,
            blockSize: blockSize,
            decompressedLength: decompressedLength
        )
        self.streamBox = box
    }

    /// `ArchiveHeader.entryType` と同じ値。あちらは TYP の値を UInt32 に変えるときに trap するので、
    /// 収まらない値は malformed にする。
    private static func entryType(
        of header: ArchiveHeader, key: ArchiveHeader.FieldKey
    ) throws -> ArchiveHeader.EntryType? {
        guard case let .uint(_, value)? = header.field(forKey: key) else { return nil }
        guard let rawValue = UInt32(exactly: value) else {
            throw KaitoError.malformed("Apple Archive entry type is invalid")
        }
        return ArchiveHeader.EntryType(rawValue: rawValue)
    }

    private init(source: any ByteSource, index: SharedIndex, streamBox: CompressedStreamBox?) {
        self.source = source
        self.index = index
        self.streamBox = streamBox
    }

    func reopened(options: ReaderOptions) throws -> sending (any FormatReader)? {
        // 新しい options の復号並列数・辞書上限で展開 stream を開き直す（ZipReader / SevenZipReader と同じ）。
        guard index.isCompressed else {
            return AppleArchiveReader(source: source, index: index, streamBox: nil)
        }
        try Self.checkBlockSize(index.blockSize, limits: options.limits)
        let reopenedBox = try Self.openStream(source: source, options: options)
        guard reopenedBox.length == index.decompressedLength else {
            throw KaitoError.malformed("Apple Archive stream length changed on reopen")
        }
        return AppleArchiveReader(source: source, index: index, streamBox: reopenedBox)
    }

    /// block size は 1 以上、framework の上限（128 MiB）以下、`maxDictionarySize`（16 MiB 未満なら 16 MiB。
    /// `PbzxHeader` と同じ）以下。framework は block size に応じて上限の要求を超えて確保しうるため、
    /// 呼出側の辞書上限をここで照合する。
    private static func checkBlockSize(_ blockSize: UInt64, limits: ReadLimits) throws {
        guard blockSize > 0 else { throw KaitoError.malformed("Apple Archive block size is invalid") }
        guard blockSize <= maxBlockSize else {
            throw KaitoError.unsupportedMethod("Apple Archive block size \(blockSize) exceeds 128 MiB")
        }
        try Checked.size(blockSize, limit: max(limits.maxDictionarySize, 16 * 1_024 * 1_024))
    }

    private static func openStream(source: any ByteSource, options: ReaderOptions) throws -> CompressedStreamBox {
        let allocationLimit = Int(min(max(options.limits.maxDictionarySize, 4 * 1_024 * 1_024), defaultAllocationCap))
        return try CompressedStreamBox(
            source: source, allocationLimit: allocationLimit, threadCount: max(1, options.resolvedDecodeThreads)
        )
    }

    func stream(for entry: ArchiveEntry, limits: ReadLimits) throws -> EntryStream {
        let idx = try recordIndex(of: entry, label: "appleArchive")
        let blob: BlobRecord
        switch index.contents[idx] {
        case .none:
            return try EntryStream.empty(entryIndex: entry.index, limits: limits)
        case .missing:
            throw KaitoError.unsupportedMethod(Self.missingDataReason)
        case let .blob(record):
            blob = record
        }
        var decoder: any Decompressor
        if let streamBox {
            decoder = AppleArchiveBlobDecompressor(box: streamBox, offset: blob.offset, length: blob.size)
        } else {
            decoder = try CopyDecompressor(source: source, offset: blob.offset, compressedSize: blob.size)
        }
        var checks: [() throws -> Void] = []
        if let expected = blob.cksum {
            let cksum = POSIXCksumDecompressor(decoder)
            decoder = cksum
            checks.append {
                guard cksum.value == expected else { throw KaitoError.checksumMismatch(entry: entry.index) }
            }
        }
        if let sha256 = blob.sha256Hex {
            let hashing = HashingDecompressor<SHA256>(decoder)
            decoder = hashing
            checks.append {
                guard hashing.hexDigest == sha256 else { throw KaitoError.checksumMismatch(entry: entry.index) }
            }
        }
        guard !checks.isEmpty else {
            return try EntryStream(
                decompressor: decoder, length: blob.size, expectedCRC32: nil, entryIndex: entry.index, limits: limits
            )
        }
        return try EntryStream(
            decompressor: decoder,
            length: blob.size,
            expectedCRC32: nil,
            entryIndex: entry.index,
            limits: limits,
            completionCheck: { for check in checks { try check() } }
        )
    }
}

/// POSIX 1003.2-1992 の 32 bit CRC（`cksum`）。多項式 0x04C11DB7 を最上位 bit から当て、最後に長さを
/// 下位 byte から（必要な byte 数だけ）足して補数をとる。Apple Archive の `CKS` field（AADefs.h の
/// AA_HASH_FUNCTION_CRC32）はこの値を little-endian で持つ。
struct POSIXCksum {
    /// 256 件ずつ 8 段。n 段目は、その byte の後に 0 が n byte 続いたときの値（CRC16XModem と同じ並び）。
    private static let tables: [UInt32] = {
        var tables = [UInt32](repeating: 0, count: 8 * 256)
        for byte in 0..<256 {
            var crc = UInt32(byte) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 }
            tables[byte] = crc
        }
        for index in 256..<tables.count {
            let previous = tables[index - 256]
            tables[index] = (previous << 8) ^ tables[Int(previous >> 24)]
        }
        return tables
    }()

    private var crc: UInt32 = 0
    private var length: UInt64 = 0

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        crc = Self.tables.withUnsafeBufferPointer { table in
            var crc = crc
            var position = 0
            while position <= bytes.count - 8 {
                let first = Int(bytes[position]) ^ Int(crc >> 24)
                let second = Int(bytes[position + 1]) ^ Int((crc >> 16) & 255)
                let third = Int(bytes[position + 2]) ^ Int((crc >> 8) & 255)
                let fourth = Int(bytes[position + 3]) ^ Int(crc & 255)
                let upper = table[1792 + first] ^ table[1536 + second]
                let middle = table[1280 + third] ^ table[1024 + fourth]
                let lower = table[768 + Int(bytes[position + 4])] ^ table[512 + Int(bytes[position + 5])]
                let tail = table[256 + Int(bytes[position + 6])] ^ table[Int(bytes[position + 7])]
                crc = upper ^ middle ^ lower ^ tail
                position += 8
            }
            while position < bytes.count {
                crc = (crc << 8) ^ table[Int((crc >> 24) ^ UInt32(bytes[position]))]
                position += 1
            }
            return crc
        }
        length &+= UInt64(bytes.count)
    }

    var value: UInt32 {
        let table = Self.tables
        var result = crc
        var remaining = length
        while remaining != 0 {
            result = (result << 8) ^ table[Int((result >> 24) ^ UInt32(remaining & 0xFF))]
            remaining >>= 8
        }
        return ~result
    }
}

private final class POSIXCksumDecompressor: Decompressor {
    private let decoder: any Decompressor
    private var cksum = POSIXCksum()

    init(_ decoder: any Decompressor) { self.decoder = decoder }

    var isFinished: Bool { decoder.isFinished }
    var value: UInt32 { cksum.value }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let count = try decoder.read(into: buffer)
        guard count >= 0, count <= buffer.count else { throw KaitoError.malformed("decoder byte count") }
        cksum.update(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
        return count
    }
}

/// `any ByteSource` を AppleArchive の `ArchiveByteStreamProtocol` へ橋渡しする adapter。
/// framework は worker thread から pread を呼びうるので、可変状態は Mutex で守る。
private final class ByteSourceArchiveStream: ArchiveByteStreamProtocol {
    private struct State {
        var cursor: Int64 = 0
        var closed = false
        var lastError: (any Error)?
    }

    private let source: any ByteSource
    private let state = Mutex(State())

    init(source: any ByteSource) {
        self.source = source
    }

    var lastError: (any Error)? { state.withLock { $0.lastError } }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let cursor = try state.withLock { state -> Int64 in
            guard !state.closed else { throw ArchiveError.ioError }
            return state.cursor
        }
        let count = try read(into: buffer, atOffset: cursor)
        state.withLock { $0.cursor = cursor + Int64(count) }
        return count
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, atOffset offset: Int64) throws -> Int {
        let closed = state.withLock { $0.closed }
        guard !closed, offset >= 0 else { throw ArchiveError.ioError }
        guard !buffer.isEmpty else { return 0 }
        let uOffset = UInt64(offset)
        guard uOffset < source.length else { return 0 }
        let available = min(UInt64(buffer.count), source.length - uOffset)
        let target = UnsafeMutableRawBufferPointer(rebasing: buffer[..<Int(available)])
        do {
            return try source.read(into: target, at: uOffset)
        } catch {
            state.withLock { $0.lastError = error }
            throw ArchiveError.ioError
        }
    }

    func write(from buffer: UnsafeRawBufferPointer) throws -> Int {
        throw ArchiveError.ioError
    }

    func write(from buffer: UnsafeRawBufferPointer, atOffset offset: Int64) throws -> Int {
        throw ArchiveError.ioError
    }

    func seek(toOffset offset: Int64, relativeTo origin: FileDescriptor.SeekOrigin) throws -> Int64 {
        let length = source.length
        return try state.withLock { state -> Int64 in
            guard !state.closed else { throw ArchiveError.ioError }
            let base: Int64
            switch origin {
            case .start: base = 0
            case .current: base = state.cursor
            case .end:
                guard length <= UInt64(Int64.max) else { throw ArchiveError.ioError }
                base = Int64(length)
            default:
                throw ArchiveError.invalidValue
            }
            let (next, overflow) = base.addingReportingOverflow(offset)
            guard !overflow, next >= 0 else { throw ArchiveError.invalidValue }
            state.cursor = next
            return next
        }
    }

    func cancel() {
        state.withLock { $0.closed = true }
    }

    func close() throws {
        state.withLock { $0.closed = true }
    }
}

/// 並列圧縮 Apple Archive（`pbz*`）の random-access 展開 stream を保持し、安全に pread する。
private final class CompressedStreamBox {
    private let adapter: ByteSourceArchiveStream
    private let sourceStream: ArchiveByteStream
    private let decompressor: ArchiveByteStream
    let length: UInt64

    /// `threadCount` は ReaderOptions の復号並列数。framework はメモリに応じてさらに減らしうる。
    init(source: any ByteSource, allocationLimit: Int, threadCount: Int) throws {
        let adapter = ByteSourceArchiveStream(source: source)
        guard let sourceStream = ArchiveByteStream.customStream(instance: adapter) else {
            throw KaitoError.malformed("Apple Archive could not open source byte stream")
        }
        guard let decompressor = ArchiveByteStream.randomAccessDecompressionStream(
            readingFrom: sourceStream,
            allocationLimit: allocationLimit,
            threadCount: max(1, threadCount)
        ) else {
            try? sourceStream.close()
            if let error = adapter.lastError { throw error }
            throw KaitoError.malformed("Apple Archive compressed stream is invalid or truncated")
        }
        do {
            let total = try decompressor.seek(toOffset: 0, relativeTo: .end)
            guard total >= 0 else { throw KaitoError.malformed("Apple Archive stream length is negative") }
            self.adapter = adapter
            self.sourceStream = sourceStream
            self.decompressor = decompressor
            self.length = UInt64(total)
        } catch {
            try? decompressor.close()
            try? sourceStream.close()
            if let underlying = adapter.lastError { throw underlying }
            throw KaitoError.malformed("Apple Archive compressed stream could not be indexed")
        }
    }

    deinit {
        try? decompressor.close()
        try? sourceStream.close()
    }

    func readRange(offset: UInt64, count: Int) throws -> [UInt8] {
        guard count >= 0 else { throw KaitoError.malformed("negative Apple Archive range") }
        let end = try Checked.add(offset, UInt64(count))
        guard end <= length else { throw KaitoError.truncated }
        guard count > 0 else { return [] }
        return try [UInt8](unsafeUninitializedCapacity: count) { storage, initializedCount in
            while initializedCount < count {
                let currentOffset = try Checked.add(offset, UInt64(initializedCount))
                guard currentOffset <= UInt64(Int64.max) else { throw KaitoError.malformed("Apple Archive offset overflow") }
                let bytes = UnsafeMutableRawBufferPointer(storage)
                let slice = UnsafeMutableRawBufferPointer(rebasing: bytes[initializedCount..<count])
                let actual: Int
                do {
                    actual = try decompressor.read(into: slice, atOffset: Int64(currentOffset))
                } catch {
                    if let underlying = adapter.lastError { throw underlying }
                    throw KaitoError.malformed("Apple Archive stream read failed")
                }
                guard actual > 0, actual <= count - initializedCount else {
                    throw KaitoError.truncated
                }
                initializedCount += actual
            }
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        guard offset <= UInt64(Int64.max) else { throw KaitoError.malformed("Apple Archive offset overflow") }
        do {
            return try decompressor.read(into: buffer, atOffset: Int64(offset))
        } catch {
            if let underlying = adapter.lastError { throw underlying }
            throw KaitoError.malformed("Apple Archive stream read failed")
        }
    }
}

private final class AppleArchiveBlobDecompressor: Decompressor {
    private let box: CompressedStreamBox
    private var cursor: UInt64
    private let endOffset: UInt64
    private(set) var isFinished: Bool

    init(box: CompressedStreamBox, offset: UInt64, length: UInt64) {
        self.box = box
        self.cursor = offset
        self.endOffset = offset + length
        self.isFinished = length == 0
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !isFinished, !buffer.isEmpty else { return 0 }
        let remaining = endOffset - cursor
        guard remaining > 0 else {
            isFinished = true
            return 0
        }
        let toRead = Int(min(UInt64(buffer.count), remaining))
        let slice = UnsafeMutableRawBufferPointer(rebasing: buffer[..<toRead])
        let actual = try box.read(into: slice, at: cursor)
        guard actual > 0, actual <= toRead else { throw KaitoError.truncated }
        cursor += UInt64(actual)
        if cursor == endOffset { isFinished = true }
        return actual
    }
}
