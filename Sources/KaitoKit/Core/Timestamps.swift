import Foundation

// 書庫形式が使う日時表現の算術だけを置く。0 や範囲外の値をどう扱うか（nil にする、
// 捨てる、error にする）は形式ごとに異なるので、呼出側がその方針を持つ。

/// Windows FILETIME: 1601-01-01 00:00:00 UTC からの 100 ns 単位。
/// ZIP の NTFS extra、7z、RAR5、LHA、WIM、CFB、StuffIt X が使う。
enum WindowsFileTime {
    static let ticksPerSecond = 10_000_000.0
    /// 1601-01-01 から 1970-01-01 までの秒数。
    static let epochOffsetSeconds = 11_644_473_600.0

    /// 1970 起点の秒。UInt64 の全域で有限値になる。
    static func secondsSince1970(ticks: UInt64) -> Double {
        Double(ticks) / ticksPerSecond - epochOffsetSeconds
    }

    static func date(ticks: UInt64) -> Date {
        Date(timeIntervalSince1970: secondsSince1970(ticks: ticks))
    }
}

/// classic Mac OS / HFS+ の日時: 1904-01-01 00:00:00 UTC からの秒。
enum MacEpoch {
    /// 1904-01-01 から 1970-01-01 までの秒数。
    static let epochOffsetSeconds = 2_082_844_800.0

    static func date(seconds: UInt64) -> Date {
        Date(timeIntervalSince1970: Double(seconds) - epochOffsetSeconds)
    }
}

/// 年月日と時分秒に分かれた UTC の日時（ISO 9660・UDF など）の算術。
enum UTCCivilTime {
    /// 日数の算術が `Calendar` の Gregorian 暦と一致する最初の年。1582 年は途中で Julian 暦から切り替わる。
    static let firstArithmeticYear = 1583

    /// 1970 起点の秒。年は `firstArithmeticYear` 以降を渡す。月が 1〜12 の外か、日がその月に無ければ nil。
    /// 時分秒の範囲は呼出側が検査する。
    static func secondsSince1970(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> Int? {
        guard (1...12).contains(month) else { return nil }
        let isLeap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let daysInMonth = switch month {
        case 2: isLeap ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
        guard (1...daysInMonth).contains(day) else { return nil }
        // 前年までの日数と月初までの日数を足し、0001-01-01 から 1970-01-01 までの 719162 日を引く。
        let previousYear = year - 1
        let monthStarts = [0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334]
        let days = previousYear * 365 + previousYear / 4 - previousYear / 100 + previousYear / 400
            + monthStarts[month - 1] + (isLeap && month > 2 ? 1 : 0) + day - 1 - 719_162
        return days * 86_400 + hour * 3_600 + minute * 60 + second
    }

    /// `firstArithmeticYear` より前の年も受け付ける。その月に無い日は、翌月へ繰り越さずに nil を返す。
    static func date(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> Date? {
        if year >= firstArithmeticYear {
            return secondsSince1970(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
                .map { Date(timeIntervalSince1970: TimeInterval($0)) }
        }
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let date = calendar.date(from: components), calendar.component(.day, from: date) == day else { return nil }
        return date
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()
}

/// MS-DOS の日時 field の bit 配置。date は year(7) month(4) day(5)、time は hour(5) minute(6) second/2(5)。
/// 月日の範囲や 0 の扱いは呼出側が検査する（`DOSTimestampDecoder`、`LenientDOSTimestampDecoder`、LHA）。
struct DOSDateTime {
    /// 1980 起点の値に 1980 を足した西暦。
    let year: Int
    let month: Int
    let day: Int
    let hour: Int
    let minute: Int
    /// 2 秒単位の値を秒に戻したもの。
    let second: Int

    init(date: UInt16, time: UInt16) {
        day = Int(date & 0x001F)
        month = Int((date >> 5) & 0x000F)
        year = Int((date >> 9) & 0x007F) + 1980
        second = Int(time & 0x001F) * 2
        minute = Int((time >> 5) & 0x003F)
        hour = Int((time >> 11) & 0x001F)
    }

    /// 上位 word が date、下位 word が time の packed 表現（LHA・ARJ・RAR4）。
    init(packed: UInt32) {
        self.init(date: UInt16(truncatingIfNeeded: packed >> 16), time: UInt16(truncatingIfNeeded: packed))
    }
}
