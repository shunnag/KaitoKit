// 読込み済みの [UInt8] の一範囲を前へ進む little-endian cursor。範囲を超える読取は truncated を投げる。
// ZIP の固定 header・extra field・ZIP64 record の解析が使う。
struct ZipByteCursor {
    private let bytes: [UInt8]
    private let end: Int
    /// 次に読む位置。`bytes` の添字。
    private var offset: Int

    init(_ bytes: [UInt8]) {
        self.init(bytes, in: bytes.indices)
    }

    /// `bytes` のうち `range` だけを、写さずに読む。
    init(_ bytes: [UInt8], in range: Range<Int>) {
        self.bytes = bytes
        offset = range.lowerBound
        end = range.upperBound
    }

    var remaining: Int {
        end - offset
    }

    mutating func readUInt8() throws -> UInt8 {
        guard remaining >= 1 else { throw KaitoError.truncated }
        defer { offset += 1 }
        return bytes[offset]
    }

    mutating func readUInt16LE() throws -> UInt16 {
        let low = UInt16(try readUInt8())
        return low | UInt16(try readUInt8()) << 8
    }

    mutating func readUInt32LE() throws -> UInt32 {
        var result: UInt32 = 0
        for shift in stride(from: 0, to: 32, by: 8) {
            result |= UInt32(try readUInt8()) << shift
        }
        return result
    }

    mutating func readUInt64LE() throws -> UInt64 {
        var result: UInt64 = 0
        for shift in stride(from: 0, to: 64, by: 8) {
            result |= UInt64(try readUInt8()) << shift
        }
        return result
    }

    mutating func readBytes(_ count: Int) throws -> [UInt8] {
        Array(bytes[try readRange(count)])
    }

    mutating func skip(_ count: Int) throws {
        _ = try readRange(count)
    }

    /// `count` byte を写さずに進み、その範囲を元の配列の添字で返す。
    mutating func readRange(_ count: Int) throws -> Range<Int> {
        guard count >= 0, count <= remaining else { throw KaitoError.truncated }
        defer { offset += count }
        return offset..<(offset + count)
    }
}
