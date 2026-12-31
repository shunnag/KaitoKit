import Foundation

/// byte 列と符号なし整数の 16 進表記。digest・`list --raw`・`sha` は entry ごとに数十 byte を表記するので、
/// byte ごとに `String(format:)` の書式を解析しない。
package enum HexEncoding {
    /// 小文字、1 byte 2 桁。`%02x` を連結した文字列と同じ。
    package static func lowercase(_ bytes: some ContiguousBytes) -> String {
        bytes.withUnsafeBytes { digits(of: $0, letterA: UInt8(ascii: "a")) }
    }

    /// 大文字、1 byte 2 桁。`%02X` を連結した文字列と同じ。
    package static func uppercase(_ bytes: some ContiguousBytes) -> String {
        bytes.withUnsafeBytes { digits(of: $0, letterA: UInt8(ascii: "A")) }
    }

    /// 小文字の整数。`%0Nx`（`prefixed` なら `0x%0Nx`）と同じで、`minimumWidth` は最小の桁数。超える値は切り詰めない。
    package static func lowercase<Value: FixedWidthInteger & UnsignedInteger>(
        _ value: Value, minimumWidth: Int, prefixed: Bool = false
    ) -> String {
        let significant = (Value.bitWidth - value.leadingZeroBitCount + 3) / 4
        let width = max(significant, minimumWidth, 1)
        let start = prefixed ? 2 : 0
        return String(unsafeUninitializedCapacity: start + width) { buffer in
            if prefixed {
                buffer[0] = UInt8(ascii: "0")
                buffer[1] = UInt8(ascii: "x")
            }
            var remaining = value
            for index in (start..<(start + width)).reversed() {
                buffer[index] = digit(UInt8(truncatingIfNeeded: remaining & 0x0F), letterA: UInt8(ascii: "a"))
                remaining >>= 4
            }
            return start + width
        }
    }

    private static func digits(of bytes: UnsafeRawBufferPointer, letterA: UInt8) -> String {
        String(unsafeUninitializedCapacity: bytes.count * 2) { buffer in
            var position = 0
            for byte in bytes {
                buffer[position] = digit(byte >> 4, letterA: letterA)
                buffer[position + 1] = digit(byte & 0x0F, letterA: letterA)
                position += 2
            }
            return position
        }
    }

    @inline(__always)
    private static func digit(_ nibble: UInt8, letterA: UInt8) -> UInt8 {
        nibble < 10 ? UInt8(ascii: "0") + nibble : letterA + (nibble - 10)
    }
}
