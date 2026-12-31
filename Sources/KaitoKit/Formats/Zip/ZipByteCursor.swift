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
        // 整数は buffer から直に読むので、範囲が配列に収まることをここで一度だけ確かめる。
        precondition(range.lowerBound >= 0 && range.upperBound <= bytes.count)
        self.bytes = bytes
        offset = range.lowerBound
        end = range.upperBound
    }

    var remaining: Int {
        end - offset
    }

    mutating func readUInt8() throws -> UInt8 {
        try readInteger()
    }

    mutating func readUInt16LE() throws -> UInt16 {
        try readInteger()
    }

    mutating func readUInt32LE() throws -> UInt32 {
        try readInteger()
    }

    mutating func readUInt64LE() throws -> UInt64 {
        try readInteger()
    }

    /// 残りの byte 数を一度だけ調べ、境界に揃っていない整数をまとめて読む。
    @inline(__always)
    private mutating func readInteger<Value: FixedWidthInteger & UnsignedInteger & BitwiseCopyable>() throws -> Value {
        let position = offset
        guard end - position >= MemoryLayout<Value>.size else { throw KaitoError.truncated }
        offset = position + MemoryLayout<Value>.size
        return bytes.withUnsafeBytes {
            Value(littleEndian: $0.loadUnaligned(fromByteOffset: position, as: Value.self))
        }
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
