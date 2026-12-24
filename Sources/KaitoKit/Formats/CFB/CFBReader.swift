import Foundation

// [MS-CFB] Compound File Binary File Format v20240423（Microsoft Open Specification）の公開仕様に基づく
// クリーンルーム実装。storage を directory、stream を file として公開する。Windows Installer（MSI）が stream 名に
// 使う詰め込み表記（U+3800〜U+4840 の UTF-16 unit）には公開仕様が無く、7-Zip 26.03 の一覧（実物の MSI 23 名と
// 自作 file の探り）から黒箱で写像を確定した（Documentation/verification/2026-09-21-cfb.md）。7-Zip と同じく root の CLSID に関わらず
// unit ごとに戻す。

/// storage / stream の木を読み、stream を file として公開する。
final class CFBReader: FormatReader {
    private struct Record {
        let entry: CFBDirectoryEntry
    }

    let format: ArchiveFormat = .compoundFile
    let entries: [ArchiveEntry]
    let nameCodec: ArchiveNameEncoding? = .foundation(.utf8)
    private let source: any ByteSource
    private let header: CFBHeader
    private let fat: [UInt32]
    private let miniFAT: [UInt32]
    /// root entry の chain（mini stream）の sector 列。
    private let miniStreamSectors: [UInt32]
    private let miniStreamSize: UInt64
    private let records: [Record]

    init(source: any ByteSource, options: ReaderOptions) throws {
        self.source = source
        let headerBytes = try readByteRange(source: source, offset: 0, count: CFBHeader.size)
        let header = try CFBHeader(headerBytes)
        self.header = header
        let sectorSize = header.sectorSize
        // sector 番号 n は file offset (n + 1) × sector size（§2.3）。file 内の sector 数で全 chain を抑える。
        guard source.length >= UInt64(sectorSize * 3) else { throw KaitoError.truncated }
        let sectorCount = (source.length - UInt64(sectorSize)) / UInt64(sectorSize)
        guard sectorCount <= UInt64(CFBHeader.maxRegularSector) else { throw KaitoError.malformed("cfb sector count") }
        // DIFAT / FAT / directory / mini FAT の読み取り量の合算を `maxMetadataSize` で抑える。
        let budget = MetadataBudget(options.limits, totalLimit: options.limits.maxMetadataSize)

        // §2.5: DIFAT（header の 109 個 + DIFAT sector 列）が FAT sector の位置を並べる。
        var fatSectors: [UInt32] = []
        for location in header.headerDIFAT where location <= CFBHeader.maxRegularSector { fatSectors.append(location) }
        var difatLocation = header.firstDIFATSector
        var difatSeen = 0
        while difatLocation <= CFBHeader.maxRegularSector {
            guard difatSeen < Int(header.difatSectorCount), difatSeen < 1 << 16 else { throw KaitoError.malformed("cfb difat chain") }
            let b = try Self.sector(difatLocation, source: source, sectorSize: sectorSize, sectorCount: sectorCount, budget: budget)
            for index in 0..<(sectorSize / 4 - 1) {
                let location = CFBBytes.u32(b, index * 4)
                if location <= CFBHeader.maxRegularSector { fatSectors.append(location) }
            }
            difatLocation = CFBBytes.u32(b, sectorSize - 4)
            difatSeen += 1
        }
        guard fatSectors.count >= Int(header.fatSectorCount) else { throw KaitoError.malformed("cfb fat sector count") }
        fatSectors.removeLast(fatSectors.count - Int(header.fatSectorCount))

        // §2.3: FAT を 1 本の配列にする。
        var fat: [UInt32] = []
        fat.reserveCapacity(fatSectors.count * (sectorSize / 4))
        for location in fatSectors {
            let b = try Self.sector(location, source: source, sectorSize: sectorSize, sectorCount: sectorCount, budget: budget)
            for index in 0..<(sectorSize / 4) { fat.append(CFBBytes.u32(b, index * 4)) }
        }
        self.fat = fat

        // §2.6: directory の chain を辿って entry 表を作る。
        let directorySectors = try Self.chain(from: header.firstDirectorySector, fat: fat, sectorCount: sectorCount,
                                              maximumSectors: header.directorySectorCount == 0 ? nil : UInt64(header.directorySectorCount),
                                              label: "directory")
        var directory: [CFBDirectoryEntry] = []
        let entriesPerSector = sectorSize / CFBDirectoryEntry.size
        try Checked.size(UInt64(directorySectors.count) * UInt64(entriesPerSector), limit: UInt64(options.limits.maxMetadataRecordCount))
        for (position, location) in directorySectors.enumerated() {
            try checkCancellation(every: position)
            let b = try Self.sector(location, source: source, sectorSize: sectorSize, sectorCount: sectorCount, budget: budget)
            for index in 0..<entriesPerSector {
                directory.append(try CFBDirectoryEntry(b, index * CFBDirectoryEntry.size, majorVersion: header.majorVersion))
            }
        }
        guard let root = directory.first, root.type == .root else { throw KaitoError.malformed("cfb root entry") }
        try Checked.size(root.size, limit: options.limits.maxEntrySize)

        // §2.4: mini FAT と、root entry が指す mini stream。
        var miniFAT: [UInt32] = []
        if header.firstMiniFATSector <= CFBHeader.maxRegularSector {
            let miniFATSectors = try Self.chain(from: header.firstMiniFATSector, fat: fat, sectorCount: sectorCount,
                                                maximumSectors: UInt64(header.miniFATSectorCount), label: "mini fat")
            for location in miniFATSectors {
                let b = try Self.sector(location, source: source, sectorSize: sectorSize, sectorCount: sectorCount, budget: budget)
                for index in 0..<(sectorSize / 4) { miniFAT.append(CFBBytes.u32(b, index * 4)) }
            }
        }
        self.miniFAT = miniFAT
        miniStreamSize = root.size
        if root.startSector <= CFBHeader.maxRegularSector, root.size > 0 {
            let needed = (root.size - 1) / UInt64(sectorSize) + 1
            miniStreamSectors = try Self.chain(from: root.startSector, fat: fat, sectorCount: sectorCount, maximumSectors: needed, label: "mini stream")
            guard UInt64(miniStreamSectors.count) == needed else { throw KaitoError.malformed("cfb mini stream chain is shorter than its size") }
        } else {
            miniStreamSectors = []
        }

        // §2.6.4: 各 storage の子は red-black tree。明示的な stack で左 → 自分 → 子 → 右の順に辿る。
        // 不正に偏った sibling tree も metadata 上限内で処理し、call stack を消費しない。
        var entries: [ArchiveEntry] = []
        var records: [Record] = []
        var visited = Set<UInt32>()
        var pending: [(id: UInt32, components: [String], depth: Int, publish: Bool)] = [(root.child, [], 0, false)]
        var creationDateFormatter: ISO8601DateFormatter?
        var nodeCount = 0
        while let item = pending.popLast() {
            try checkCancellation(every: nodeCount)
            nodeCount &+= 1
            let (id, components, depth, publish) = item
            guard id != CFBHeader.noStream else { continue }
            guard id <= CFBHeader.maxRegularSector, Int(id) < directory.count else { throw KaitoError.malformed("cfb stream id \(id)") }
            let entry = directory[Int(id)]
            if !publish {
                guard visited.insert(id).inserted else { throw KaitoError.malformed("cfb directory tree cycle") }
                pending.append((entry.rightSibling, components, depth, false))
                pending.append((id, components, depth, true))
                pending.append((entry.leftSibling, components, depth, false))
                continue
            }
            switch entry.type {
            case .storage, .stream:
                guard depth < options.limits.maxPathComponentCount else { throw KaitoError.limitExceeded("cfb path depth") }
                guard entries.count < options.limits.maxEntryCount else { throw KaitoError.limitExceeded("cfb entry count") }
                let published = Self.publishedName(entry.name)
                let path = components + [published]
                let kind: EntryKind = entry.type == .storage ? .directory : .file
                let size: UInt64 = entry.type == .stream ? entry.size : 0
                if entry.type == .stream { try Checked.size(size, limit: options.limits.maxEntrySize) }
                var specific: [String: String] = [:]
                if published != entry.name { specific["storedName"] = entry.name }
                if let clsid = entry.clsidString { specific["clsid"] = clsid }
                if entry.created != 0, let date = CFBBytes.fileTime(entry.created) {
                    let formatter = creationDateFormatter ?? ISO8601DateFormatter()
                    creationDateFormatter = formatter
                    specific["created"] = formatter.string(from: date)
                }
                let name = path.joined(separator: "/")
                entries.append(ArchiveEntry(index: entries.count,
                    rawName: RawName(bytes: Array(name.utf8), declaredEncoding: .utf8, isDirectoryHint: kind == .directory),
                    name: name, pathComponents: path, kind: kind, uncompressedSize: size, compressedSize: size,
                    modificationDate: CFBBytes.fileTime(entry.modified), posixPermissions: nil, isEncrypted: false, solidGroup: -1,
                    crc32: nil, methodDescription: "stored", formatSpecific: specific))
                records.append(Record(entry: entry))
                if entry.type == .storage { pending.append((entry.child, path, depth + 1, false)) }
            case .root:
                throw KaitoError.malformed("cfb root entry inside the tree")
            case .unallocated:
                break
            }
        }
        self.entries = entries
        self.records = records
    }

    private init(source: any ByteSource, header: CFBHeader, fat: [UInt32], miniFAT: [UInt32], miniStreamSectors: [UInt32],
                 miniStreamSize: UInt64, entries: [ArchiveEntry], records: [Record]) {
        self.source = source
        self.header = header
        self.fat = fat
        self.miniFAT = miniFAT
        self.miniStreamSectors = miniStreamSectors
        self.miniStreamSize = miniStreamSize
        self.entries = entries
        self.records = records
    }

    func reopened(options: ReaderOptions) -> sending (any FormatReader)? {
        // 一覧と FAT・mini FAT・mini stream の表は不変。stream の sector 列は、読むたびに表から作る。
        CFBReader(source: source, header: header, fat: fat, miniFAT: miniFAT, miniStreamSectors: miniStreamSectors,
                  miniStreamSize: miniStreamSize, entries: entries, records: records)
    }

    /// MSI の詰め込み名を戻し、制御文字（Office / MSI の `\u{05}SummaryInformation` など）は path に置けないので
    /// `[5]` の形にする。
    static func publishedName(_ name: String) -> String {
        var result = ""
        for scalar in unpackMSIName(name).unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || scalar == "/" {
                result += "[\(scalar.value)]"
            } else {
                result.unicodeScalars.append(scalar)
            }
        }
        return result.isEmpty ? "[]" : result
    }

    /// Windows Installer の名前: U+3800〜U+47FF の unit は 2 文字（下位 6 bit が先）、U+4800〜U+483F は 1 文字、
    /// U+4840 は `!`、それ以外はそのまま。字母は 0-9 A-Z a-z . _ の 64 文字。
    static let msiAlphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._")
    static func unpackMSIName(_ name: String) -> String {
        guard name.unicodeScalars.contains(where: { (0x3800...0x4840).contains($0.value) }) else { return name }
        var result = ""
        for scalar in name.unicodeScalars {
            switch scalar.value {
            case 0x3800...0x47FF:
                let value = Int(scalar.value - 0x3800)
                result.append(msiAlphabet[value % 64])
                result.append(msiAlphabet[value / 64])
            case 0x4800...0x483F:
                result.append(msiAlphabet[Int(scalar.value - 0x4800)])
            case 0x4840:
                result.append("!")
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    private static func sector(_ location: UInt32, source: any ByteSource, sectorSize: Int, sectorCount: UInt64,
                               budget: MetadataBudget) throws -> [UInt8] {
        guard location <= CFBHeader.maxRegularSector, UInt64(location) < sectorCount else { throw KaitoError.truncated }
        try budget.charge(UInt64(sectorSize))
        return try readByteRange(source: source, offset: UInt64(location + 1) * UInt64(sectorSize), count: sectorSize)
    }

    /// FAT の chain を辿る。sector 数は file の大きさと宣言値で抑え、循環は訪問済み集合で拒む。
    private static func chain(from start: UInt32, fat: [UInt32], sectorCount: UInt64, maximumSectors: UInt64?, label: String) throws -> [UInt32] {
        var result: [UInt32] = []
        var seen = Set<UInt32>()
        var current = start
        while current != CFBHeader.endOfChain {
            guard current <= CFBHeader.maxRegularSector else { throw KaitoError.malformed("cfb \(label) chain sector \(current)") }
            guard UInt64(current) < sectorCount else { throw KaitoError.truncated }
            guard Int(current) < fat.count else { throw KaitoError.malformed("cfb \(label) chain leaves the fat") }
            guard seen.insert(current).inserted else { throw KaitoError.malformed("cfb \(label) chain cycle") }
            if let maximumSectors, UInt64(result.count) >= maximumSectors {
                // 宣言より長い chain: 宣言分だけ使う（§2.7 は chain ≥ size を要求する）。
                break
            }
            result.append(current)
            current = fat[Int(current)]
        }
        return result
    }

    func stream(for entry: ArchiveEntry, limits: ReadLimits) throws -> EntryStream {
        try recordIndex(of: entry, label: "cfb")
        let record = records[entry.index].entry
        guard record.type == .stream else {
            return try EntryStream.empty(entryIndex: entry.index, limits: limits)
        }
        let size = record.size
        if size == 0 { return try EntryStream.empty(entryIndex: entry.index, limits: limits) }
        let sectorSize = UInt64(header.sectorSize)
        let sectorCount = (source.length - sectorSize) / sectorSize
        var runs: [(offset: UInt64, length: UInt64)] = []
        if size < UInt64(header.miniStreamCutoff) {
            // §2.6.3: mini FAT の chain。mini sector n は mini stream の n × 64 byte 目。
            let miniSize = UInt64(header.miniSectorSize)
            let needed = (size + miniSize - 1) / miniSize
            var current = record.startSector
            var seen = Set<UInt32>()
            var remaining = size
            while remaining > 0 {
                guard current <= CFBHeader.maxRegularSector, Int(current) < miniFAT.count else { throw KaitoError.malformed("cfb mini chain") }
                guard seen.insert(current).inserted, UInt64(seen.count) <= needed else { throw KaitoError.malformed("cfb mini chain cycle") }
                let miniOffset = UInt64(current) * miniSize
                let length = min(remaining, miniSize)
                guard miniOffset + length <= miniStreamSize else { throw KaitoError.malformed("cfb mini sector outside the mini stream") }
                let index = Int(miniOffset / sectorSize)
                guard index < miniStreamSectors.count else { throw KaitoError.malformed("cfb mini stream chain") }
                let fileOffset = UInt64(miniStreamSectors[index] + 1) * sectorSize + miniOffset % sectorSize
                if let last = runs.last, last.offset + last.length == fileOffset {
                    runs[runs.count - 1].length += length
                } else {
                    runs.append((fileOffset, length))
                }
                remaining -= length
                current = miniFAT[Int(current)]
            }
        } else {
            let needed = (size + sectorSize - 1) / sectorSize
            let sectors = try Self.chain(from: record.startSector, fat: fat, sectorCount: sectorCount, maximumSectors: needed, label: "stream")
            guard UInt64(sectors.count) == needed else { throw KaitoError.truncated }
            var remaining = size
            for location in sectors {
                let fileOffset = UInt64(location + 1) * sectorSize
                let length = min(remaining, sectorSize)
                if let last = runs.last, last.offset + last.length == fileOffset {
                    runs[runs.count - 1].length += length
                } else {
                    runs.append((fileOffset, length))
                }
                remaining -= length
            }
        }
        for run in runs { guard run.offset + run.length <= source.length else { throw KaitoError.truncated } }
        if runs.count == 1 {
            return try EntryStream(source: source, offset: runs[0].offset, length: runs[0].length, limits: limits)
        }
        return try EntryStream(decompressor: ByteRunDecompressor(source: source, runs: runs), length: size,
                               expectedCRC32: nil, entryIndex: entry.index, limits: limits)
    }
}
