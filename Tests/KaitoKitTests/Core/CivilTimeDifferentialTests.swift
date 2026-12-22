import Foundation
@testable import KaitoKit
import XCTest

/// ISO 9660・UDF・ARJ・RAR 1.3 の日時を、呼び出しごとに Calendar を作っていた元の算法と比べる。
final class CivilTimeDifferentialTests: XCTestCase {
    // MARK: - UTCCivilTime

    func testEveryDayFrom1583MatchesTheCalendar() {
        for year in UTCCivilTime.firstArithmeticYear...9_999 {
            for month in 1...12 {
                for day in 1...31 {
                    guard isSameCivilDate(year, month, day) else { return }
                }
                guard UTCCivilTime.date(year: year, month: month, day: 0, hour: 0, minute: 0, second: 0) == nil,
                      UTCCivilTime.date(year: year, month: month, day: 32, hour: 0, minute: 0, second: 0) == nil
                else { return XCTFail("\(year)-\(month)") }
            }
            guard UTCCivilTime.date(year: year, month: 0, day: 1, hour: 0, minute: 0, second: 0) == nil,
                  UTCCivilTime.date(year: year, month: 13, day: 1, hour: 0, minute: 0, second: 0) == nil
            else { return XCTFail("\(year)") }
        }
    }

    func testYearsBeforeTheArithmeticRangeUseTheCalendar() {
        for year in 1...1_600 {
            for (month, day) in Self.monthEdges {
                guard isSameCivilDate(year, month, day) else { return }
            }
        }
        // 切替えの年は、欠けた 10 日を含む全日を比べる。
        for month in 1...12 {
            for day in 1...31 {
                guard isSameCivilDate(1_582, month, day) else { return }
            }
        }
    }

    func testEverySecondOfADayMatchesTheCalendar() {
        for second in 0..<86_400 {
            guard isSameCivilDate(2_024, 2, 29, second / 3_600, second / 60 % 60, second % 60) else { return }
        }
        XCTAssertEqual(UTCCivilTime.secondsSince1970(year: 1970, month: 1, day: 1, hour: 0, minute: 0, second: 0), 0)
        XCTAssertEqual(UTCCivilTime.secondsSince1970(year: 1583, month: 1, day: 1, hour: 0, minute: 0, second: 0), -12_212_553_600)
        XCTAssertEqual(UTCCivilTime.secondsSince1970(year: 9999, month: 12, day: 31, hour: 23, minute: 59, second: 59), 253_402_300_799)
        XCTAssertNil(UTCCivilTime.secondsSince1970(year: 2100, month: 2, day: 29, hour: 0, minute: 0, second: 0))
    }

    // MARK: - ISO 9660

    func testISOShortDatesMatchTheCalendar() {
        // 7 byte 形式。年は 1900 起点の 1 byte なので全域、月日は範囲外の値も調べる。
        for year in UInt8.min...UInt8.max {
            for month in UInt8(0)...13 {
                for day in UInt8(0)...32 {
                    guard isSameISODate([year, month, day, 12, 34, 56, 36], long: false) else { return }
                }
            }
        }
        for hour in UInt8(0)...24 {
            for minute in UInt8(0)...60 {
                for second in UInt8(0)...61 {
                    guard isSameISODate([124, 2, 29, hour, minute, second, 0], long: false) else { return }
                }
            }
        }
        // 15 分単位の時差は -48...52 だけを受け付ける。年と世紀の境をまたぐ日も含める。
        for zone in UInt8.min...UInt8.max {
            for date: [UInt8] in [[70, 1, 1, 0, 0, 0], [99, 12, 31, 23, 59, 59], [100, 2, 29, 0, 0, 0], [0, 1, 1, 0, 0, 0]] {
                guard isSameISODate(date + [zone], long: false) else { return }
            }
        }
        XCTAssertNil(ISOBytes.date([124, 1, 1, 0, 0, 0]))
        XCTAssertEqual(ISOBytes.date([70, 1, 1, 0, 0, 0, 0]), Date(timeIntervalSince1970: 0))
        XCTAssertEqual(ISOBytes.date([70, 1, 1, 9, 0, 0, 36]), Date(timeIntervalSince1970: 0))
    }

    func testISOLongDatesMatchTheCalendar() {
        for year in 0...9_999 {
            for (month, day) in Self.monthEdges {
                guard isSameISODate(Self.isoLong(year, month, day), long: true) else { return }
            }
        }
        for year in Self.sampledYears where year >= 0 && year <= 9_999 {
            for month in 0...13 {
                for day in 0...32 {
                    guard isSameISODate(Self.isoLong(year, month, day), long: true) else { return }
                }
            }
        }
        for zone in UInt8.min...UInt8.max {
            for hundredths in 0...99 {
                guard isSameISODate(Self.isoLong(2026, 9, 9, 1, 2, 3, hundredths, zone: zone), long: true),
                      isSameISODate(Self.isoLong(1582, 10, 15, 0, 0, 0, hundredths, zone: zone), long: true) else { return }
            }
        }
        XCTAssertNil(ISOBytes.date(Array("2026090901020x00".utf8) + [0], long: true))
        XCTAssertNil(ISOBytes.date(Array("2026090901020300".utf8), long: true))
    }

    // MARK: - UDF

    func testUDFTimestampsMatchTheCalendar() {
        for year in 1...9_999 {
            for (month, day) in Self.monthEdges {
                guard isSameUDFTimestamp(Self.udf(year: year, month: month, day: day)) else { return }
            }
        }
        for year in Self.sampledYears {
            for month in 0...13 {
                for day in 0...32 {
                    guard isSameUDFTimestamp(Self.udf(year: year, month: month, day: day)) else { return }
                }
            }
        }
        // type と 12 bit の分単位 offset の全域。
        for typeAndZone in UInt16.min...UInt16.max {
            guard isSameUDFTimestamp(Self.udf(typeAndZone: typeAndZone, year: 2024, month: 2, day: 29)) else { return }
        }
        for hour in 0...24 {
            for minute in 0...60 {
                for second in 0...61 {
                    guard isSameUDFTimestamp(Self.udf(year: 1999, month: 12, day: 31, hour: hour, minute: minute, second: second))
                    else { return }
                }
            }
        }
        for second in 0...61 {
            for centiseconds in 0...100 {
                guard isSameUDFTimestamp(Self.udf(year: 1583, month: 1, day: 1, second: second, centiseconds: centiseconds)),
                      isSameUDFTimestamp(Self.udf(year: 1582, month: 12, day: 31, second: second, centiseconds: centiseconds))
                else { return }
            }
        }
        // 秒 60 は 59 に読み替える。
        XCTAssertEqual(UDFBytes.timestamp(Self.udf(typeAndZone: 0x1000, year: 1970, month: 1, day: 1, hour: 0, minute: 0, second: 60,
                                                        centiseconds: 0), 0),
                       Date(timeIntervalSince1970: 59))
    }

    // MARK: - ARJ と RAR 1.3

    func testLenientDOSDatesMatchThePerCallCalendar() throws {
        for identifier in ["America/New_York", "Asia/Tokyo"] {
            let zone = try XCTUnwrap(TimeZone(identifier: identifier))
            let decoder = LenientDOSTimestampDecoder(timeZone: zone)
            // 全 128 年 × 16 月 × 32 日。2 月 30 日などは翌月へ繰り越し、範囲外の field は nil。
            for date in UInt32.min...UInt32(UInt16.max) {
                for time in Self.dosTimes {
                    guard isSameDOSDate(date << 16 | time, decoder, zone) else { return }
                }
            }
            // 夏時間の切替え日は全時刻を調べる。
            for date: UInt32 in [44 << 9 | 3 << 5 | 10, 44 << 9 | 11 << 5 | 3] {
                for time in UInt32.min...UInt32(UInt16.max) {
                    guard isSameDOSDate(date << 16 | time, decoder, zone) else { return }
                }
            }
        }
        // 2024-02-30 は 2024-03-01 になる。
        let utc = LenientDOSTimestampDecoder(timeZone: try XCTUnwrap(TimeZone(identifier: "UTC")))
        XCTAssertEqual(utc.modificationDate(packed: (44 << 9 | 2 << 5 | 30) << 16), Date(timeIntervalSince1970: 1_709_251_200))
        XCTAssertNil(utc.modificationDate(packed: 0))
    }

    func testRAR13EntryDatesMatchThePerCallCalendar() throws {
        let original = try TestFixtures.base64("rar13/normal.rar")
        // RAR 1.3 の file header は検査値を持たない。先頭 entry の日時 field（header の 12 byte 目）だけを替える。
        let field = Int(original[4]) | Int(original[5]) << 8
        for packed in Self.dosSamples {
            var data = original
            withUnsafeBytes(of: packed.littleEndian) { data.replaceSubrange((field + 12)..<(field + 16), with: $0) }
            let entry = try XCTUnwrap(ArchiveReader.open(data: data).entries.first)
            XCTAssertEqual(entry.modificationDate, legacyDOSDate(packed, timeZone: .current), String(packed, radix: 16))
        }
    }

    func testARJEntryDatesMatchThePerCallCalendar() throws {
        let original = try ZipTestSupport.checkedInFixture("arj/basic.arj")
        let name = try XCTUnwrap(original.range(of: Data("README.TXT\0".utf8)))
        let basic = name.lowerBound - 30
        let size = Int(original[basic - 2]) | Int(original[basic - 1]) << 8
        for packed in Self.dosSamples {
            var data = original
            withUnsafeBytes(of: packed.littleEndian) { data.replaceSubrange((basic + 8)..<(basic + 12), with: $0) }
            let checksum = CRC32.checksum(data.subdata(in: basic..<(basic + size)))
            withUnsafeBytes(of: checksum.littleEndian) { data.replaceSubrange((basic + size)..<(basic + size + 4), with: $0) }
            let entry = try XCTUnwrap(ArchiveReader.open(data: data).entries.first { $0.name == "README.TXT" })
            XCTAssertEqual(entry.modificationDate, legacyDOSDate(packed, timeZone: .current), String(packed, radix: 16))
        }
    }

    // MARK: - 標本

    /// Julian 暦との切替え、世紀の閏年、形式ごとの年の両端。
    private static let sampledYears = [
        -1, 0, 1, 4, 100, 1000, 1500, 1581, 1582, 1583, 1584, 1600, 1700, 1800, 1899, 1900, 1904, 1969, 1970, 1972,
        1999, 2000, 2001, 2004, 2024, 2025, 2026, 2038, 2100, 2107, 2155, 2400, 4000, 9996, 9999, 10_000,
    ]

    private static let monthEdges = [(1, 1), (1, 31), (2, 28), (2, 29), (2, 30), (3, 1), (4, 30), (4, 31), (10, 4), (10, 5),
                                     (10, 14), (10, 15), (12, 31)]

    /// 時刻 field の代表: 0、2 秒、02:30（欠落・重複する時刻）、12:34:56、23:59:58、範囲外の時・分・秒。
    private static let dosTimes: [UInt32] = [
        0, 1, 2 << 11 | 30 << 5, 12 << 11 | 34 << 5 | 28, 23 << 11 | 59 << 5 | 29, 24 << 11, 60 << 5, 30, 0xFFFF,
    ]

    /// 書庫ごと開く標本。0、日か月の 0、2 月 30・31 日、4 月 31 日、閏日、範囲外の field を含む。
    private static let dosSamples: [UInt32] = {
        func date(_ year: UInt32, _ month: UInt32, _ day: UInt32) -> UInt32 { (year - 1980) << 9 | month << 5 | day }
        let dates = [0, date(1980, 0, 1), date(1980, 1, 0), date(1980, 1, 1), date(2001, 9, 18), date(2023, 2, 29),
                     date(2024, 2, 29), date(2024, 2, 30), date(2024, 2, 31), date(2025, 4, 31), date(2025, 13, 1),
                     date(2107, 12, 31), 0xFFFF]
        return dates.flatMap { date in dosTimes.map { date << 16 | $0 } }
    }()

    private static func isoLong(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 23, _ minute: Int = 59, _ second: Int = 58,
                                _ hundredths: Int = 7, zone: UInt8 = 0xFC) -> [UInt8] {
        func digits(_ value: Int, _ count: Int) -> [UInt8] {
            var value = value
            var result = [UInt8](repeating: 48, count: count)
            for index in result.indices.reversed() {
                result[index] = UInt8(48 + value % 10)
                value /= 10
            }
            return result
        }
        return digits(year, 4) + digits(month, 2) + digits(day, 2) + digits(hour, 2) + digits(minute, 2) + digits(second, 2)
            + digits(hundredths, 2) + [zone]
    }

    private static func udf(typeAndZone: UInt16 = 0x121C, year: Int, month: Int, day: Int, hour: Int = 12, minute: Int = 34,
                            second: Int = 56, centiseconds: Int = 78) -> [UInt8] {
        let year = UInt16(bitPattern: Int16(year))
        return [UInt8(truncatingIfNeeded: typeAndZone), UInt8(typeAndZone >> 8), UInt8(truncatingIfNeeded: year), UInt8(year >> 8),
                UInt8(month), UInt8(day), UInt8(hour), UInt8(minute), UInt8(second), UInt8(centiseconds), 0, 0]
    }

    // MARK: - 比較

    // 反復が多いので、XCTest の assertion は違いを見つけたときだけ呼ぶ。

    private func isSameCivilDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 23, _ minute: Int = 59,
                                 _ second: Int = 58) -> Bool {
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        var expected = Self.utc.date(from: components)
        if let date = expected, Self.utc.component(.day, from: date) != day { expected = nil }
        let actual = UTCCivilTime.date(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard actual != expected else { return true }
        XCTFail("\(components): \(Self.text(actual)) != \(Self.text(expected))")
        return false
    }

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    private func isSameISODate(_ bytes: [UInt8], long: Bool) -> Bool {
        let actual = ISOBytes.date(bytes, long: long), expected = legacyISODate(bytes, long: long)
        guard actual != expected else { return true }
        XCTFail("ISO \(bytes): \(Self.text(actual)) != \(Self.text(expected))")
        return false
    }

    private func isSameUDFTimestamp(_ bytes: [UInt8]) -> Bool {
        let actual = UDFBytes.timestamp(bytes, 0), expected = legacyUDFTimestamp(bytes, 0)
        guard actual != expected else { return true }
        XCTFail("UDF \(bytes): \(Self.text(actual)) != \(Self.text(expected))")
        return false
    }

    private func isSameDOSDate(_ packed: UInt32, _ decoder: LenientDOSTimestampDecoder, _ zone: TimeZone) -> Bool {
        let actual = decoder.modificationDate(packed: packed), expected = legacyDOSDate(packed, timeZone: zone)
        guard actual != expected else { return true }
        XCTFail("DOS \(zone.identifier) \(String(packed, radix: 16)): \(Self.text(actual)) != \(Self.text(expected))")
        return false
    }

    private static func text(_ date: Date?) -> String {
        date.map { "\($0.timeIntervalSince1970)" } ?? "nil"
    }

    // MARK: - 変更前の算法

    private func legacyISODate(_ b: [UInt8], long: Bool) -> Date? {
        guard b.count >= (long ? 17 : 7) else { return nil }
        let fields: [Int]
        var fraction = 0.0
        if long {
            guard b.prefix(16).allSatisfy({ (48...57).contains($0) }) else { return nil }
            func digits(_ o: Int, _ n: Int) -> Int {
                b[o..<o+n].reduce(0) { $0 * 10 + Int($1 - 48) }
            }
            fields = [digits(0, 4), digits(4, 2), digits(6, 2), digits(8, 2), digits(10, 2), digits(12, 2)]
            fraction = Double(digits(14, 2)) / 100
        } else {
            fields = [1900 + Int(b[0])] + b[1..<6].map(Int.init)
        }
        let zone = Int(Int8(bitPattern: b[long ? 16 : 6]))
        guard fields[0] > 0, (1...12).contains(fields[1]), (1...31).contains(fields[2]),
              (0...23).contains(fields[3]), (0...59).contains(fields[4]),
              (0...59).contains(fields[5]), (-48...52).contains(zone) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(year: fields[0], month: fields[1], day: fields[2],
                                        hour: fields[3], minute: fields[4], second: fields[5])
        guard let date = calendar.date(from: components),
              calendar.component(.day, from: date) == fields[2] else { return nil }
        return date.addingTimeInterval(fraction - Double(zone * 900))
    }

    private func legacyUDFTimestamp(_ b: [UInt8], _ o: Int) -> Date? {
        let typeAndZone = UDFBytes.u16(b, o)
        let type = typeAndZone >> 12
        guard type <= 2 else { return nil }
        var zone = Int(typeAndZone & 0x0FFF)
        if zone >= 0x800 { zone -= 0x1000 }
        if type == 0 || zone == -2047 || !(-1440...1440).contains(zone) { zone = 0 }
        let year = Int(Int16(bitPattern: UDFBytes.u16(b, o + 2)))
        let month = Int(b[o + 4]), day = Int(b[o + 5])
        let hour = Int(b[o + 6]), minute = Int(b[o + 7]), second = Int(b[o + 8])
        let centiseconds = Int(b[o + 9])
        if year == 0, month == 0, day == 0 { return nil }
        guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second),
              centiseconds <= 99 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: min(second, 59))
        guard let date = calendar.date(from: components), calendar.component(.day, from: date) == day else { return nil }
        return date.addingTimeInterval(Double(centiseconds) / 100 - Double(zone * 60))
    }

    /// 変更前の ARJReader.dosDate。timezone だけを引数にした。
    private func legacyDOSDate(_ packed: UInt32, timeZone: TimeZone) -> Date? {
        guard packed != 0 else { return nil }
        let day = Int(packed >> 16 & 0x1F), month = Int(packed >> 21 & 0x0F), year = Int(packed >> 25 & 0x7F) + 1980
        let second = Int(packed & 0x1F) * 2, minute = Int(packed >> 5 & 0x3F), hour = Int(packed >> 11 & 0x1F)
        guard (1...31).contains(day), (1...12).contains(month), second <= 59, minute <= 59, hour <= 23 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))
    }
}
