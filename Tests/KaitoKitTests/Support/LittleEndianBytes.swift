import Foundation

extension FixedWidthInteger {
    /// little endian の `bitWidth / 8` バイト。
    var littleEndianBytes: [UInt8] {
        stride(from: 0, to: Self.bitWidth, by: 8).map { UInt8(truncatingIfNeeded: self >> $0) }
    }
}

extension Data {
    /// `value` を little endian の `T.bitWidth / 8` バイトとして末尾に足す。
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        for shift in stride(from: 0, to: T.bitWidth, by: 8) {
            append(UInt8(truncatingIfNeeded: value >> shift))
        }
    }
}

extension Array where Element == UInt8 {
    /// `value` を little endian の `T.bitWidth / 8` バイトとして末尾に足す。
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        for shift in stride(from: 0, to: T.bitWidth, by: 8) {
            append(UInt8(truncatingIfNeeded: value >> shift))
        }
    }
}

/// `offset` は先頭からの距離ではなく添字そのもの（slice では `startIndex` から始まる）。範囲の外は trap する。
extension RandomAccessCollection where Element == UInt8, Index == Int {
    /// `offset` からの `T.bitWidth / 8` バイトを little endian として読む。
    func littleEndian<T: FixedWidthInteger>(at offset: Int, as type: T.Type = T.self) -> T {
        (0..<T.bitWidth / 8).reduce(0) { $0 | T(truncatingIfNeeded: self[offset + $1]) << ($1 * 8) }
    }
}

extension MutableCollection where Element == UInt8, Index == Int {
    /// `offset` からの `T.bitWidth / 8` バイトを `value` の little endian で上書きする。
    mutating func putLittleEndian<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        for index in 0..<T.bitWidth / 8 { self[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8)) }
    }
}
