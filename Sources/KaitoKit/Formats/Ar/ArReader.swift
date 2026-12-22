import Foundation

// ar(5)、System V ABI、SDK ar.h / mach-o/ranlib.h、Solaris ar.h(3HEAD)、
// GNU binutils の manual、deb(5) に基づく利用者提供 byte 表・prose だけを
// 形式入力としたクリーンルーム実装。XADMaster / The Unarchiver / libarchive /
// GNU binutils / LLVM / ELF Tool Chain の実装 source は参照しない。
final class ArReader: FormatReader {
    enum ArMagic { case normal, thin }
    static let maximumNameSize: UInt64 = 65_536
    private struct Record {
        let header: ArHeader
        let headerOffset, offset, size: UInt64
        let incomplete: Bool
    }
    private struct Pending {
        let name: [UInt8]
        let nameForm: String
        let record: Record
    }
    let format: ArchiveFormat = .ar
    let entries: [ArchiveEntry]
    let nameCodec: ArchiveNameEncoding?
    private let source: any ByteSource
    private let records: [Record]

    static func magic(_ prefix: [UInt8]) -> ArMagic? {
        if prefix.starts(with: Array("!<arch>\n".utf8)) { return .normal }
        if prefix.starts(with: Array("!<thin>\n".utf8)) { return .thin }
        return nil
    }

    static func isPlausibleArchive(_ prefix: [UInt8], sourceLength: UInt64) -> Bool {
        guard magic(prefix) != nil else { return false }
        if sourceLength == 8 { return true }
        guard sourceLength >= 68, prefix.count >= 68 else { return false }
        return prefix[66] == 0x60 && prefix[67] == 0x0A
    }

    init(source: any ByteSource, options: ReaderOptions) throws {
        self.source = source
        let limits = options.limits
        // 本文を飛び越す header の走査だけを窓に通す。entry の stream は元の source を読む。
        let window = HeaderWindowByteSource(base: source,
            planner: HeaderReadPlanner(options.resolvedInputLatency(for: source) == .high ? .adaptive : .fixed(16 << 10)),
            maximumReadSize: max(1, Int(clamping: limits.maxMetadataSize)))
        let prefix = try readByteRange(source: window, offset: 0, count: Checked.toInt(min(8, source.length)))
        switch Self.magic(prefix) {
        case nil: throw KaitoError.unsupportedFormat
        case .thin: throw KaitoError.unsupportedMethod("thin ar archive")
        case .normal: break
        }
        var offset: UInt64 = 8
        var table: (offset: UInt64, size: UInt64)?
        var tableBytes: [UInt8]?
        var metadata: UInt64 = 0
        var pending: [Pending] = []
        func checkNameSize(_ size: UInt64) throws {
            guard size <= Self.maximumNameSize, size <= limits.maxMetadataSize else {
                throw KaitoError.limitExceeded("ar name size")
            }
        }
        var headerCount = 0
        walk: while offset < source.length {
            try checkCancellation(every: headerCount)
            headerCount &+= 1
            guard source.length - offset >= 60 else {
                if options.recoverDamagedArchives { break }
                throw KaitoError.truncated
            }
            let header = try ArHeader(readByteRange(source: window, offset: offset, count: 60))
            guard header.size <= limits.maxEntrySize else { throw KaitoError.limitExceeded("ar entry size") }
            let layout = try header.layout(at: offset)
            var dataOffset = layout.data
            var name: [UInt8] = []
            var nameForm = "plain"
            var hidden = false
            switch try header.nameForm() {
            case .extended(let length):
                try checkNameSize(length)
                guard length > 0, length <= header.size else { throw KaitoError.malformed("ar extended name length") }
                dataOffset = try Checked.add(dataOffset, length)
                guard dataOffset <= source.length else {
                    if options.recoverDamagedArchives { break walk }
                    throw KaitoError.truncated
                }
                name = try readByteRange(source: window, offset: layout.data, count: Checked.toInt(length))
                while name.last == 0 { name.removeLast() }
                nameForm = "bsd-extended"
            case .stringTable:
                guard table == nil else { throw KaitoError.malformed("duplicate ar string table") }
                guard header.size <= limits.maxMetadataSize else { throw KaitoError.limitExceeded("ar string table size") }
                // 名前を決める metadata の欠損は recovery でも受理しない。
                guard layout.end <= source.length else { throw KaitoError.truncated }
                metadata = try Checked.add(metadata, header.size)
                try Checked.size(metadata, limit: limits.maxTotalMetadataSize)
                table = (layout.data, header.size)
                hidden = true
            case .symbolTable:
                // 独立した member の byte 列を保持する。特殊名の末尾 slash も落とさない。
                name = header.nameField
            case .reference(let reference):
                guard let table else { throw KaitoError.malformed("ar string table missing") }
                guard reference < table.size else { throw KaitoError.malformed("ar string table offset") }
                if tableBytes == nil {
                    // 表は走査位置より前にある。窓を巻き戻さず、一度だけ元の source から読む。
                    tableBytes = try readByteRange(source: source, offset: table.offset, count: Checked.toInt(table.size))
                }
                let bytes = tableBytes ?? []
                var end = try Checked.toInt(reference)
                let start = end
                // 内部の '/' はパス区切り。LF / NUL / 表の終端まで走査し、末尾 '/' だけ除く。
                while end < bytes.count, bytes[end] != 10, bytes[end] != 0 {
                    guard UInt64(end - start) <= Self.maximumNameSize else { throw KaitoError.limitExceeded("ar name size") }
                    end += 1
                }
                if end > start, bytes[end - 1] == 47 { end -= 1 }
                try checkNameSize(UInt64(end - start))
                name = Array(bytes[start..<end])
                nameForm = "string-table"
            case .plain(let bytes):
                name = bytes
            }
            if !hidden {
                try checkNameSize(UInt64(name.count))
                guard !name.isEmpty else { throw KaitoError.malformed("ar empty member name") }
                guard !name.contains(0) else { throw KaitoError.malformed("ar member name contains NUL") }
                // BSD symbol table も、上で #1/LEN を解決した通常の member として公開する。
            }
            let incomplete = layout.end > source.length
            guard !incomplete || options.recoverDamagedArchives else { throw KaitoError.truncated }
            if !hidden {
                guard pending.count < limits.maxEntryCount else { throw KaitoError.limitExceeded("ar entry count") }
                metadata = try Checked.add(metadata, UInt64(256 + name.count))
                try Checked.size(metadata, limit: limits.maxTotalMetadataSize)
                let size = try Checked.sub(min(layout.end, source.length), dataOffset)
                pending.append(Pending(name: name, nameForm: nameForm,
                    record: Record(header: header, headerOffset: offset, offset: dataOffset, size: size, incomplete: incomplete)))
            }
            guard layout.next > offset else { throw KaitoError.malformed("ar member does not advance") }
            window.noteBlock(offset: offset, nextOffset: layout.next)
            // 奇数サイズの pad は ar_size の外。最後の pad だけ欠ける場合は許容する。
            offset = min(layout.next, source.length)
            if incomplete { break }
        }
        let names = ArchiveNameResolver(undeclaredNames: pending.map(\.name), policy: options.encodingPolicy, limits: limits)
        var entries: [ArchiveEntry] = []
        // 表と pending を保持したまま復号名・component を追加するため、合算で制限する。
        for (index, item) in pending.enumerated() {
            try checkCancellation(every: index)
            let record = item.record, header = record.header
            let name = names.resolve(item.name)
            let parts = try ArchivePath.components(of: name, limit: limits.maxPathComponentCount, label: "ar path component count")
            var specific = ["nameForm": item.nameForm, "headerOffset": String(record.headerOffset)]
            if let uid = header.uid { specific["uid"] = String(uid) }
            if let gid = header.gid { specific["gid"] = String(gid) }
            var cost = UInt64(name.utf8.count + parts.count * MemoryLayout<String>.stride)
            for part in parts { cost = try Checked.add(cost, UInt64(part.utf8.count)) }
            for (key, value) in specific { cost = try Checked.add(cost, UInt64(key.utf8.count + value.utf8.count)) }
            metadata = try Checked.add(metadata, cost)
            try Checked.size(metadata, limit: limits.maxTotalMetadataSize)
            entries.append(ArchiveEntry(index: entries.count,
                rawName: RawName(bytes: item.name, declaredEncoding: nil, isDirectoryHint: false),
                name: name, pathComponents: parts, kind: .file, uncompressedSize: record.size, compressedSize: record.size,
                modificationDate: header.date.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                posixPermissions: header.mode.map { UInt16($0 & 0o7777) }, isEncrypted: false, solidGroup: -1,
                crc32: nil, methodDescription: "ar (stored)", formatSpecific: specific, isIncomplete: record.incomplete))
        }
        self.entries = entries
        records = pending.map(\.record)
        nameCodec = names.archiveEncoding
    }

    private init(source: any ByteSource, entries: [ArchiveEntry], nameCodec: ArchiveNameEncoding?, records: [Record]) {
        self.source = source
        self.entries = entries
        self.nameCodec = nameCodec
        self.records = records
    }

    func reopened(options: ReaderOptions) -> sending (any FormatReader)? {
        // 一覧と record は不変で、reader ごとの可変状態は無い。
        ArReader(source: source, entries: entries, nameCodec: nameCodec, records: records)
    }

    func stream(for entry: ArchiveEntry, limits: ReadLimits) throws -> EntryStream {
        try recordIndex(of: entry, label: "ar")
        let record = records[entry.index]
        if record.incomplete {
            // record.size は実在する byte 数なので、ZIP・LHA・RAR5 の無圧縮と同じく RecoveryDecompressor で包まずに一括で読む。
            return try EntryStream(
                decompressor: CopyDecompressor(source: source, offset: record.offset, compressedSize: record.size),
                length: nil, expectedCRC32: nil, entryIndex: entry.index, limits: limits)
        }
        return try EntryStream(source: source, offset: record.offset, length: record.size, limits: limits)
    }
}
