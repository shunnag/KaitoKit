import Foundation
@testable import KaitoKit
import XCTest

/// 中央ディレクトリを読む二つの走査（全名を調べる前段と、entry を作る本段）の、外から見える動きを固定する。
/// 前段の構造の誤りは、どの entry のものでも本段の誤りより先に出る。
final class ZipCentralDirectoryPrepassTests: XCTestCase {
    // MARK: - ZipByteCursor

    func testCursorReadsLittleEndianIntegersUpToTheLastByte() throws {
        let bytes = (0..<20).map { UInt8(truncatingIfNeeded: $0 * 37 + 0x81) }
        for count in 0...bytes.count {
            let prefix = Array(bytes.prefix(count))
            for offset in 0...count {
                func check<Value: FixedWidthInteger & UnsignedInteger>(
                    _ read: (inout ZipByteCursor) throws -> Value, line: UInt = #line
                ) throws {
                    var cursor = ZipByteCursor(prefix)
                    try cursor.skip(offset)
                    let width = Value.bitWidth / 8
                    guard width <= count - offset else {
                        XCTAssertThrowsError(try read(&cursor), line: line) {
                            XCTAssertEqual($0 as? KaitoError, .truncated, line: line)
                        }
                        return
                    }
                    let expected = (0..<width).reduce(UInt64(0)) { $0 | UInt64(bytes[offset + $1]) << UInt64($1 * 8) }
                    let value = try read(&cursor)
                    XCTAssertEqual(UInt64(value), expected, "count=\(count) offset=\(offset)", line: line)
                    XCTAssertEqual(cursor.remaining, count - offset - width, line: line)
                }
                try check { try $0.readUInt8() }
                try check { try $0.readUInt16LE() }
                try check { try $0.readUInt32LE() }
                try check { try $0.readUInt64LE() }
            }
        }
    }

    func testCursorCopiesAndSkipsOnlyWithinItsBytes() throws {
        let bytes: [UInt8] = [1, 2, 3, 4, 5]
        for offset in 0...bytes.count {
            for count in -1...(bytes.count + 1) {
                var reading = ZipByteCursor(bytes), skipping = reading
                try reading.skip(offset)
                try skipping.skip(offset)
                if count >= 0, count <= bytes.count - offset {
                    XCTAssertEqual(try reading.readBytes(count), Array(bytes[offset..<(offset + count)]))
                    try skipping.skip(count)
                    XCTAssertEqual(reading.remaining, bytes.count - offset - count)
                    XCTAssertEqual(skipping.remaining, reading.remaining)
                } else {
                    XCTAssertThrowsError(try reading.readBytes(count)) { XCTAssertEqual($0 as? KaitoError, .truncated) }
                    XCTAssertThrowsError(try skipping.skip(count)) { XCTAssertEqual($0 as? KaitoError, .truncated) }
                }
            }
        }
    }

    // MARK: - ZipExtraFieldIterator

    func testExtraFieldIteratorMatchesTheParserOnRandomRegions() throws {
        var random = ZipDeterministicRandom(state: 0x7A69_7065)
        var parsed = 0, limited = 0
        for iteration in 0..<20_000 {
            var region: [UInt8] = []
            for _ in 0..<random.next(6) {
                let identifiers: [UInt16] = [0x0001, 0x000A, 0x5455, 0x7875, 0x7075, 0x9901, 0, UInt16(random.next(65_536))]
                let count = random.next(4) == 0 ? 0 : random.next(24)
                region.appendLittleEndian(identifiers[random.next(identifiers.count)])
                region.appendLittleEndian(UInt16(count))
                region += (0..<count).map { _ in UInt8(random.next(256)) }
            }
            switch random.next(4) {
            case 0: region.removeLast(random.next(region.count + 1))
            case 1: region += (0..<random.next(8)).map { _ in random.next(2) == 0 ? 0 : UInt8(random.next(256)) }
            case 2 where !region.isEmpty: region[random.next(region.count)] = UInt8(random.next(256))
            default: break
            }
            let limit = random.next(3) == 0 ? 65_536 : random.next(8) - 1
            if try assertSameFields(region, recordLimit: limit, "iteration=\(iteration)") { parsed += 1 } else { limited += 1 }
        }
        XCTAssertGreaterThan(parsed, 1_000)
        XCTAssertGreaterThan(limited, 1_000)
    }

    func testExtraFieldIteratorMatchesTheParserAtEveryTruncation() throws {
        let region = try [field(0x5455, [1, 1, 2, 3, 4]), field(0x7875, [1, 4, 0, 0, 0, 0, 4, 0, 0, 0, 0]),
                          field(0x7875, []), field(0x0001, [UInt8](repeating: 0, count: 8))].reduce(into: [UInt8]()) { $0 += $1 }
        for count in 0...region.count {
            for limit in -1...5 { try assertSameFields(Array(region.prefix(count)), recordLimit: limit, "count=\(count) limit=\(limit)") }
        }
    }

    /// 前後に別の byte がある配列の一範囲を辿った結果を、その範囲だけを渡した `ZipExtraFields.parse` と比べる。
    /// 両方が field を返せば true、同じ誤りを投げれば false。
    @discardableResult
    private func assertSameFields(_ region: [UInt8], recordLimit: Int, _ label: String, line: UInt = #line) throws -> Bool {
        let bytes: [UInt8] = [0x55, 0x54, 1] + region + [0, 0, 1, 0, 0x7F]
        let range = 3..<(3 + region.count)
        let expected = ZipTestOutcome<[[String]]> {
            try ZipExtraFields.parse(region, recordLimit: recordLimit, tailPolicy: .ignoreUnparsableTail)
                .map { [$0.identifier.description, $0.data.description] }
        }
        let actual = ZipTestOutcome<[[String]]> {
            var iterator = try ZipExtraFieldIterator(bytes, in: range, recordLimit: recordLimit)
            var fields: [[String]] = []
            while let field = try iterator.next() {
                XCTAssertTrue(range.lowerBound <= field.range.lowerBound && field.range.upperBound <= range.upperBound, label, line: line)
                fields.append([field.identifier.description, Array(bytes[field.range]).description])
            }
            XCTAssertNil(try iterator.next(), label, line: line)
            return fields
        }
        XCTAssertEqual(actual, expected, "\(label) region=\(region)", line: line)
        if case .success = expected { return true }
        XCTAssertEqual(expected, .failure(String(describing: KaitoError.limitExceeded("ZIP extra-field record count"))), label, line: line)
        return false
    }

    // MARK: - extra field から決まる公開値

    func testModificationDateUsesTheFirstTimestampFieldOfEachKind() throws {
        let plain = try open([HandZipEntry(name: "plain")])
        let dos = try XCTUnwrap(plain.entries[0].modificationDate)
        let ut = try ZipTestSupport.extendedTimestampExtra(seconds: 1_600_000_000)
        let laterUT = try ZipTestSupport.extendedTimestampExtra(seconds: 1_650_000_000)
        let ux = try field(0x7875, [1, 4, 0xE8, 3, 0, 0, 4, 0xE8, 3, 0, 0])
        let ntfs = try ZipTestSupport.ntfsTimestampExtra(secondsSince1970: 1_500_000_000)
        let laterNTFS = try ZipTestSupport.ntfsTimestampExtra(secondsSince1970: 1_550_000_000)
        let laterNTFSTime: [UInt8] = [0, 0, 0, 0, 2, 0, 1, 0, 9] + ntfs.dropFirst(8)
        let unixDate = Date(timeIntervalSince1970: 1_600_000_000), ntfsDate = Date(timeIntervalSince1970: 1_500_000_000)
        let cases: [(name: String, extra: Data, date: Date?)] = [
            ("no extra", Data(), dos),
            ("UT", ut, unixDate),
            ("UT and ux", ut + ux, unixDate),
            ("ux and UT", ux + ut, unixDate),
            ("ux only", ux, dos),
            ("UT before 1970", try field(0x5455, [1, 0xFF, 0xFF, 0xFF, 0xFF]), Date(timeIntervalSince1970: -1)),
            ("UT without mtime", try field(0x5455, [2, 0, 0, 0, 0x5F]), dos),
            ("short UT", try field(0x5455, [1, 0, 0, 0]), dos),
            ("empty UT", try field(0x5455, []), dos),
            ("only the first UT counts", try field(0x5455, [1]) + ut, dos),
            ("two UT", ut + laterUT, unixDate),
            ("NTFS", ntfs, ntfsDate),
            ("two NTFS", ntfs + laterNTFS, ntfsDate),
            ("NTFS wins over UT", ut + ntfs, ntfsDate),
            ("NTFS after another attribute", try field(0x000A, laterNTFSTime), ntfsDate),
            ("NTFS without attributes", try field(0x000A, [0, 0, 0, 0]) + ut, unixDate),
            ("NTFS shorter than its reserved bytes", try field(0x000A, [0, 0, 0]) + ut, unixDate),
            ("NTFS time attribute too short", try field(0x000A, [0, 0, 0, 0, 1, 0, 1, 0, 9]) + ut, unixDate),
            // 壊れた NTFS は UT や DOS 日時に置き換えず、日時なしにする。
            ("NTFS attribute overrun", try field(0x000A, [0, 0, 0, 0, 1, 0, 24, 0, 9]) + ut, nil),
            ("truncated NTFS attribute header", try field(0x000A, [0, 0, 0, 0, 1, 0]) + ut, nil),
            ("unparsable tail after UT", ut + Data([1, 2, 3]), unixDate),
            ("overrunning field after UT", ut + Data([0x0A, 0, 24, 0, 1]), unixDate),
            ("overrunning UT", Data(ut.dropLast()), dos),
        ]
        for flags: UInt16 in [0, 0x0800] {
            let reader = try open(cases.enumerated().map {
                HandZipEntry(name: "entry-\($0.offset)", flags: flags, centralExtra: $0.element.extra)
            })
            XCTAssertEqual(reader.entries.count, cases.count)
            for (entry, expected) in zip(reader.entries, cases) {
                XCTAssertEqual(entry.modificationDate, expected.date, "\(expected.name), flags=\(flags)")
            }
        }
    }

    func testUnicodePathTakesTheFirstFieldThatMatchesTheRawName() throws {
        let raw = Array("raw.txt".utf8)
        func path(_ name: String, validCRC: Bool = true) throws -> Data {
            try ZipTestSupport.unicodePathExtra(rawName: raw, unicodeName: name, validCRC: validCRC)
        }
        let good = try path("統一.txt")
        var wrongVersion = good
        wrongVersion[4] = 2
        var invalidUTF8 = good
        invalidUTF8[invalidUTF8.count - 5] = 0xFF
        let ut = try ZipTestSupport.extendedTimestampExtra(seconds: 1_600_000_000)
        let cases: [(extra: Data, name: String)] = [
            (Data(), "raw.txt"),
            (good, "統一.txt"),
            (ut + good, "統一.txt"),
            (try path("統一.txt", validCRC: false), "raw.txt"),
            (wrongVersion, "raw.txt"),
            (try path(""), "raw.txt"),
            (try field(0x7075, [1, 0, 0, 0]), "raw.txt"),
            (invalidUTF8, "raw.txt"),
            (try path("違う.txt", validCRC: false) + good, "統一.txt"),
            (invalidUTF8 + ut + good, "統一.txt"),
            (good + (try path("後.txt")), "統一.txt"),
            (good + Data([0x75, 0x70, 0xFF]), "統一.txt"),
            (Data(good.dropLast()), "raw.txt"),
        ]
        let reader = try open(cases.map { HandZipEntry(rawName: raw, centralExtra: $0.extra) })
        XCTAssertEqual(reader.entries.map(\.name), cases.map(\.name))
        XCTAssertTrue(reader.entries.allSatisfy { $0.rawName.bytes == raw })
        XCTAssertNil(reader.nameCodec)
        // 名前が UTF-8 と宣言されていれば、Unicode path は使わない。
        let declared = try open([HandZipEntry(rawName: raw, flags: 0x0800, centralExtra: good)])
        XCTAssertEqual(declared.entries.map(\.name), ["raw.txt"])
    }

    func testOnlyUndecoratedNamesTakePartInTheArchiveEncoding() throws {
        let japanese = ["書庫/第一頁.jpg", "書庫/第二頁.jpg", "画像/表紙.png", "資料/目次.txt"]
        let sjis = try japanese.map { Array(try XCTUnwrap($0.data(using: .shiftJIS))) }
        let utf8 = Array("合計.txt".utf8)
        let overridden = sjis[0]
        let entries = [
            HandZipEntry(rawName: sjis[0]),
            HandZipEntry(rawName: Array("ascii.txt".utf8)),
            HandZipEntry(rawName: utf8),
            HandZipEntry(rawName: sjis[1]),
            HandZipEntry(rawName: overridden,
                         centralExtra: try ZipTestSupport.unicodePathExtra(rawName: overridden, unicodeName: "上書き.jpg")),
            HandZipEntry(rawName: utf8, flags: 0x0800),
            HandZipEntry(rawName: sjis[2]),
            HandZipEntry(rawName: sjis[3], versionMadeBy: 0x0314),
        ]
        let names = [japanese[0], "ascii.txt", "合計.txt", japanese[1], "上書き.jpg", "合計.txt", japanese[2], japanese[3]]
        for policy in [EncodingPolicy.automatic(), .automatic(likelyLanguage: nil)] {
            // 推定に参加するのは Shift_JIS の四つだけで、そのうち三つは Windows 由来。
            let encoding = try XCTUnwrap(EncodingDetector.detectArchiveNameEncoding(names: sjis, policy: policy, fromWindows: true))
            let decoded = sjis.map { EncodingDetector.decode(bytes: $0, using: encoding) }
            let reader = try open(entries, policy: policy)
            XCTAssertEqual(reader.nameCodec, encoding)
            XCTAssertEqual(reader.entries.map(\.name),
                           [decoded[0], "ascii.txt", "合計.txt", decoded[1], "上書き.jpg", "合計.txt", decoded[2], decoded[3]])
        }
        let fixed = try open(entries, policy: .fixed(.shiftJIS))
        XCTAssertEqual(fixed.nameEncoding, .shiftJIS)
        XCTAssertEqual(fixed.entries[2].name, EncodingDetector.resolveUndeclaredName(
            bytes: utf8, policy: .fixed(.shiftJIS), archiveEncoding: .foundation(.shiftJIS), fromWindows: true).string)
        XCTAssertEqual(fixed.entries.indices.filter { $0 != 2 }.map { fixed.entries[$0].name },
                       names.indices.filter { $0 != 2 }.map { names[$0] })
        for reader in [fixed, try open(entries, policy: .utf8Only), try open(entries, policy: .tcvn3)] {
            XCTAssertEqual(reader.entries.map(\.rawName.bytes), entries.map(\.rawName))
            XCTAssertEqual(reader.entries[4].name, "上書き.jpg")
            XCTAssertEqual(reader.entries[5].name, "合計.txt")
        }
    }

    func testZIP64AndAESFieldsAreFoundBetweenOtherFields() throws {
        let ut = try ZipTestSupport.extendedTimestampExtra(seconds: 1_600_000_000)
        let zip64 = try ZipTestSupport.zip64Extra(values: [3, 3])
        let aes = try field(0x9901, [2, 0, 0x41, 0x45, 3, 8, 0])
        let reader = try open([
            HandZipEntry(name: "wide", uncompressedData: Data([1, 2, 3]), flags: 0, centralExtra: ut + zip64,
                         centralCompressedSize: .max, centralUncompressedSize: .max),
            HandZipEntry(name: "aes", uncompressedData: Data(count: 40), method: 99, flags: 1,
                         centralExtra: ut + aes, centralCRC32: 0),
            // 番兵値が無ければ ZIP64 の field は値を変えず、重複しても誤りではない。
            HandZipEntry(name: "unused", uncompressedData: Data([1, 2, 3]), flags: 0, centralExtra: zip64 + ut + zip64),
        ])
        XCTAssertEqual(reader.entries.map(\.uncompressedSize), [3, 40, 3])
        XCTAssertEqual(reader.entries.map(\.compressedSize), [3, 40, 3])
        XCTAssertEqual(reader.entries.map(\.methodDescription), ["stored", "deflate", "stored"])
        XCTAssertEqual(reader.entries.map { $0.formatSpecific["encryption"] }, ["none", "AES-256", "none"])
        XCTAssertEqual(reader.entries.map(\.crc32), [CRC32.checksum([1, 2, 3]), nil, CRC32.checksum([1, 2, 3])])
        XCTAssertTrue(reader.entries.allSatisfy { $0.modificationDate == Date(timeIntervalSince1970: 1_600_000_000) })
        XCTAssertEqual(try [0, 2].map { try reader.rawRecord(for: reader.entries[$0], limits: ReadLimits())?.formatSpecific["isZIP64"] },
                       ["true", "true"])
    }

    /// 要る ZIP64 と AES の field は一つだけでなければならない。重複しても最初のものを使わず、欠けても補わない。
    func testRepeatedOrMissingZIP64AndAESFieldsAreRejected() throws {
        let ut = try ZipTestSupport.extendedTimestampExtra(seconds: 1_600_000_000)
        let zip64 = try ZipTestSupport.zip64Extra(values: [3, 3])
        let aes = try field(0x9901, [2, 0, 0x41, 0x45, 3, 8, 0])
        func wide(_ extra: Data) -> HandZipEntry {
            HandZipEntry(name: "wide", uncompressedData: Data([1, 2, 3]), flags: 0, centralExtra: extra,
                         centralCompressedSize: .max, centralUncompressedSize: .max)
        }
        func encrypted(_ extra: Data) -> HandZipEntry {
            HandZipEntry(name: "aes", uncompressedData: Data(count: 40), method: 99, flags: 1, centralExtra: extra, centralCRC32: 0)
        }
        // 同じ field が一つなら開けるので、下の誤りは重複・欠落・長さだけから出る。
        XCTAssertEqual(try open([wide(zip64 + ut)]).entries.map(\.uncompressedSize), [3])
        XCTAssertEqual(try open([encrypted(aes + ut)]).entries.map(\.methodDescription), ["deflate"])
        let cases: [(name: String, entry: HandZipEntry, error: KaitoError)] = [
            ("two ZIP64", wide(zip64 + ut + zip64), .malformed("ZIP64 central values are missing")),
            ("no ZIP64", wide(ut), .malformed("ZIP64 central values are missing")),
            ("two AES", encrypted(aes + ut + aes), .malformed("ambiguous WinZip AES metadata")),
            ("no AES", encrypted(Data()), .malformed("WinZip AES extra field is missing")),
            ("short AES", encrypted(try field(0x9901, [2, 0, 0x41, 0x45, 3, 8])),
             .malformed("invalid WinZip AES extra-field length")),
        ]
        for item in cases { assertOpen([item.entry], throws: item.error, item.name) }
    }

    // MARK: - 誤りの順

    func testNULIsRejectedInNamesButNotInExtraFields() throws {
        for raw in [[0], [0, 0x61], [0x61, 0], [0x61, 0, 0x62], [0x93, 0xFA, 0]] as [[UInt8]] {
            for flags: UInt16 in [0, 0x0800] {
                assertOpen([HandZipEntry(name: "ok"), HandZipEntry(rawName: raw, flags: flags)],
                           throws: .malformed("ZIP entry name contains NUL"), "\(raw) flags=\(flags)")
            }
        }
        let extra = try field(0x7875, [0, 0, 0]) + Data([0, 0, 0])
        XCTAssertEqual(try open([HandZipEntry(name: "a", flags: 0, centralExtra: extra), HandZipEntry(name: "b")])
            .entries.map(\.name), ["a", "b"])
    }

    func testRecordLimitIsCheckedBeforeTheLengthOfTheNextField() throws {
        let one = try field(0x7875, [7])
        for limit in 0...3 {
            for count in 0...4 {
                // 3 byte の端数は field に数えない。header が揃った超過 field は、長さより先に件数で拒む。
                for (tail, complete) in [(Data(), false), (Data([1, 2, 3]), false), (Data([1, 0, 9, 0]), true)] {
                    let extra = (0..<count).reduce(into: Data()) { data, _ in data.append(one) } + tail
                    let exceeds = count > limit || (count == limit && complete)
                    for flags: UInt16 in [0, 0x0800] {
                        let label = "limit=\(limit) count=\(count) tail=\(tail.count) flags=\(flags)"
                        let entry = HandZipEntry(name: "a", flags: flags, centralExtra: extra)
                        if exceeds {
                            assertOpen([entry], recordLimit: limit, throws: .limitExceeded("ZIP extra-field record count"), label)
                        } else {
                            XCTAssertEqual(try open([entry], recordLimit: limit).entries.map(\.name), ["a"], label)
                        }
                    }
                }
            }
        }
    }

    func testPrepassDefectsPrecedeMainPassDefectsOfEveryEntry() throws {
        let main = try mainPassDefects(), prepass = try prepassDefects()
        for early in prepass {
            for late in main {
                try assertFirstDefect([early, late], early)
                try assertFirstDefect([late, early], early)
                try assertFirstDefect([late, nil, early], early)
            }
            for other in prepass { try assertFirstDefect([nil, early, other], early) }
        }
        for first in main {
            try assertFirstDefect([nil, first], first)
            for second in main { try assertFirstDefect([first, second], first) }
        }
    }

    func testDefectsWithinOneEntryAreReportedInAFixedOrder() throws {
        let main = try mainPassDefects(), prepass = try prepassDefects()
        for first in main.indices { try assertFirstDefect(combining: Array(main[first...]), main[first]) }
        // 空の名前は NUL を含めないので、二つの並びに分けて調べる。
        for excluded in ["empty name", "NUL in name"] {
            let order = prepass.filter { $0.name != excluded }
            for first in order.indices { try assertFirstDefect(combining: Array(order[first...]), order[first]) }
        }
    }

    func testEntryCountMismatchPrecedesMainPassDefects() throws {
        for defect in try mainPassDefects() {
            var bytes = try archive([[defect], []])
            let end = bytes.count - ZipEndRecords.endMinimumSize
            try ZipTestSupport.writeUInt16(1, to: &bytes, at: end + 8)
            try ZipTestSupport.writeUInt16(1, to: &bytes, at: end + 10)
            XCTAssertThrowsError(try open(bytes), defect.name) {
                XCTAssertEqual($0 as? KaitoError, .malformed("ZIP central-directory count does not match its data"), defect.name)
            }
        }
    }

    // MARK: - end record

    func testEachEndRecordSentinelSelectsTheZIP64Record() throws {
        let entries = [HandZipEntry(name: "a.txt", uncompressedData: Data([1])), HandZipEntry(name: "b.txt")]
        let (markerless, layout) = try markerlessZIP64Archive(entries)
        let locator = try XCTUnwrap(layout.zip64LocatorOffset)
        // 位置と幅: disk 番号、中央ディレクトリの disk、disk ごとの件数、件数、大きさ、offset。
        let sentinels = [nil, (4, 2), (6, 2), (8, 2), (10, 2), (12, 4), (16, 4)] as [(offset: Int, width: Int)?]
        for sentinel in sentinels {
            var bytes = markerless
            if let sentinel {
                for index in 0..<sentinel.width { bytes[layout.endRecordOffset + sentinel.offset + index] = 0xFF }
            }
            let label = "sentinel=\(String(describing: sentinel))"
            XCTAssertEqual(try open(bytes).entries.map(\.name), ["a.txt", "b.txt"], label)
            // locator が無ければ、番兵は ZIP64 の誤りになり、番兵の無い EOCD は ZIP32 として読む。
            bytes[locator] = 0
            XCTAssertThrowsError(try open(bytes), label) {
                XCTAssertEqual($0 as? KaitoError, .malformed(
                    sentinel == nil ? "invalid ZIP central-header signature" : "ZIP64 locator is missing"), label)
            }
        }
    }

    func testZIP64EndRecordDefectsKeepTheirErrors() throws {
        let entries = [HandZipEntry(name: "a.txt", uncompressedData: Data([1])), HandZipEntry(name: "b.txt")]
        let base = try ZipTestSupport.makeArchive(entries: entries, forceZIP64End: true)
        let layout = try ZipTestSupport.layout(of: base)
        let record = try XCTUnwrap(layout.zip64EndRecordOffset), locator = try XCTUnwrap(layout.zip64LocatorOffset)
        let missing = KaitoError.malformed("ZIP64 end record was not found")
        let cases: [(name: String, offset: Int, value: UInt64, width: Int, error: KaitoError)] = [
            ("signature", record, 0, 4, missing),
            ("undersized", record + 4, 43, 8, missing),
            ("length", record + 4, 45, 8, missing),
            ("record disk", record + 16, 1, 4, .unsupportedMethod("spanned")),
            ("directory disk", record + 20, 1, 4, .unsupportedMethod("spanned")),
            ("entries on disk", record + 24, 1, 8, .unsupportedMethod("spanned")),
            ("directory size", record + 40, 1, 8, .malformed("ZIP central-directory entry count exceeds its data")),
            ("directory offset", record + 48, UInt64(record), 8,
             .malformed("ZIP64 central directory lies outside the file")),
            ("locator disk", locator + 4, 1, 4, .unsupportedMethod("spanned")),
            ("record offset", locator + 8, UInt64(record) + 1, 8, .malformed("unsigned integer subtraction underflow")),
            ("disk count", locator + 16, 2, 4, .unsupportedMethod("spanned")),
        ]
        for item in cases {
            var bytes = base
            for index in 0..<item.width { bytes[item.offset + index] = UInt8(truncatingIfNeeded: item.value >> UInt64(index * 8)) }
            XCTAssertThrowsError(try open(bytes), item.name) { XCTAssertEqual($0 as? KaitoError, item.error, item.name) }
        }
    }

    func testLocatorInsideTheTailIsNotReadAgain() throws {
        let entries = [HandZipEntry(name: "a.txt", uncompressedData: Data([1])), HandZipEntry(name: "b.txt")]
        let zip32 = try ZipTestSupport.makeArchive(entries: entries)
        let zip64 = try ZipTestSupport.makeArchive(entries: entries, forceZIP64End: true)
        for bytes in [zip32, zip64, try markerlessZIP64Archive(entries).bytes] {
            let end = UInt64(bytes.count - ZipEndRecords.endMinimumSize)
            let source = CallCountingByteSource(DataByteSource(bytes))
            XCTAssertEqual(try ZipReader(source: source, options: ReaderOptions()).entries.map(\.name), ["a.txt", "b.txt"])
            XCTAssertFalse(source.readRanges.contains(end - 20..<end), "\(source.readRanges)")
        }
    }

    func testLocatorIsFoundAcrossTheStartOfTheTailWindow() throws {
        let entries = [HandZipEntry(name: "a.txt", uncompressedData: Data([1])), HandZipEntry(name: "b.txt")]
        let (markerless, layout) = try markerlessZIP64Archive(entries)
        // 標準の窓の先頭から EOCD までの byte 数。20 未満なら locator の全体は窓に入らない。
        for distance in [0, 1, 19, 20, 21] {
            var bytes = markerless
            let comment = ZipEndRecords.maximumCommentSize - distance
            try ZipTestSupport.writeUInt16(UInt16(comment), to: &bytes, at: layout.endRecordOffset + 20)
            bytes.append(Data(repeating: 0x20, count: comment))
            let source = CallCountingByteSource(DataByteSource(bytes))
            XCTAssertEqual(try ZipReader(source: source, options: ReaderOptions()).entries.map(\.name), ["a.txt", "b.txt"],
                           "distance=\(distance)")
            // 窓に入らないときだけ locator を読む。読まずに済ませても広い探索が見つけるので、読取そのものを確かめる。
            let end = UInt64(layout.endRecordOffset)
            XCTAssertEqual(source.readRanges.contains(end - 20..<end), distance < 20, "distance=\(distance)")
        }
    }

    // MARK: - 補助

    /// ZIP64 の end record と locator を持つが、EOCD に番兵が無い書庫。
    private func markerlessZIP64Archive(_ entries: [HandZipEntry]) throws -> (bytes: Data, layout: ZipFixtureLayout) {
        var bytes = try ZipTestSupport.makeArchive(entries: entries, forceZIP64End: true)
        let layout = try ZipTestSupport.layout(of: bytes), end = layout.endRecordOffset
        try ZipTestSupport.writeUInt32(0, to: &bytes, at: end + 4)
        try ZipTestSupport.writeUInt16(UInt16(entries.count), to: &bytes, at: end + 8)
        try ZipTestSupport.writeUInt16(UInt16(entries.count), to: &bytes, at: end + 10)
        try ZipTestSupport.writeUInt32(UInt32(layout.centralDirectorySize), to: &bytes, at: end + 12)
        try ZipTestSupport.writeUInt32(UInt32(layout.centralDirectoryOffset), to: &bytes, at: end + 16)
        return (bytes, layout)
    }

    /// 中央 header に入れる一つの欠陥と、それだけを持つ書庫が投げる誤り。
    private struct Defect {
        let name: String
        let error: KaitoError
        var entry: (inout HandZipEntry) -> Void = { _ in }
        /// 中央 header の固定部を、その先頭の offset から書き換える。
        var patch: (inout Data, Int) throws -> Void = { _, _ in }
    }

    private static let recordLimit = 2

    /// 前段が見つける欠陥を、一つの entry の中で検査する順に並べたもの。
    private func prepassDefects() throws -> [Defect] {
        let fields = try tooManyFields()
        return [
            Defect(name: "signature", error: .malformed("invalid ZIP central-header signature"),
                   patch: { try ZipTestSupport.writeUInt32(0, to: &$0, at: $1) }),
            Defect(name: "empty name", error: .malformed("ZIP entry has an empty name"), entry: { $0.rawName = [] }),
            Defect(name: "overrun", error: .malformed("ZIP central variable fields overrun the directory"),
                   patch: { try ZipTestSupport.writeUInt16(.max, to: &$0, at: $1 + 32) }),
            Defect(name: "NUL in name", error: .malformed("ZIP entry name contains NUL"), entry: { $0.rawName = [0x61, 0] }),
            Defect(name: "record limit", error: .limitExceeded("ZIP extra-field record count"),
                   entry: { $0.centralExtra += fields }),
        ]
    }

    /// 本段だけが見つける欠陥を、一つの entry の中で検査する順に並べたもの。
    private func mainPassDefects() throws -> [Defect] {
        let fields = try tooManyFields()
        let shortZIP64 = try field(0x0001, [0, 0, 0, 0]), aes = try field(0x9901, [1, 0, 0x41, 0x45, 3, 0, 0])
        return [
            // UTF-8 と宣言した entry の extra は、前段では辿らない。
            Defect(name: "record limit with the UTF-8 flag", error: .limitExceeded("ZIP extra-field record count"),
                   entry: { $0.flags |= 0x0800; $0.centralExtra += fields }),
            Defect(name: "truncated ZIP64", error: .truncated,
                   entry: { $0.centralCompressedSize = .max; $0.centralExtra = shortZIP64 + $0.centralExtra }),
            Defect(name: "spanned", error: .unsupportedMethod("spanned"),
                   patch: { try ZipTestSupport.writeUInt16(1, to: &$0, at: $1 + 34) }),
            Defect(name: "overlap", error: .malformed("ZIP local header overlaps the central directory"),
                   entry: { $0.centralLocalHeaderOffset = 0x7FFF_FFFF }),
            Defect(name: "ambiguous AES", error: .malformed("ambiguous WinZip AES metadata"),
                   entry: { $0.centralExtra = aes + $0.centralExtra }),
            Defect(name: "strong encryption", error: .unsupportedMethod("strong ZIP encryption"), entry: { $0.flags |= 0x0040 }),
        ]
    }

    private func tooManyFields() throws -> Data {
        try (0...Self.recordLimit).reduce(into: Data()) { data, _ in data += try field(0x7875, [7]) }
    }

    private func field(_ identifier: UInt16, _ payload: [UInt8]) throws -> Data {
        try ZipTestSupport.extraField(identifier: identifier, payload: Data(payload))
    }

    private func assertFirstDefect(_ defects: [Defect?], _ expected: Defect, line: UInt = #line) throws {
        try assertFirstDefect(archive(defects.map { $0.map { [$0] } ?? [] }), expected,
                              defects.map { $0?.name ?? "none" }, line: line)
    }

    private func assertFirstDefect(combining defects: [Defect], _ expected: Defect, line: UInt = #line) throws {
        try assertFirstDefect(archive([defects]), expected, defects.map(\.name), line: line)
    }

    private func assertFirstDefect(_ bytes: Data, _ expected: Defect, _ names: [String], line: UInt) throws {
        XCTAssertThrowsError(try open(bytes, recordLimit: Self.recordLimit), "\(names)", line: line) {
            XCTAssertEqual($0 as? KaitoError, expected.error, "\(names)", line: line)
        }
    }

    /// entry ごとに欠陥を重ねた書庫。
    private func archive(_ defects: [[Defect]]) throws -> Data {
        var entries = defects.indices.map { HandZipEntry(name: "entry-\($0)", flags: 0) }
        for (index, defects) in defects.enumerated() { for defect in defects { defect.entry(&entries[index]) } }
        var bytes = try ZipTestSupport.makeArchive(entries: entries)
        var offset = Int(try ZipTestSupport.readUInt32(bytes, at: bytes.count - 6))
        for (entry, defects) in zip(entries, defects) {
            for defect in defects { try defect.patch(&bytes, offset) }
            offset += ZipRecordSize.centralHeader + entry.rawName.count + entry.centralExtra.count
        }
        return bytes
    }

    private func assertOpen(_ entries: [HandZipEntry], recordLimit: Int = 65_536, throws expected: KaitoError,
                            _ label: String, line: UInt = #line) {
        XCTAssertThrowsError(try open(entries, recordLimit: recordLimit), label, line: line) {
            XCTAssertEqual($0 as? KaitoError, expected, label, line: line)
        }
    }

    private func open(_ entries: [HandZipEntry], policy: EncodingPolicy = .automatic(),
                      recordLimit: Int = 65_536) throws -> ZipReader {
        try open(ZipTestSupport.makeArchive(entries: entries), policy: policy, recordLimit: recordLimit)
    }

    private func open(_ bytes: Data, policy: EncodingPolicy = .automatic(), recordLimit: Int = 65_536) throws -> ZipReader {
        try ZipReader(source: DataByteSource(bytes), options: ReaderOptions(
            encodingPolicy: policy, limits: ReadLimits(maxMetadataRecordCount: recordLimit)
        ))
    }
}
