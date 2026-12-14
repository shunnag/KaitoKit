import Foundation

// 参照仕様: LZMA SDK の Methods.txt に記載された 7z Delta filter。

/// 7z の Delta filter を逐次的に逆変換する。
/// 失敗は latch しない。`read(into:)` が throw した後の状態は未規定なので、instance を破棄する。
final class DeltaFilterDecompressor: Decompressor {
    private static let chunkSize = 256 * 1_024

    private let input: any Decompressor
    private let distance: Int
    private let expectedSize: UInt64
    private var producedSize: UInt64 = 0
    private var history = [UInt8](repeating: 0, count: 256)
    private var historyPosition = 0
    private var completionVerified = false

    /// Creates a bounded Delta-filter decoder.
    init(
        input: any Decompressor,
        distance: Int,
        expectedSize: UInt64
    ) throws {
        guard (1...256).contains(distance) else {
            throw KaitoError.malformed("7z Delta distance must be in 1...256")
        }
        self.input = input
        self.distance = distance
        self.expectedSize = expectedSize
    }

    var isFinished: Bool {
        producedSize == expectedSize && completionVerified
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty else { return 0 }
        if producedSize == expectedSize {
            try verifyInputCompletion()
            return 0
        }

        let remaining = try Checked.sub(expectedSize, producedSize)
        let requested = try Checked.toInt(min(
            UInt64(buffer.count),
            UInt64(Self.chunkSize),
            remaining
        ))
        let bytes = UnsafeMutableRawBufferPointer(rebasing: buffer[..<requested])
        let count = try input.read(into: bytes)
        guard count > 0 else { throw KaitoError.truncated }
        guard count <= requested else {
            throw KaitoError.malformed("Delta input returned too many bytes")
        }

        let distance = self.distance
        var position = historyPosition
        history.withUnsafeMutableBytes { ring in
            for index in 0..<min(distance, count) {
                bytes[index] &+= ring[position]
                if count < distance { ring[position] = bytes[index] }
                position += 1
                if position == distance { position = 0 }
            }
            if count >= distance {
                var start = distance
                switch distance {
                case 1:
                    var sum = bytes[0]
                    for index in 1..<count {
                        sum &+= bytes[index]
                        bytes[index] = sum
                    }
                    start = count
                case 2: start = Self.addBlocks(SIMD2<UInt8>.self, bytes, count, distance)
                case 4: start = Self.addBlocks(SIMD4<UInt8>.self, bytes, count, distance)
                case 8: start = Self.addBlocks(SIMD8<UInt8>.self, bytes, count, distance)
                case 16...: start = Self.addBlocks(SIMD16<UInt8>.self, bytes, count, distance)
                default: break
                }
                for index in start..<count {
                    bytes[index] &+= bytes[index - distance]
                }
                ring.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[(count - distance)..<count]))
                position = 0
            }
        }
        historyPosition = position
        producedSize = try Checked.add(producedSize, UInt64(count))
        if producedSize == expectedSize {
            try verifyInputCompletion()
        }
        return count
    }

    private static func addBlocks<Vector: SIMD>(_ type: Vector.Type, _ bytes: UnsafeMutableRawBufferPointer,
                                                _ count: Int, _ distance: Int) -> Int where Vector.Scalar == UInt8 {
        let width = MemoryLayout<Vector>.size
        var index = distance
        var previous = bytes.loadUnaligned(as: Vector.self)
        while index <= count - width {
            if distance != width { previous = bytes.loadUnaligned(fromByteOffset: index - distance, as: Vector.self) }
            previous &+= bytes.loadUnaligned(fromByteOffset: index, as: Vector.self)
            bytes.storeBytes(of: previous, toByteOffset: index, as: Vector.self)
            index += width
        }
        return index
    }

    private func verifyInputCompletion() throws {
        guard !completionVerified else { return }
        if !input.isFinished {
            var extra: UInt8 = 0
            let count = try withUnsafeMutableBytes(of: &extra) { storage in
                try input.read(into: storage)
            }
            guard count == 0, input.isFinished else {
                throw KaitoError.malformed("Delta input exceeds its declared size")
            }
        }
        completionVerified = true
    }
}
