import AppleArchive
import CryptoKit
import Foundation
import System

/// Apple Archive（`.aar` / `.yaa`）の reader。
///
/// 非圧縮の `AA01` / `YAA1` stream と、`ArchiveByteStream.compressionStream` / `/usr/bin/aa` が作る
/// 並列圧縮 stream（`pbze` LZFSE、`pbz4` LZ4、`pbzx` LZMA、`pbzz` Zlib、`pbzb` LZBitmap）を読む。
/// 圧縮 stream は `ArchiveByteStream.randomAccessDecompressionStream` 経由で header の位置だけを読み、
/// 本文の展開を遅延させる。
final class AppleArchiveReader: FormatReader {
    static let rawMagics: [[UInt8]] = [
        [0x41, 0x41, 0x30, 0x31], // AA01
        [0x59, 0x41, 0x41, 0x31]  // YAA1
    ]

    /// `pbzx` を除く Apple Archive 並列圧縮 stream の署名と方式名。
    /// `pbzx` は cpio / 生 payload にも使われるため、先頭 6 byte を展開して `AA01` / `YAA1` か調べる。
    static let dedicatedCompressedMagics: [([UInt8], String)] = [
        ([0x70, 0x62, 0x7A, 0x65], "LZFSE"),    // pbze
        ([0x70, 0x62, 0x7A, 0x34], "LZ4"),      // pbz4
        ([0x70, 0x62, 0x7A, 0x7A], "Zlib"),     // pbzz
        ([0x70, 0x62, 0x7A, 0x62], "LZBitmap")  // pbzb
    ]

    static let allCompressedMagics: [([UInt8], String)] = dedicatedCompressedMagics + [
        ([0x70, 0x62, 0x7A, 0x78], "LZMA")      // pbzx
    ]

    private static let maxBlockSize: UInt64 = 256 * 1_024 * 1_024
    private static let defaultAllocationCap: UInt64 = 32 * 1_024 * 1_024
    private static var keyDAT: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("DAT") }
    private static var keyLNK: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("LNK") }
    private static var keyMOD: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("MOD") }
    private static var keyMTM: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("MTM") }
    private static var keyUID: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("UID") }
    private static var keyGID: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("GID") }
    private static var keyHLC: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("HLC") }
    private static var keyHLK: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("HLK") }
    private static var keyXAT: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("XAT") }
    private static var keyACL: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("ACL") }
    private static var keySH2: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("SH2") }
    private static var keyCKS: ArchiveHeader.FieldKey { ArchiveHeader.FieldKey("CKS") }

    private struct BlobRecord: Sendable {
        let offset: UInt64
        let size: UInt64
        let crc32: UInt32?
        let sha256Hex: String?
    }

    private struct SharedIndex: Sendable {
        let entries: [ArchiveEntry]
        let blobs: [BlobRecord?]
        let isCompressed: Bool
        let decompressedLength: UInt64
        let allocationLimit: Int
    }

    let format: ArchiveFormat = .appleArchive
    var entries: [ArchiveEntry] { index.entries }
    var nameEncoding: String.Encoding? { .utf8 }

    private let source: any ByteSource
    private let index: SharedIndex
    private let streamBox: CompressedStreamBox?

    /// 非圧縮 `AA01` / `YAA1` header の妥当な先頭 6 byte か。
    static func isRawHeader(_ prefix: [UInt8]) -> Bool {
        guard prefix.count >= 6 else { return false }
        let magic = Array(prefix[..<4])
        guard rawMagics.contains(magic) else { return false }
        let headerSize = LittleEndian.uint16(prefix, at: 4)
        return headerSize >= 6
    }

    /// `pbze` / `pbz4` / `pbzz` / `pbzb` の 12 byte header か。
    static func isDedicatedCompressedPrefix(_ prefix: [UInt8]) -> Bool {
        guard prefix.count >= 12 else { return false }
        let magic = Array(prefix[..<4])
        guard dedicatedCompressedMagics.contains(where: { $0.0 == magic }) else { return false }
        let blockSize = BigEndian.uint64(prefix, at: 4)
        return blockSize > 0 && blockSize <= maxBlockSize
    }

    /// `pbzx` の展開先頭が `AA01` / `YAA1`（`/usr/bin/aa -a lzma`）か調べる。
    static func isCompressedAppleArchive(source: any ByteSource, prefix: [UInt8], limits: ReadLimits) -> Bool {
        guard prefix.count >= 12 else { return false }
        let magic = Array(prefix[..<4])
        guard allCompressedMagics.contains(where: { $0.0 == magic }) else { return false }
        let blockSize = BigEndian.uint64(prefix, at: 4)
        guard blockSize > 0 && blockSize <= maxBlockSize else { return false }
        let cap = Int(min(max(limits.maxDictionarySize, 4 * 1_024 * 1_024), defaultAllocationCap))
        guard let box = try? CompressedStreamBox(source: source, allocationLimit: cap) else { return false }
        guard let head = try? box.readRange(offset: 0, count: 6) else { return false }
        return isRawHeader(head)
    }

    init(source: any ByteSource, options: ReaderOptions) throws {
        let limits = options.limits
        guard source.length >= 6 else { throw KaitoError.truncated }
        let prefixCount = try Checked.toInt(min(source.length, 12))
        let prefix = try readByteRange(source: source, offset: 0, count: prefixCount)

        let compressionName: String?
        let isCompressed: Bool
        if Self.isRawHeader(prefix) {
            compressionName = nil
            isCompressed = false
        } else if prefix.count >= 4, let match = Self.allCompressedMagics.first(where: { $0.0 == Array(prefix[..<4]) }) {
            guard prefix.count >= 12 else { throw KaitoError.truncated }
            let blockSize = BigEndian.uint64(prefix, at: 4)
            guard blockSize > 0 && blockSize <= Self.maxBlockSize else {
                throw KaitoError.malformed("Apple Archive block size is invalid")
            }
            compressionName = match.1
            isCompressed = true
        } else {
            throw KaitoError.unsupportedFormat
        }

        let allocationLimit = Int(min(max(limits.maxDictionarySize, 4 * 1_024 * 1_024), Self.defaultAllocationCap))
        let box: CompressedStreamBox?
        let decompressedLength: UInt64
        if isCompressed {
            let opened = try CompressedStreamBox(source: source, allocationLimit: allocationLimit)
            decompressedLength = opened.length
            box = opened
        } else {
            decompressedLength = source.length
            box = nil
        }

        try Checked.size(decompressedLength, limit: limits.maxTotalUncompressedSize)
        if options.expansionLimit != nil {
            let maxDecoded = options.stagingLimits(forInputBytes: source.length).maxTotalUncompressedSize
            try Checked.size(decompressedLength, limit: maxDecoded)
        }

        let readAt: (UInt64, Int) throws -> [UInt8] = { offset, count in
            if let box {
                return try box.readRange(offset: offset, count: count)
            }
            return try readByteRange(source: source, offset: offset, count: count)
        }

        let methodLabel = compressionName.map { "Apple Archive (\($0))" } ?? "Apple Archive (raw)"
        var entries: [ArchiveEntry] = []
        var blobs: [BlobRecord?] = []
        var metadataBytes: UInt64 = 0
        var totalUncompressed: UInt64 = 0
        var offset: UInt64 = 0
        var recordCounter = 0

        while offset < decompressedLength {
            try checkCancellation(every: recordCounter)
            recordCounter += 1
            guard recordCounter <= limits.maxMetadataRecordCount else {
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
                throw KaitoError.malformed("Apple Archive entry header could not be decoded")
            }

            // blob 領域を header 内の定義順に走査し、DAT 位置と次 header 位置を確定する。
            var cursor = try Checked.add(offset, UInt64(headerLength))
            var dataOffset: UInt64?
            var dataSize: UInt64 = 0
            var hasXattr = false
            var hasACL = false
            var linkPath: String?
            var hardLinkPath: String?
            var hardLinkCluster: UInt64?
            var posixMode: UInt16?
            var modDate: Date?
            var uid: UInt64?
            var gid: UInt64?
            var expectedCRC32: UInt32?
            var expectedSHA256: String?

            for field in header {
                switch field {
                case let .blob(key, size, _):
                    let next = try Checked.add(cursor, size)
                    guard next <= decompressedLength else { throw KaitoError.truncated }
                    if key == Self.keyDAT {
                        dataOffset = cursor
                        dataSize = size
                    } else if key == Self.keyXAT {
                        hasXattr = true
                    } else if key == Self.keyACL {
                        hasACL = true
                    }
                    cursor = next
                case let .string(key, value):
                    if key == Self.keyLNK { linkPath = value }
                    else if key == Self.keyHLK { hardLinkPath = value }
                case let .uint(key, value):
                    if key == Self.keyMOD { posixMode = UInt16(value & 0o7777) }
                    else if key == Self.keyUID { uid = value }
                    else if key == Self.keyGID { gid = value }
                    else if key == Self.keyHLC { hardLinkCluster = value }
                case let .timespec(key, value):
                    if key == Self.keyMTM {
                        let seconds = Double(value.tv_sec) + Double(value.tv_nsec) / 1_000_000_000.0
                        modDate = Date(timeIntervalSince1970: seconds)
                    }
                case let .hash(key, hashFunction, bytes):
                    if key == Self.keySH2, hashFunction == .sha256, bytes.count == 32 {
                        expectedSHA256 = bytes.map { String(format: "%02x", $0) }.joined()
                    } else if key == Self.keyCKS, hashFunction == .crc32, bytes.count == 4 {
                        expectedCRC32 = LittleEndian.uint32(Array(bytes), at: 0)
                    }
                case .flag:
                    break
                @unknown default:
                    break
                }
            }
            offset = cursor

            let entryType = header.entryType
            let rawPath = header.entryPath?.string ?? ""
            // `/usr/bin/aa archive -d dir` が先頭に出力する空 path の root directory と metadata entry は一覧から省く。
            if entryType == .metadata || (entryType == .directory && rawPath.isEmpty) {
                metadataBytes = try Checked.add(metadataBytes, UInt64(headerLength))
                try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)
                continue
            }

            guard entries.count < limits.maxEntryCount else {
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
            } else if let hl = hardLinkPath {
                try ArchivePath.validateComponentCount(
                    of: hl,
                    limit: limits.maxPathComponentCount,
                    label: "Apple Archive hardlink target component count"
                )
                specific["linkPath"] = hl
            }

            var entryCost = try Checked.add(UInt64(headerLength), 256)
            entryCost = try Checked.add(entryCost, UInt64(rawNameBytes.count))
            entryCost = try Checked.add(entryCost, Checked.mul(UInt64(components.count), UInt64(MemoryLayout<String>.stride)))
            for component in components { entryCost = try Checked.add(entryCost, UInt64(component.utf8.count)) }
            for (k, v) in specific { entryCost = try Checked.add(entryCost, Checked.add(UInt64(k.utf8.count), UInt64(v.utf8.count))) }
            metadataBytes = try Checked.add(metadataBytes, entryCost)
            try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)

            let payloadSize: UInt64 = kind == .file ? dataSize : 0
            try Checked.size(payloadSize, limit: limits.maxEntrySize)
            totalUncompressed = try Checked.add(totalUncompressed, payloadSize)
            try Checked.size(totalUncompressed, limit: limits.maxTotalUncompressedSize)

            let entry = ArchiveEntry(
                index: entries.count,
                rawName: RawName(bytes: rawNameBytes, declaredEncoding: .utf8, isDirectoryHint: kind == .directory),
                name: normalizedName,
                pathComponents: components,
                kind: kind,
                uncompressedSize: payloadSize,
                compressedSize: isCompressed ? nil : payloadSize,
                modificationDate: modDate,
                posixPermissions: posixMode,
                isEncrypted: false,
                solidGroup: -1,
                crc32: expectedCRC32,
                methodDescription: methodLabel,
                formatSpecific: specific
            )
            entries.append(entry)
            if kind == .file, let dataOffset, dataSize > 0 {
                blobs.append(BlobRecord(offset: dataOffset, size: dataSize, crc32: expectedCRC32, sha256Hex: expectedSHA256))
            } else {
                blobs.append(nil)
            }
        }

        self.source = source
        self.index = SharedIndex(
            entries: entries,
            blobs: blobs,
            isCompressed: isCompressed,
            decompressedLength: decompressedLength,
            allocationLimit: allocationLimit
        )
        self.streamBox = box
    }

    private init(source: any ByteSource, index: SharedIndex, streamBox: CompressedStreamBox?) {
        self.source = source
        self.index = index
        self.streamBox = streamBox
    }

    func reopened(options: ReaderOptions) throws -> sending (any FormatReader)? {
        let reopenedBox = index.isCompressed
            ? try CompressedStreamBox(source: source, allocationLimit: index.allocationLimit)
            : nil
        return AppleArchiveReader(source: source, index: index, streamBox: reopenedBox)
    }

    func stream(for entry: ArchiveEntry, limits: ReadLimits) throws -> EntryStream {
        let idx = try recordIndex(of: entry, label: "appleArchive")
        guard entry.kind == .file, let blob = index.blobs[idx], blob.size > 0 else {
            return try EntryStream.empty(entryIndex: entry.index, limits: limits)
        }
        let baseDecoder: any Decompressor
        if let streamBox {
            baseDecoder = AppleArchiveBlobDecompressor(box: streamBox, offset: blob.offset, length: blob.size)
        } else {
            baseDecoder = try CopyDecompressor(source: source, offset: blob.offset, compressedSize: blob.size)
        }
        if let sha256 = blob.sha256Hex {
            let hashing = HashingDecompressor<SHA256>(baseDecoder)
            return try EntryStream(
                decompressor: hashing,
                length: blob.size,
                expectedCRC32: blob.crc32,
                entryIndex: entry.index,
                limits: limits,
                completionCheck: {
                    guard hashing.hexDigest == sha256 else {
                        throw KaitoError.checksumMismatch(entry: entry.index)
                    }
                }
            )
        }
        return try EntryStream(
            decompressor: baseDecoder,
            length: blob.size,
            expectedCRC32: blob.crc32,
            entryIndex: entry.index,
            limits: limits
        )
    }
}

/// `any ByteSource` を AppleArchive の `ArchiveByteStreamProtocol` へ橋渡しする adapter。
private final class ByteSourceArchiveStream: ArchiveByteStreamProtocol {
    private let source: any ByteSource
    private var cursor: Int64 = 0
    private var closed = false
    private(set) var lastError: (any Error)?

    init(source: any ByteSource) {
        self.source = source
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !closed else { throw ArchiveError.ioError }
        let count = try read(into: buffer, atOffset: cursor)
        cursor += Int64(count)
        return count
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, atOffset offset: Int64) throws -> Int {
        guard !closed, offset >= 0 else { throw ArchiveError.ioError }
        guard !buffer.isEmpty else { return 0 }
        let uOffset = UInt64(offset)
        guard uOffset < source.length else { return 0 }
        let available = min(UInt64(buffer.count), source.length - uOffset)
        let target = UnsafeMutableRawBufferPointer(rebasing: buffer[..<Int(available)])
        do {
            return try source.read(into: target, at: uOffset)
        } catch {
            lastError = error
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
        guard !closed else { throw ArchiveError.ioError }
        let base: Int64
        switch origin {
        case .start: base = 0
        case .current: base = cursor
        case .end:
            guard source.length <= UInt64(Int64.max) else { throw ArchiveError.ioError }
            base = Int64(source.length)
        default:
            throw ArchiveError.invalidValue
        }
        let (next, overflow) = base.addingReportingOverflow(offset)
        guard !overflow, next >= 0 else { throw ArchiveError.invalidValue }
        cursor = next
        return next
    }

    func cancel() {
        closed = true
    }

    func close() throws {
        closed = true
    }
}

/// 並列圧縮 Apple Archive（`pbz*`）の random-access 展開 stream を保持し、安全に pread する。
private final class CompressedStreamBox {
    private let adapter: ByteSourceArchiveStream
    private let sourceStream: ArchiveByteStream
    private let decompressor: ArchiveByteStream
    let length: UInt64

    init(source: any ByteSource, allocationLimit: Int) throws {
        let adapter = ByteSourceArchiveStream(source: source)
        guard let sourceStream = ArchiveByteStream.customStream(instance: adapter) else {
            throw KaitoError.malformed("Apple Archive could not open source byte stream")
        }
        guard let decompressor = ArchiveByteStream.randomAccessDecompressionStream(
            readingFrom: sourceStream,
            allocationLimit: allocationLimit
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
