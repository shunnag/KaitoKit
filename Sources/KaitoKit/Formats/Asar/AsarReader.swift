import CryptoKit
import Foundation

/// Electron ASAR（`.asar`）アーカイブの reader。
///
/// Chromium Pickle 形式の 16 byte header + UTF-8 JSON tree + 連続する非圧縮データ領域を読む。
/// 参照: @electron/asar（MIT）の README と src/filesystem.ts・src/asar.ts の書き方、Electron（MIT）の
/// shell/common/asar/archive.cc の読み方、Chromium の base/pickle.h の配置。symlink の値は root 相対。
/// `unpacked: true` の項目は外部 `.asar.unpacked` に格納されているため、一覧には表示し、
/// 読取時は `unsupportedMethod` として明示的に拒否する。
final class AsarReader: FormatReader {
    /// JSONSerialization は header 全体を Foundation の object の木に展開する。その一時的なメモリは
    /// `maxTotalMetadataSize`（保持する metadata の上限）に数えないので、header 自体をここで抑える
    /// （実在する大きな app.asar の header は数 MiB、64 MiB はおよそ 50 万 entry 分）。
    private static let maxHeaderBytes: UInt64 = 64 * 1_024 * 1_024
    /// header の JSON の入れ子の上限。Electron は header を Chromium の base::JSONReader（既定の
    /// 入れ子上限 200）で読むので、これより深い header は Electron 自身が読めない。JSONSerialization は
    /// 入れ子 1 段に約 1 KiB の stack を使い、512 KiB の secondary thread では約 480 段で stack overflow
    /// になることを実測したため、解析の前に数えて拒否する。
    private static let maxJSONNestingDepth = 200

    private struct FileRecord: Sendable {
        let offset: UInt64
        let size: UInt64
        let unpacked: Bool
        let sha256Hex: String?
    }

    private struct SharedIndex: Sendable {
        let entries: [ArchiveEntry]
        let records: [FileRecord?]
    }

    let format: ArchiveFormat = .asar
    var entries: [ArchiveEntry] { index.entries }
    var nameCodec: ArchiveNameEncoding? { .foundation(.utf8) }

    private let source: any ByteSource
    private let index: SharedIndex

    /// 構造的に妥当な Electron ASAR（Chromium Pickle + JSON `{"files":...}`）か判定する。
    static func detect(source: any ByteSource, prefix: [UInt8], limits: ReadLimits) -> Bool {
        guard source.length >= 16, prefix.count >= 16 else { return false }
        let sizePicklePayload = LittleEndian.uint32(prefix, at: 0)
        guard sizePicklePayload == 4 else { return false }
        let headerPickleSize = UInt64(LittleEndian.uint32(prefix, at: 4))
        let headerPayloadSize = UInt64(LittleEndian.uint32(prefix, at: 8))
        let jsonLength = UInt64(LittleEndian.uint32(prefix, at: 12))
        guard headerPickleSize >= 10,
              headerPayloadSize >= 6,
              headerPayloadSize + 4 <= headerPickleSize,
              jsonLength >= 2,
              jsonLength + 4 <= headerPayloadSize,
              headerPayloadSize - 4 - jsonLength < 4,
              headerPickleSize + 8 <= source.length else {
            return false
        }
        // JSON 先頭が '{' で始まり、先頭範囲に "files" キーが存在することを確認する。
        let probeCount = Int(min(jsonLength, 64))
        guard let jsonPrefix = try? readByteRange(source: source, offset: 16, count: probeCount),
              !jsonPrefix.contains(0) else { return false } // UTF-16 / UTF-32 の header は扱わない
        guard let firstNonWS = jsonPrefix.first(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D }),
              firstNonWS == 0x7B else { // '{'
            return false
        }
        let text = String(decoding: jsonPrefix, as: UTF8.self)
        return text.contains("\"files\"")
    }

    init(source: any ByteSource, options: ReaderOptions) throws {
        let limits = options.limits
        guard source.length >= 16 else { throw KaitoError.truncated }
        let headerPrefix = try readByteRange(source: source, offset: 0, count: 16)
        guard LittleEndian.uint32(headerPrefix, at: 0) == 4 else { throw KaitoError.unsupportedFormat }
        let headerPickleSize = UInt64(LittleEndian.uint32(headerPrefix, at: 4))
        let headerPayloadSize = UInt64(LittleEndian.uint32(headerPrefix, at: 8))
        let jsonLength = UInt64(LittleEndian.uint32(headerPrefix, at: 12))
        guard headerPickleSize >= 10,
              headerPayloadSize >= 6,
              headerPayloadSize + 4 <= headerPickleSize,
              jsonLength >= 2,
              jsonLength + 4 <= headerPayloadSize else {
            throw KaitoError.malformed("ASAR pickle header sizes are invalid")
        }
        try Checked.size(headerPickleSize, limit: min(limits.maxTotalMetadataSize, Self.maxHeaderBytes))
        let dataBaseOffset = try Checked.add(8, headerPickleSize)
        guard dataBaseOffset <= source.length else { throw KaitoError.truncated }

        let jsonBytes = try readByteRange(source: source, offset: 16, count: Checked.toInt(jsonLength))
        // @electron/asar は header を UTF-8 で書く。JSONSerialization は BOM の無い UTF-16 / UTF-32 も受け付け、
        // その場合は下の入れ子の数え方（UTF-8 前提）が狂うので、NUL の無い妥当な UTF-8 だけを通す。
        // JSON の構造文字は ASCII なので、UTF-16 / UTF-32 の JSON は必ず 0x00 を含む。
        guard !jsonBytes.contains(0), String(validating: jsonBytes, as: UTF8.self) != nil else {
            throw KaitoError.malformed("ASAR JSON header is not UTF-8")
        }
        try Self.checkNestingDepth(jsonBytes)
        let parsedAny: Any
        do {
            parsedAny = try JSONSerialization.jsonObject(with: Data(jsonBytes), options: [])
        } catch {
            throw KaitoError.malformed("ASAR JSON header could not be parsed")
        }
        guard let root = parsedAny as? [String: Any],
              let rootFiles = root["files"] as? [String: Any] else {
            throw KaitoError.malformed("ASAR root object does not contain a 'files' dictionary")
        }

        var entries: [ArchiveEntry] = []
        var records: [FileRecord?] = []
        var metadataBytes = jsonLength
        var totalUncompressed: UInt64 = 0
        var counter = 0

        // 深さ優先・名前順の反復走査。directory の入れ子は stack 上の frame で表し、再帰しない。
        struct Frame {
            let files: [String: Any]
            let names: [String]
            let parentComponents: [String]
            var next = 0
        }
        func frame(_ files: [String: Any], parentComponents: [String]) throws -> Frame {
            guard parentComponents.count < limits.maxPathComponentCount else {
                throw KaitoError.limitExceeded("ASAR path component count")
            }
            return Frame(files: files, names: files.keys.sorted(), parentComponents: parentComponents)
        }
        var stack = [try frame(rootFiles, parentComponents: [])]

        while let top = stack.indices.last {
            guard stack[top].next < stack[top].names.count else {
                stack.removeLast()
                continue
            }
            let name = stack[top].names[stack[top].next]
            stack[top].next += 1
            let files = stack[top].files
            let parentComponents = stack[top].parentComponents

            try checkCancellation(every: counter)
            counter += 1
            guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(where: { $0 == 0 || $0 == 0x2F }) else {
                throw KaitoError.malformed("ASAR entry name is invalid")
            }
            guard let node = files[name] as? [String: Any] else {
                throw KaitoError.malformed("ASAR entry value is not an object")
            }
            guard entries.count < limits.maxEntryCount else {
                throw KaitoError.limitExceeded("archive entry count")
            }

            let components = parentComponents + [name]
            let path = components.joined(separator: "/")

            if let childFiles = node["files"] as? [String: Any] {
                let dirName = path + "/"
                let rawBytes = Array(dirName.utf8)
                let cost = try Checked.add(256, UInt64(rawBytes.count * 2))
                metadataBytes = try Checked.add(metadataBytes, cost)
                try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)

                entries.append(ArchiveEntry(
                    index: entries.count,
                    rawName: RawName(bytes: rawBytes, declaredEncoding: .utf8, isDirectoryHint: true),
                    name: dirName,
                    pathComponents: components,
                    kind: .directory,
                    uncompressedSize: 0,
                    compressedSize: 0,
                    modificationDate: nil,
                    posixPermissions: 0o755,
                    isEncrypted: false,
                    solidGroup: -1,
                    crc32: nil,
                    methodDescription: "ASAR",
                    formatSpecific: [:]
                ))
                records.append(nil)
                stack.append(try frame(childFiles, parentComponents: components))
            } else if let link = node["link"] as? String {
                try ArchivePath.validateComponentCount(
                    of: link,
                    limit: limits.maxPathComponentCount,
                    label: "ASAR symlink target component count"
                )
                let linkTarget = try Self.linkTarget(link, parentComponents: parentComponents)
                let rawBytes = Array(path.utf8)
                let cost = try Checked.add(256, UInt64(rawBytes.count * 2 + linkTarget.utf8.count))
                metadataBytes = try Checked.add(metadataBytes, cost)
                try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)

                entries.append(ArchiveEntry(
                    index: entries.count,
                    rawName: RawName(bytes: rawBytes, declaredEncoding: .utf8, isDirectoryHint: false),
                    name: path,
                    pathComponents: components,
                    kind: .symlink,
                    uncompressedSize: 0,
                    compressedSize: 0,
                    modificationDate: nil,
                    posixPermissions: 0o777,
                    isEncrypted: false,
                    solidGroup: -1,
                    crc32: nil,
                    methodDescription: "ASAR",
                    formatSpecific: ["linkPath": linkTarget]
                ))
                records.append(nil)
            } else {
                guard let fileSize = Self.unsignedInteger(node["size"], allowsString: false) else {
                    throw KaitoError.malformed("ASAR file entry is missing a valid size")
                }
                try Checked.size(fileSize, limit: limits.maxEntrySize)
                totalUncompressed = try Checked.add(totalUncompressed, fileSize)
                try Checked.size(totalUncompressed, limit: limits.maxTotalUncompressedSize)

                let unpacked = (node["unpacked"] as? Bool) ?? false
                let executable = (node["executable"] as? Bool) ?? false
                var specific: [String: String] = [:]
                var sha256Hex: String?
                if let integrity = node["integrity"] as? [String: Any],
                   let alg = integrity["algorithm"] as? String,
                   alg.uppercased() == "SHA256",
                   let hash = integrity["hash"] as? String,
                   hash.count == 64 {
                    sha256Hex = hash.lowercased()
                    specific["sha256"] = sha256Hex
                }

                var absoluteOffset: UInt64 = dataBaseOffset
                if unpacked {
                    specific["unpacked"] = "true"
                    specific["unsupported"] = "ASAR unpacked file"
                } else if fileSize > 0 {
                    // @electron/asar は offset を 10 進の文字列で書く（64 bit を JSON の数値で失わないため）。
                    guard let relativeOffset = Self.unsignedInteger(node["offset"], allowsString: true) else {
                        throw KaitoError.malformed("ASAR file entry is missing a valid offset")
                    }
                    absoluteOffset = try Checked.add(dataBaseOffset, relativeOffset)
                    let fileEnd = try Checked.add(absoluteOffset, fileSize)
                    guard fileEnd <= source.length else { throw KaitoError.truncated }
                }

                let rawBytes = Array(path.utf8)
                let cost = try Checked.add(256, UInt64(rawBytes.count * 2))
                metadataBytes = try Checked.add(metadataBytes, cost)
                try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)

                entries.append(ArchiveEntry(
                    index: entries.count,
                    rawName: RawName(bytes: rawBytes, declaredEncoding: .utf8, isDirectoryHint: false),
                    name: path,
                    pathComponents: components,
                    kind: .file,
                    uncompressedSize: fileSize,
                    compressedSize: unpacked ? 0 : fileSize,
                    modificationDate: nil,
                    posixPermissions: executable ? 0o755 : 0o644,
                    isEncrypted: false,
                    solidGroup: -1,
                    crc32: nil,
                    methodDescription: unpacked ? "ASAR (unpacked)" : "ASAR (stored)",
                    formatSpecific: specific
                ))
                records.append(FileRecord(
                    offset: absoluteOffset,
                    size: fileSize,
                    unpacked: unpacked,
                    sha256Hex: sha256Hex
                ))
            }
        }

        self.source = source
        self.index = SharedIndex(entries: entries, records: records)
    }

    /// ASAR の `link` は archive root からの相対 path。@electron/asar は pack 時に
    /// `path.relative(src, path.resolve(parentPath, symlink))` を書き、root の外を指す link を拒否する。
    /// Electron の archive.cc も値を root から辿る。KaitoKit の `linkPath` は link 自身の directory
    /// からの相対 path なので、親 directory との共通の先頭を除き、残りの親の数だけ `..` を前に付ける。
    /// root 自身を指す空の値は `.`（root 直下の link）か `..` の列になる。
    /// 絶対 path、`..` を含む値、NUL を含む値は root の外を指しうるので書庫ごと拒否する。
    /// `\` は区切りとして扱わず名前の一部とみなす（POSIX 上の Electron・@electron/asar と同じ）。
    static func linkTarget(_ link: String, parentComponents: [String]) throws -> String {
        guard !link.utf8.contains(0) else {
            throw KaitoError.malformed("ASAR symbolic-link target contains NUL")
        }
        guard link.utf8.first != 0x2F else {
            throw KaitoError.malformed("ASAR symbolic-link target is absolute")
        }
        let target = link.utf8.split(separator: 0x2F, omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }
            .filter { $0 != "." }
        guard !target.contains("..") else {
            throw KaitoError.malformed("ASAR symbolic-link target leaves the archive root")
        }
        var common = 0
        while common < parentComponents.count, common < target.count,
              parentComponents[common].utf8.elementsEqual(target[common].utf8) {
            common += 1
        }
        let relative = Array(repeating: "..", count: parentComponents.count - common) + target[common...]
        return relative.isEmpty ? "." : relative.joined(separator: "/")
    }

    /// JSON の入れ子を解析前に数える。文字列の中の括弧は数えない。
    private static func checkNestingDepth(_ json: [UInt8]) throws {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in json {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // \
                    escaped = true
                } else if byte == 0x22 { // "
                    inString = false
                }
                continue
            }
            switch byte {
            case 0x22:
                inString = true
            case 0x7B, 0x5B: // { [
                depth += 1
                guard depth <= maxJSONNestingDepth else {
                    throw KaitoError.limitExceeded("ASAR header nesting depth")
                }
            case 0x7D, 0x5D: // } ]
                depth -= 1
            default:
                break
            }
        }
    }

    /// 0 以上の整数。真偽値と小数は受け付けない。`allowsString` なら 10 進の文字列も読む。
    private static func unsignedInteger(_ value: Any?, allowsString: Bool) -> UInt64? {
        if allowsString, let string = value as? String {
            return UInt64(string)
        }
        guard let number = value as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number),
              number.int64Value >= 0 else {
            return nil
        }
        return UInt64(number.int64Value)
    }

    private init(source: any ByteSource, index: SharedIndex) {
        self.source = source
        self.index = index
    }

    func reopened(options: ReaderOptions) throws -> sending (any FormatReader)? {
        AsarReader(source: source, index: index)
    }

    func stream(for entry: ArchiveEntry, limits: ReadLimits) throws -> EntryStream {
        let idx = try recordIndex(of: entry, label: "asar")
        guard entry.kind == .file, let record = index.records[idx] else {
            return try EntryStream.empty(entryIndex: entry.index, limits: limits)
        }
        if record.unpacked {
            throw KaitoError.unsupportedMethod("ASAR unpacked file")
        }
        guard record.size > 0 else {
            return try EntryStream.empty(entryIndex: entry.index, limits: limits)
        }
        let copy = try CopyDecompressor(source: source, offset: record.offset, compressedSize: record.size)
        if let sha256 = record.sha256Hex {
            let hashing = HashingDecompressor<SHA256>(copy)
            return try EntryStream(
                decompressor: hashing,
                length: record.size,
                expectedCRC32: nil,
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
            decompressor: copy,
            length: record.size,
            expectedCRC32: nil,
            entryIndex: entry.index,
            limits: limits
        )
    }
}
