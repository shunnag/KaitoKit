import CryptoKit
import Foundation

/// Electron ASAR（`.asar`）アーカイブの reader。
///
/// Chromium Pickle 形式の 16 byte header + UTF-8 JSON tree + 連続する非圧縮データ領域を読む。
/// `unpacked: true` の項目は外部 `.asar.unpacked` に格納されているため、一覧には表示し、
/// 読取時は `unsupportedMethod` として明示的に拒否する。
final class AsarReader: FormatReader {
    private static let maxHeaderBytes: UInt64 = 64 * 1_024 * 1_024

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
    var nameEncoding: String.Encoding? { .utf8 }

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
              headerPickleSize <= min(limits.maxTotalMetadataSize, maxHeaderBytes),
              headerPickleSize + 8 <= source.length else {
            return false
        }
        // JSON 先頭が '{' で始まり、先頭範囲に "files" キーが存在することを確認する。
        let probeCount = Int(min(jsonLength, 64))
        guard let jsonPrefix = try? readByteRange(source: source, offset: 16, count: probeCount) else { return false }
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

        func walk(files: [String: Any], parentComponents: [String]) throws {
            guard parentComponents.count < limits.maxPathComponentCount else {
                throw KaitoError.limitExceeded("ASAR path component count")
            }
            for name in files.keys.sorted() {
                try checkCancellation(every: counter)
                counter += 1
                guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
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

                    let entry = ArchiveEntry(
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
                    )
                    entries.append(entry)
                    records.append(nil)
                    try walk(files: childFiles, parentComponents: components)
                } else if let linkTarget = node["link"] as? String {
                    try ArchivePath.validateComponentCount(
                        of: linkTarget,
                        limit: limits.maxPathComponentCount,
                        label: "ASAR symlink target component count"
                    )
                    let rawBytes = Array(path.utf8)
                    let specific = ["linkPath": linkTarget]
                    let cost = try Checked.add(256, UInt64(rawBytes.count * 2 + linkTarget.utf8.count))
                    metadataBytes = try Checked.add(metadataBytes, cost)
                    try Checked.size(metadataBytes, limit: limits.maxTotalMetadataSize)

                    let entry = ArchiveEntry(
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
                        formatSpecific: specific
                    )
                    entries.append(entry)
                    records.append(nil)
                } else {
                    guard let sizeNumber = node["size"] as? NSNumber,
                          CFGetTypeID(sizeNumber) != CFBooleanGetTypeID(),
                          sizeNumber.int64Value >= 0 else {
                        throw KaitoError.malformed("ASAR file entry is missing a valid size")
                    }
                    let fileSize = sizeNumber.uint64Value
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
                        let relativeOffset: UInt64
                        if let offsetString = node["offset"] as? String, let parsed = UInt64(offsetString) {
                            relativeOffset = parsed
                        } else if let offsetNumber = node["offset"] as? NSNumber,
                                  CFGetTypeID(offsetNumber) != CFBooleanGetTypeID(),
                                  offsetNumber.int64Value >= 0 {
                            relativeOffset = offsetNumber.uint64Value
                        } else {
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

                    let entry = ArchiveEntry(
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
                    )
                    entries.append(entry)
                    records.append(FileRecord(
                        offset: absoluteOffset,
                        size: fileSize,
                        unpacked: unpacked,
                        sha256Hex: sha256Hex
                    ))
                }
            }
        }

        try walk(files: rootFiles, parentComponents: [])
        self.source = source
        self.index = SharedIndex(entries: entries, records: records)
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
