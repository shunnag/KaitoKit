import Foundation

// ARJ（Robert K. Jung / ARJ Software）の reader。実装入力は ARJ 2.86 配布物の TECHNOTE.TXT（2005 年 9 月版。
// 末尾の find_header() の C 抜粋は読まずに切除した `inbox/arj/technote-2012-prose.txt`）と、CC0 の Archive Team
// wiki（fileformats.archiveteam.org/wiki/ARJ）の散文である。圧縮 method 1〜3 は同 wiki の「LHA の lh6 と本質的に同じで
// 窓を 26 KB に限る」に従い、既存の LHA static-Huffman decoder を lh6 の parameter で使う（利用者所有の実物で
// 7-Zip / deark / unar と黒箱照合）。method 4 の bitstream には公開の記述が無く非対応。
// 検証記録は Documentation/verification/2026-09-21-arj.md。

final class ARJReader: FormatReader {
    private struct Record {
        let header: ARJHeader
        let dataOffset: UInt64
    }

    let format: ArchiveFormat = .arj
    let entries: [ArchiveEntry]
    let nameCodec: ArchiveNameEncoding?
    private let source: any ByteSource
    private let records: [Record]

    /// header id を探す（technote の識別手順: id → basic size ≤ 2600 → CRC）。offset 0 に無ければ実行形式の
    /// 後ろを `maximumScan` byte まで走査する。
    static func findMainHeader(source: any ByteSource, maximumScan: UInt64) throws -> UInt64? {
        let count = try Checked.toInt(min(source.length, Checked.add(maximumScan, UInt64(ARJHeader.maximumBasicSize + 8))))
        guard count >= 4 else { return nil }
        let bytes = try readByteRange(source: source, offset: 0, count: count)
        let last = min(Int(maximumScan), bytes.count - 4)
        for index in 0...last where bytes[index] == 0x60 && bytes[index + 1] == 0xEA {
            if index > 0, !(bytes[0] == 0x4D && bytes[1] == 0x5A) { break }     // SFX でなければ先頭以外は見ない
            let size = Int(LittleEndian.uint16(bytes, at: index + 2))
            guard size >= 7, size <= ARJHeader.maximumBasicSize, index + 4 + size + 4 <= bytes.count else { continue }
            var crc = CRC32()
            crc.update(Array(bytes[(index + 4)..<(index + 4 + size)]))
            if crc.value == LittleEndian.uint32(bytes, at: index + 4 + size), bytes[index + 4 + 6] == 2 {   // main header は file type 2
                return UInt64(index)
            }
        }
        return nil
    }

    init(source: any ByteSource, options: ReaderOptions) throws {
        self.source = source
        let limits = options.limits
        guard let start = try Self.findMainHeader(source: source, maximumScan: FormatDetector.maximumSFXScanSize) else {
            throw KaitoError.unsupportedFormat
        }
        var offset = start
        var metadata: UInt64 = 0
        // 本文を飛び越す header の走査だけを窓に通す。entry の stream は元の source を読む。
        let window = HeaderWindowByteSource(base: source,
            planner: HeaderReadPlanner(options.resolvedInputLatency(for: source) == .high ? .adaptive : .fixed(16 << 10)),
            maximumReadSize: max(1, Int(clamping: limits.maxMetadataSize)))
        func readHeader(at position: UInt64) throws -> ARJHeader {
            let available = Int(min(source.length - position, UInt64(ARJHeader.maximumTotalSize)))
            guard available >= 4 else { throw KaitoError.truncated }
            guard let header = try ARJHeader.parse(source: window, at: position, available: available) else {
                throw KaitoError.malformed("arj header id")
            }
            metadata = try Checked.add(metadata, UInt64(header.totalSize))
            try Checked.size(metadata, limit: limits.maxTotalMetadataSize)
            return header
        }
        let main = try readHeader(at: offset)
        guard !main.isEndMarker, main.fileType == 2 else { throw KaitoError.malformed("arj main header") }
        offset += UInt64(main.totalSize)

        var headers: [Record] = []
        var rawNames: [[UInt8]] = []
        while true {
            try checkCancellation(every: headers.count)
            guard offset < source.length else { throw KaitoError.truncated }
            let headerOffset = offset
            let header = try readHeader(at: headerOffset)
            offset += UInt64(header.totalSize)
            if header.isEndMarker { break }
            guard headers.count < limits.maxEntryCount else { throw KaitoError.limitExceeded("arj entry count") }
            let dataOffset = offset
            offset = try Checked.add(offset, UInt64(header.compressedSize))
            guard offset <= source.length else { throw KaitoError.truncated }
            window.noteBlock(offset: headerOffset, nextOffset: offset)
            headers.append(Record(header: header, dataOffset: dataOffset))
            rawNames.append(header.rawName)
        }

        // 名前: MS-DOS / OS/2 / Windows の host は書庫全体で 1 つの legacy encoding を判定する（LHA と同じ規則）。
        let policy = options.encodingPolicy
        let fromWindows = [10, 11].contains(main.hostOS)
        let archiveEncoding = EncodingDetector.detectArchiveNameEncoding(names: rawNames, policy: policy, fromWindows: fromWindows)
        nameCodec = archiveEncoding

        // technote の time stamp: 上位 word が日付（1980 起点）、下位 word が時刻（2 秒単位）。
        let timestamps = LenientDOSTimestampDecoder()
        var entries: [ArchiveEntry] = []
        var records: [Record] = []
        for (index, record) in headers.enumerated() {
            try checkCancellation(every: index)
            let header = record.header
            // file type 4（volume label）と 5（chapter label）は file ではない。
            guard header.fileType == 0 || header.fileType == 1 || header.fileType == 3 else { continue }
            let decoded = EncodingDetector.resolveUndeclaredName(bytes: header.rawName, policy: policy,
                                                                 archiveEncoding: archiveEncoding, fromWindows: fromWindows).string
            // PATHSYM_FLAG が無い DOS 名は `\` 区切り。decode 後に置き換える（CP932 の trail byte 0x5C を守る）。
            let normalized = header.flags & ARJHeader.flagPathSymbol != 0 ? decoded : ArchivePath.replacingBackslashes(in: decoded)
            let isDirectory = header.fileType == 3
            let components = normalized.utf8.split(separator: 0x2F, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
            guard !components.isEmpty, components.count <= limits.maxPathComponentCount,
                  !components.contains(where: { $0 == "." || $0 == ".." }) else {
                throw KaitoError.malformed("arj file name \(normalized)")
            }
            let path = components.joined(separator: "/")
            let method: String
            switch header.method {
            case 0: method = "stored"
            case 1: method = "compressed most"
            case 2: method = "compressed"
            case 3: method = "compressed faster"
            case 4: method = "compressed fastest"
            case 8, 9: method = "no data"
            default: method = "method \(header.method)"
            }
            try Checked.size(UInt64(header.originalSize), limit: limits.maxEntrySize)
            var specific: [String: String] = ["hostOS": ARJHeader.hostOSName(header.hostOS),
                                              "archiverVersion": String(header.archiverVersion)]
            if header.fileType == 1 { specific["textMode"] = "true" }
            if header.flags & ARJHeader.flagVolume != 0 { specific["continuesInNextVolume"] = "true" }
            if header.flags & ARJHeader.flagExtendedFilePosition != 0, header.extraData.count >= 4 {
                specific["extendedFilePosition"] = String(LittleEndian.uint32(header.extraData, at: 0))
            }
            if !header.rawComment.isEmpty {
                specific["comment"] = EncodingDetector.resolveUndeclaredName(bytes: header.rawComment, policy: policy,
                                                                             archiveEncoding: archiveEncoding, fromWindows: fromWindows).string
            }
            let attributes = header.accessMode
            let permissions: UInt16? = header.hostOS == 2 ? attributes : nil
            entries.append(ArchiveEntry(index: entries.count,
                rawName: RawName(bytes: header.rawName, declaredEncoding: nil, isDirectoryHint: isDirectory),
                name: path, pathComponents: components, kind: isDirectory ? .directory : .file,
                uncompressedSize: isDirectory ? 0 : UInt64(header.originalSize),
                compressedSize: isDirectory ? 0 : UInt64(header.compressedSize),
                modificationDate: timestamps.modificationDate(packed: header.dateTime), posixPermissions: permissions,
                isEncrypted: header.flags & ARJHeader.flagGarbled != 0, solidGroup: -1,
                crc32: isDirectory ? nil : header.crc32, methodDescription: method, formatSpecific: specific))
            records.append(record)
        }
        self.entries = entries
        self.records = records
    }

    private init(source: any ByteSource, entries: [ArchiveEntry], nameCodec: ArchiveNameEncoding?, records: [Record]) {
        self.source = source
        self.entries = entries
        self.nameCodec = nameCodec
        self.records = records
    }

    func reopened(options: ReaderOptions) -> sending (any FormatReader)? {
        // 一覧と record は不変で、reader ごとの可変状態は無い。
        ARJReader(source: source, entries: entries, nameCodec: nameCodec, records: records)
    }

    func stream(for entry: ArchiveEntry, limits: ReadLimits) throws -> EntryStream {
        try recordIndex(of: entry, label: "arj")
        let record = records[entry.index]
        let header = record.header
        if entry.kind == .directory {
            return try EntryStream.empty(entryIndex: entry.index, limits: limits)
        }
        if header.flags & ARJHeader.flagGarbled != 0 { throw KaitoError.unsupportedMethod("ARJ garbled (encrypted) file") }
        if header.flags & ARJHeader.flagVolume != 0 || header.flags & ARJHeader.flagExtendedFilePosition != 0 {
            throw KaitoError.unsupportedMethod("ARJ multi-volume file")
        }
        let size = UInt64(header.originalSize)
        switch header.method {
        case 0:
            guard UInt64(header.compressedSize) == size else { throw KaitoError.malformed("arj stored size") }
            return try EntryStream(decompressor: CopyDecompressor(source: source, offset: record.dataOffset, compressedSize: size),
                                   length: size, expectedCRC32: header.crc32, entryIndex: entry.index, limits: limits)
        case 1, 2, 3:
            // Archive Team wiki: LHA の lh6 と同じ静的 Huffman + LZ77（窓 26 KB は 32 KB 窓の中で使う）。
            let decoder = try LHAStaticHuffmanDecoder(method: "-lh6-", source: source, offset: record.dataOffset,
                                                      compressedSize: UInt64(header.compressedSize), uncompressedSize: size, limits: limits)
            return try EntryStream(decompressor: decoder, length: size, expectedCRC32: header.crc32, entryIndex: entry.index, limits: limits)
        case 8, 9:
            return try EntryStream.empty(entryIndex: entry.index, limits: limits)
        default:
            throw KaitoError.unsupportedMethod("ARJ method \(header.method)")
        }
    }
}
