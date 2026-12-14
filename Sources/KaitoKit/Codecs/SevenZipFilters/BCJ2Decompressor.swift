import Foundation

// 参照仕様: LZMA SDK の公開ドメイン BCJ2 format description。
// main stream の opcode と 3 本の side stream を逐次的に結合する。

/// A bounded streaming decoder for the four-input 7z BCJ2 filter.
///
/// Failures are not latched: after `read(into:)` throws, the state is
/// unspecified and the instance must be discarded.
final class BCJ2Decompressor: Decompressor {
    private static let outputChunkSize = 256 * 1_024
    private static let probabilityBits: UInt32 = 11
    private static let probabilityTotal: UInt32 = 1 << 11
    private static let probabilityMoveBits: UInt32 = 5
    private static let rangeTop: UInt32 = 1 << 24

    private let mainInput: FilterByteInput
    private let callInput: FilterByteInput
    private let jumpInput: FilterByteInput
    private let rangeInput: FilterByteInput
    private let expectedSize: UInt64
    private let startOffset: UInt32

    private var probabilities = [UInt16](repeating: 1 << 10, count: 258)
    private var range: UInt32 = UInt32.max
    private var code: UInt32 = 0
    private var rangeInitialized = false
    private var previousByte: UInt8 = 0
    private var deliveredSize: UInt64 = 0
    private var pending: UInt32 = 0
    private var pendingCount = 0
    private var completionVerified = false

    /// Creates a BCJ2 decoder over four independently bounded coder streams.
    init(
        main: any Decompressor,
        call: any Decompressor,
        jump: any Decompressor,
        range: any Decompressor,
        expectedSize: UInt64,
        startOffset: UInt64 = 0
    ) throws {
        guard startOffset <= UInt64(UInt32.max) else {
            throw KaitoError.malformed("BCJ2 start offset exceeds 32 bits")
        }
        self.mainInput = FilterByteInput(main, label: "main")
        self.callInput = FilterByteInput(call, label: "call")
        self.jumpInput = FilterByteInput(jump, label: "jump")
        self.rangeInput = FilterByteInput(range, label: "range")
        self.expectedSize = expectedSize
        self.startOffset = UInt32(startOffset)
    }

    var isFinished: Bool {
        deliveredSize == expectedSize && completionVerified
    }

    private func drainPending(into buffer: UnsafeMutableRawBufferPointer, capacity: Int, written: inout Int) {
        while pendingCount > 0, written < capacity {
            buffer[written] = UInt8(truncatingIfNeeded: pending)
            pending >>= 8
            pendingCount -= 1
            written += 1
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty else { return 0 }
        if deliveredSize == expectedSize {
            try verifyInputCompletion()
            return 0
        }

        if !rangeInitialized { try initializeRangeDecoder() }
        let remaining = try Checked.toInt(Checked.sub(expectedSize, deliveredSize))
        let capacity = min(buffer.count, Self.outputChunkSize, remaining)
        var written = 0
        drainPending(into: buffer, capacity: capacity, written: &written)
        var previous = previousByte
        while written < capacity {
            try mainInput.consume { bytes in
                var cursor = 0
                var scalarEnd = 0
                while cursor < bytes.count, written < capacity {
                    if cursor >= scalarEnd, previous != 0x0F, cursor <= bytes.count - 16, written <= capacity - 16 {
                        let group = bytes.loadUnaligned(fromByteOffset: cursor, as: SIMD16<UInt8>.self)
                        if ((group ^ 0xE8) & 0xFE).min() != 0, (group ^ 0x0F).min() != 0 {
                            buffer.storeBytes(of: group, toByteOffset: written, as: SIMD16<UInt8>.self)
                            previous = group[15]
                            written &+= 16
                            cursor &+= 16
                            continue
                        }
                        scalarEnd = cursor + 16
                    }
                    let byte = bytes[cursor]
                    buffer[written] = byte
                    cursor &+= 1
                    written &+= 1
                    let probability: Int
                    if byte == 0xE8 {
                        probability = 2 + Int(previous)
                    } else if byte == 0xE9 {
                        probability = 1
                    } else if previous == 0x0F, byte & 0xF0 == 0x80 {
                        probability = 0
                    } else {
                        previous = byte
                        continue
                    }
                    previous = byte
                    guard try decodeDecision(probability) else { continue }
                    guard remaining - written >= 4 else {
                        throw KaitoError.malformed("BCJ2 branch exceeds declared output size")
                    }
                    let absolute = try (byte == 0xE8 ? callInput : jumpInput).readUInt32BE()
                    let next = startOffset &+ UInt32(truncatingIfNeeded: deliveredSize) &+ UInt32(written) &+ 4
                    let relative = absolute &- next
                    previous = UInt8(truncatingIfNeeded: relative >> 24)
                    if capacity - written >= 4 {
                        buffer.storeBytes(of: relative.littleEndian, toByteOffset: written, as: UInt32.self)
                        written += 4
                    } else {
                        pending = relative
                        pendingCount = 4
                        drainPending(into: buffer, capacity: capacity, written: &written)
                    }
                }
                return cursor
            }
        }
        previousByte = previous
        deliveredSize += UInt64(written)
        if deliveredSize == expectedSize { try verifyInputCompletion() }
        return written
    }

    private func verifyInputCompletion() throws {
        guard !completionVerified else { return }
        guard pendingCount == 0 else {
            throw KaitoError.malformed("BCJ2 ended with buffered output")
        }
        if !rangeInitialized { try initializeRangeDecoder() }
        try mainInput.verifyFinished()
        try callInput.verifyFinished()
        try jumpInput.verifyFinished()
        try rangeInput.verifyFinished()
        completionVerified = true
    }

    private func initializeRangeDecoder() throws {
        let marker = try rangeInput.readByte()
        guard marker == 0 else {
            throw KaitoError.malformed("invalid BCJ2 range-coder marker")
        }
        var initialCode: UInt32 = 0
        for _ in 0..<4 {
            initialCode = (initialCode << 8) | UInt32(try rangeInput.readByte())
        }
        guard initialCode != UInt32.max else {
            throw KaitoError.malformed("invalid BCJ2 range-coder initialization")
        }
        code = initialCode
        range = UInt32.max
        rangeInitialized = true
    }

    // LZMA と同じ二値 range coder（LZMAHotRangeState）を一 bit ずつ throw 付きで回す。
    private func decodeDecision(_ probabilityIndex: Int) throws -> Bool {
        guard probabilities.indices.contains(probabilityIndex) else {
            throw KaitoError.malformed("BCJ2 probability index is out of range")
        }
        while range < Self.rangeTop {
            range <<= 8
            code = (code << 8) | UInt32(try rangeInput.readByte())
        }

        let probability = UInt32(probabilities[probabilityIndex])
        let bound = (range >> Self.probabilityBits) * probability
        if code < bound {
            range = bound
            let updated = probability
                + ((Self.probabilityTotal - probability) >> Self.probabilityMoveBits)
            probabilities[probabilityIndex] = UInt16(updated)
            return false
        }

        range &-= bound
        code &-= bound
        let updated = probability - (probability >> Self.probabilityMoveBits)
        probabilities[probabilityIndex] = UInt16(updated)
        return true
    }
}

// Decompressor の短い read を吸収し、range/side stream の読み越しをしない。
private final class FilterByteInput {
    private static let bufferSize = 64 * 1_024

    private let input: any Decompressor
    private let label: String
    private var buffer = [UInt8](repeating: 0, count: bufferSize)
    private var offset = 0
    private var count = 0

    init(_ input: any Decompressor, label: String) {
        self.input = input
        self.label = label
    }

    func consume(_ body: (UnsafeRawBufferPointer) throws -> Int) throws {
        try ensureAvailable()
        let consumed = try buffer.withUnsafeBytes { bytes in
            try body(UnsafeRawBufferPointer(rebasing: bytes[offset..<count]))
        }
        offset += consumed
    }

    private func ensureAvailable() throws {
        if offset == count {
            offset = 0
            count = try buffer.withUnsafeMutableBytes { storage in
                // buffer は固定長で、下位 decoder はこの領域内だけへ書き込む。
                try input.read(into: storage)
            }
            guard count > 0 else {
                throw KaitoError.malformed("BCJ2 \(label) stream is truncated")
            }
            guard count <= buffer.count else {
                throw KaitoError.malformed("BCJ2 input returned too many bytes")
            }
        }
    }

    func readByte() throws -> UInt8 {
        try ensureAvailable()
        let byte = buffer[offset]
        offset += 1
        return byte
    }

    func readUInt32BE() throws -> UInt32 {
        if count - offset >= 4 {
            let value = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
            offset += 4
            return UInt32(bigEndian: value)
        }
        var value: UInt32 = 0
        for _ in 0..<4 {
            value = (value << 8) | UInt32(try readByte())
        }
        return value
    }

    func verifyFinished() throws {
        guard offset == count else {
            throw KaitoError.malformed("BCJ2 \(label) stream has unused bytes")
        }
        if input.isFinished { return }
        var extra: UInt8 = 0
        let actual = try withUnsafeMutableBytes(of: &extra) { storage in
            try input.read(into: storage)
        }
        guard actual == 0, input.isFinished else {
            throw KaitoError.malformed("BCJ2 \(label) stream exceeds its declared size")
        }
    }
}
