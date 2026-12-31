import Foundation

// extra field の分解と、中央 header・local header・復旧が共有する extra の解釈（ZIP64・Unicode path・日時）。
// APPNOTE §4.5 / §4.6。

/// header ID と本体に分けた一つの extra field。
struct ZipExtraField {
    let identifier: UInt16
    let data: [UInt8]
}

/// 中央 header の extra 領域を先頭から辿り、field を (ID, 本体の範囲) で返す。範囲は元の配列の添字で、本体の写しも配列も作らない。
/// 返す field と投げる誤りは `ZipExtraFields.parse` の `.ignoreUnparsableTail` と同じで、解けない末尾は捨てる。
struct ZipExtraFieldIterator {
    private var cursor: ZipByteCursor
    private var remainingRecords: Int

    init(_ bytes: [UInt8], in range: Range<Int>, recordLimit: Int) throws {
        guard recordLimit >= 0 else {
            throw KaitoError.limitExceeded("ZIP extra-field record count")
        }
        cursor = ZipByteCursor(bytes, in: range)
        remainingRecords = recordLimit
    }

    /// 領域を終えたら nil。末尾を捨てた後も nil を返し続ける。
    mutating func next() throws -> (identifier: UInt16, range: Range<Int>)? {
        guard cursor.remaining >= 4 else { return nil }
        guard remainingRecords > 0 else {
            throw KaitoError.limitExceeded("ZIP extra-field record count")
        }
        remainingRecords -= 1
        let identifier = try cursor.readUInt16LE()
        let length = Int(try cursor.readUInt16LE())
        guard length <= cursor.remaining else {
            try cursor.skip(cursor.remaining)
            return nil
        }
        return (identifier, try cursor.readRange(length))
    }
}

/// 中央 header の extra のうち、解析が使う field の位置。作るときに全 field を一度だけ辿るので、
/// field 数の上限の誤りは、どの値の解釈よりも先に出る。
struct ZipCentralExtraFields {
    /// 同じ ID の field のうち最初のものと、二つ目以降があるか。
    struct Occurrence {
        private(set) var first: Range<Int>?
        private(set) var repeats = false

        /// `ZipExtraFields.unique` と同じく、二つ以上あれば nil。
        var unique: Range<Int>? { repeats ? nil : first }

        fileprivate mutating func add(_ range: Range<Int>) {
            if first == nil { first = range } else { repeats = true }
        }
    }

    let bytes: [UInt8]
    private let range: Range<Int>
    private let recordLimit: Int
    private(set) var zip64 = Occurrence()
    private(set) var winZipAES = Occurrence()
    private(set) var extendedTimestamp = Occurrence()
    private(set) var ntfs = Occurrence()
    private(set) var unicodePath = Occurrence()

    init(_ bytes: [UInt8], in range: Range<Int>, recordLimit: Int) throws {
        self.bytes = bytes
        self.range = range
        self.recordLimit = recordLimit
        var fields = try makeIterator()
        while let field = try fields.next() {
            switch field.identifier {
            case ZipExtraFieldID.zip64: zip64.add(field.range)
            case ZipExtraFieldID.winZipAES: winZipAES.add(field.range)
            case ZipExtraFieldID.extendedTimestamp: extendedTimestamp.add(field.range)
            case ZipExtraFieldID.ntfs: ntfs.add(field.range)
            case ZipExtraFieldID.unicodePath: unicodePath.add(field.range)
            default: break
            }
        }
    }

    func makeIterator() throws -> ZipExtraFieldIterator {
        try ZipExtraFieldIterator(bytes, in: range, recordLimit: recordLimit)
    }
}

enum ZipExtraFields {
    /// 4 byte 未満の端数や、長さが残りを超える field が末尾にあるときの扱い。
    /// `.zeroPadding` は 0 だけの端数を許し（local header）、`.ignoreUnparsableTail` は解けない末尾を捨てる（中央 header）。
    enum TailPolicy {
        case strict
        case zeroPadding
        case ignoreUnparsableTail
    }

    /// extra 領域を field に分ける。field 数が `recordLimit` に達すると limitExceeded。
    static func parse(
        _ bytes: [UInt8],
        recordLimit: Int,
        tailPolicy: TailPolicy = .strict
    ) throws -> [ZipExtraField] {
        guard recordLimit >= 0 else {
            throw KaitoError.limitExceeded("ZIP extra-field record count")
        }
        var cursor = ZipByteCursor(bytes)
        var fields: [ZipExtraField] = []
        while cursor.remaining > 0 {
            guard cursor.remaining >= 4 else {
                switch tailPolicy {
                case .ignoreUnparsableTail:
                    return fields
                case .zeroPadding:
                    let tail = try cursor.readBytes(cursor.remaining)
                    guard tail.allSatisfy({ $0 == 0 }) else {
                        throw KaitoError.malformed("truncated ZIP extra-field header")
                    }
                    return fields
                case .strict:
                    break
                }
                throw KaitoError.malformed("truncated ZIP extra-field header")
            }
            guard fields.count < recordLimit else {
                throw KaitoError.limitExceeded("ZIP extra-field record count")
            }
            let identifier = try cursor.readUInt16LE()
            let length = Int(try cursor.readUInt16LE())
            guard length <= cursor.remaining else {
                if tailPolicy == .ignoreUnparsableTail {
                    return fields
                }
                throw KaitoError.malformed("ZIP extra field overruns its containing header")
            }
            fields.append(ZipExtraField(
                identifier: identifier,
                data: try cursor.readBytes(length)
            ))
        }
        return fields
    }

    /// 同じ ID が二つ以上あれば nil。
    static func unique(
        _ identifier: UInt16,
        in fields: [ZipExtraField]
    ) -> [UInt8]? {
        var result: [UInt8]?
        for field in fields where field.identifier == identifier {
            guard result == nil else { return nil }
            result = field.data
        }
        return result
    }

    /// ZIP64 extra で 0xFFFF / 0xFFFFFFFF の欄を置き換えた後の値。
    struct ZIP64Values {
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let diskStart: UInt32
    }

    /// `parse` で分けた field から読む形。
    static func resolveZIP64Values(
        compressed32: UInt32,
        uncompressed32: UInt32,
        localOffset32: UInt32,
        diskStart16: UInt16,
        fields: [ZipExtraField]
    ) throws -> ZIP64Values {
        try resolveZIP64Values(
            compressed32: compressed32,
            uncompressed32: uncompressed32,
            localOffset32: localOffset32,
            diskStart16: diskStart16,
            extra: unique(ZipExtraFieldID.zip64, in: fields).map { ZipByteCursor($0) }
        )
    }

    /// 0xFFFFFFFF / 0xFFFF の欄だけを、ZIP64 extra から APPNOTE の順（展開後・圧縮後・offset・disk）に読む。
    /// `extra` は唯一の ZIP64 field の本体。無いか重複していれば nil。
    static func resolveZIP64Values(
        compressed32: UInt32,
        uncompressed32: UInt32,
        localOffset32: UInt32,
        diskStart16: UInt16,
        extra: ZipByteCursor?
    ) throws -> ZIP64Values {
        let needsZIP64 = compressed32 == UInt32.max
            || uncompressed32 == UInt32.max
            || localOffset32 == UInt32.max
            || diskStart16 == UInt16.max
        guard needsZIP64 else {
            return ZIP64Values(
                compressedSize: UInt64(compressed32),
                uncompressedSize: UInt64(uncompressed32),
                localHeaderOffset: UInt64(localOffset32),
                diskStart: UInt32(diskStart16)
            )
        }
        guard var cursor = extra else {
            throw KaitoError.malformed("ZIP64 central values are missing")
        }
        let uncompressed = uncompressed32 == UInt32.max
            ? try cursor.readUInt64LE() : UInt64(uncompressed32)
        let compressed = compressed32 == UInt32.max
            ? try cursor.readUInt64LE() : UInt64(compressed32)
        let local = localOffset32 == UInt32.max
            ? try cursor.readUInt64LE() : UInt64(localOffset32)
        let disk = diskStart16 == UInt16.max
            ? try cursor.readUInt32LE() : UInt32(diskStart16)
        return ZIP64Values(
            compressedSize: compressed,
            uncompressedSize: uncompressed,
            localHeaderOffset: local,
            diskStart: disk
        )
    }

    /// Info-ZIP Unicode Path extra（version 1）。元の名前の CRC-32 が一致するときだけ UTF-8 名を返す。
    /// 複数あれば、条件を満たす最初のもの。`rawName` は `fields.bytes` の範囲。
    static func unicodePath(
        in fields: ZipCentralExtraFields,
        rawName: Range<Int>
    ) throws -> String? {
        guard fields.unicodePath.first != nil else { return nil }
        let bytes = fields.bytes
        var crc = CRC32()
        bytes.withUnsafeBytes { crc.update(UnsafeRawBufferPointer(rebasing: $0[rawName])) }
        var iterator = try fields.makeIterator()
        while let field = try iterator.next() {
            guard field.identifier == ZipExtraFieldID.unicodePath,
                  field.range.count >= 5, bytes[field.range.lowerBound] == 1,
                  LittleEndian.uint32(bytes, at: field.range.lowerBound + 1) == crc.value else { continue }
            let nameBytes = Array(bytes[field.range.dropFirst(5)])
            guard let decoded = EncodingDetector.decode(bytes: nameBytes, as: .utf8),
                  !decoded.isEmpty else { continue }
            return decoded
        }
        return nil
    }

    /// NTFS extra、extended timestamp extra の mtime、DOS 日時の順に更新日時を決める。
    static func modificationDate(
        fields: ZipCentralExtraFields,
        dosDate: UInt16,
        dosTime: UInt16,
        dosTimestampDecoder: inout DOSTimestampDecoder
    ) throws -> Date? {
        let bytes = fields.bytes
        var unixDate: Date?
        if let timestamp = fields.extendedTimestamp.first,
           timestamp.count >= 5,
           bytes[timestamp.lowerBound] & 0x01 != 0 {
            let seconds = Int32(bitPattern: LittleEndian.uint32(bytes, at: timestamp.lowerBound + 1))
            unixDate = Date(timeIntervalSince1970: TimeInterval(seconds))
        }

        var ntfsDate: Date?
        if let ntfs = fields.ntfs.first,
           ntfs.count >= 4 {
            var cursor = ZipByteCursor(bytes, in: ntfs)
            try cursor.skip(4)
            while cursor.remaining > 0 {
                guard cursor.remaining >= 4 else {
                    throw KaitoError.malformed("truncated ZIP NTFS extra field")
                }
                let tag = try cursor.readUInt16LE()
                let length = Int(try cursor.readUInt16LE())
                guard length <= cursor.remaining else {
                    throw KaitoError.malformed("ZIP NTFS attribute overruns its extra field")
                }
                if tag == 1, length >= 8 {
                    let ticks = try cursor.readUInt64LE()
                    let interval = WindowsFileTime.secondsSince1970(ticks: ticks)
                    guard interval.isFinite else {
                        throw KaitoError.malformed("ZIP NTFS timestamp is out of range")
                    }
                    ntfsDate = Date(timeIntervalSince1970: interval)
                    break
                }
                try cursor.skip(length)
            }
        }
        if let ntfsDate { return ntfsDate }
        if let unixDate { return unixDate }
        return try dosTimestampDecoder.modificationDate(date: dosDate, time: dosTime)
    }
}
