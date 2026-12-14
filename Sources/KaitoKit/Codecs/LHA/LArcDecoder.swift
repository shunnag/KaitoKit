import Darwin
import Foundation

// Provenance:
// - Haruhiko Okumura, "Data Compression Algorithms of LARC and LHarc":
//   https://gamedev.net/tutorials/programming/general-and-gameplay-programming/data-compression-algorithms-of-larc-and-lharc-r295
// - LHa for UNIX header.doc (method/window descriptions):
//   https://github.com/jca02266/lha/blob/master/header.doc.md
// - Lhasa's user documentation and public raw-decoder API documentation:
//   https://github.com/fragglet/lhasa/blob/master/doc/lha.1
//   https://fragglet.github.io/lhasa/
// - Search results auto-displayed short LHa `larc.c` / `delharc` snippets; the
//   token and initial-window semantics were consulted, without opening a file
//   or copying code, then independently confirmed with raw liblhasa vectors.
// The installed `lha`/liblhasa executable was used only as a black-box oracle.
// No Lhasa implementation source, XADMaster, or The Unarchiver was consulted.

/// Decoder for the two LArc LZSS methods carried by LHA archives.
///
/// `-lzs-` is an MSB-first stream of a one-bit kind, followed by either an
/// eight-bit literal or an eleven-bit absolute ring position and four-bit
/// length. `-lz5-` groups eight kinds in an LSB-first flag byte and stores a
/// match as a little-endian twelve-bit position plus a four-bit length.
final class LArcDecoder: Decompressor {
    private enum Method {
        case lzs
        case lz5

        init(identifier: String) throws {
            switch identifier {
            case "-lzs-": self = Method.lzs
            case "-lz5-": self = Method.lz5
            default: throw KaitoError.unsupportedMethod(identifier)
            }
        }
    }

    private let method: Method
    private let input: LHAPackedInputStorage
    private let expectedSize: UInt64
    private let window: UnsafeMutablePointer<UInt8>
    private let windowSize: Int
    private let windowMask: Int

    private var bits: LHAStaticBitCursor
    private var inputOffset = 0
    private var flagByte: UInt8 = 0
    private var flagBitsRemaining = 0
    private var windowPosition: Int
    private var produced: UInt64 = 0
    private var pendingDistance = 0
    private var pendingLength = 0
    private var finished: Bool

    /// Creates a decoder over one exactly bounded LArc member payload.
    init(
        source: any ByteSource,
        offset: UInt64,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        method identifier: String,
        limits: ReadLimits
    ) throws {
        let method = try Method(identifier: identifier)
        try Checked.size(compressedSize, limit: limits.maxEntrySize)
        try Checked.size(uncompressedSize, limit: limits.maxEntrySize)
        let end = try Checked.add(offset, compressedSize)
        guard end <= source.length else {
            throw KaitoError.truncated
        }
        let windowSize = method == Method.lzs ? 2_048 : 4_096
        try Checked.size(UInt64(windowSize), limit: limits.maxDictionarySize)

        let inputCount = try Checked.toInt(compressedSize)
        guard inputCount <= Int.max / 8 else {
            throw KaitoError.limitExceeded("LArc compressed input size")
        }
        let input = try LHAPackedInputStorage(
            source: source,
            offset: offset,
            count: inputCount,
            sentinelCount: 8
        )
        guard let allocation = malloc(windowSize) else {
            throw KaitoError.limitExceeded("unable to allocate LArc dictionary")
        }
        let window = allocation.bindMemory(to: UInt8.self, capacity: windowSize)
        window.initialize(repeating: 0, count: windowSize)

        if method == Method.lzs {
            // LArc's original 2 KiB ring begins at N - F and is seeded with
            // spaces. Absolute positions in match tokens address this ring.
            window.update(repeating: 0x20, count: windowSize)
            self.windowPosition = windowSize - 17
        } else {
            seedLArcLZ5Window(window)
            self.windowPosition = 0
        }

        self.method = method
        self.input = input
        self.expectedSize = uncompressedSize
        self.window = window
        self.windowSize = windowSize
        self.windowMask = windowSize - 1
        self.bits = LHAStaticBitCursor(
            bytes: UnsafePointer(input.bytes),
            physicalByteCount: input.physicalCount,
            logicalBitCount: input.logicalCount * 8
        )
        self.finished = uncompressedSize == 0
    }

    deinit {
        window.deinitialize(count: windowSize)
        free(UnsafeMutableRawPointer(window))
    }

    var isFinished: Bool { finished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !finished else { return 0 }
        guard let output = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            throw KaitoError.malformed("LArc output buffer has no storage")
        }

        let remainingOutput = try Checked.sub(expectedSize, produced)
        let outputLimit = try Checked.toInt(min(UInt64(buffer.count), remainingOutput))
        var outputPosition = 0

        var localBits = bits
        var offset = inputOffset
        var flags = flagByte
        var flagCount = flagBitsRemaining
        var distance = pendingDistance
        var remaining = pendingLength
        let bytes = input.bytes
        let byteCount = input.logicalCount
        let start = windowPosition
        defer {
            bits = localBits
            inputOffset = offset
            flagByte = flags
            flagBitsRemaining = flagCount
            pendingDistance = distance
            pendingLength = remaining
            produced += UInt64(outputPosition)
            if !finished, outputPosition > 0 {
                appendLZHistory(
                    window: window, windowMask: windowMask, windowPosition: &windowPosition,
                    output: output, count: outputPosition
                )
            }
        }

        while outputPosition < outputLimit {
            if remaining > 0 {
                let count = min(remaining, outputLimit - outputPosition)
                if distance == 1, outputPosition > 0, outputLimit - outputPosition >= 18 {
                    let byte = output[outputPosition - 1]
                    let destination = UnsafeMutableRawPointer(output.advanced(by: outputPosition))
                    destination.storeBytes(of: SIMD16<UInt8>(repeating: byte), as: SIMD16<UInt8>.self)
                    destination.storeBytes(of: UInt16(byte) * 0x101, toByteOffset: 16, as: UInt16.self)
                } else if distance >= 18, outputPosition >= distance, outputLimit - outputPosition >= 18 {
                    let source = UnsafeRawPointer(output.advanced(by: outputPosition - distance))
                    let destination = UnsafeMutableRawPointer(output.advanced(by: outputPosition))
                    destination.storeBytes(of: source.loadUnaligned(as: SIMD16<UInt8>.self), as: SIMD16<UInt8>.self)
                    destination.storeBytes(
                        of: source.loadUnaligned(fromByteOffset: 16, as: UInt16.self),
                        toByteOffset: 16, as: UInt16.self
                    )
                } else {
                    copyLZMatch(
                        window: window, windowMask: windowMask, windowPosition: start,
                        distance: distance, output: output, outputPosition: outputPosition, count: count
                    )
                }
                outputPosition += count
                remaining -= count
                continue
            }

            let position: Int
            let length: Int
            switch method {
            case .lzs:
                let word = localBits.peek(27)
                let literalFlags: UInt32 = (1 << 26) | (1 << 17) | (1 << 8)
                if word & literalFlags == literalFlags, outputLimit - outputPosition >= 3 {
                    localBits.consumePeeked(27)
                    guard !localBits.overrun else { throw KaitoError.truncated }
                    output[outputPosition] = UInt8(truncatingIfNeeded: word >> 18)
                    output[outputPosition + 1] = UInt8(truncatingIfNeeded: word >> 9)
                    output[outputPosition + 2] = UInt8(truncatingIfNeeded: word)
                    outputPosition += 3
                    continue
                }
                let value = word >> 11
                let literal = value & 0x8000 != 0
                localBits.consumePeeked(literal ? 9 : 16)
                guard !localBits.overrun else { throw KaitoError.truncated }
                if literal {
                    output[outputPosition] = UInt8(truncatingIfNeeded: value >> 7)
                    outputPosition += 1
                    continue
                }
                position = Int(value >> 4)
                length = Int(value & 15) + 2
            case .lz5:
                if flagCount == 0 {
                    guard offset < byteCount else { throw KaitoError.truncated }
                    flags = bytes[offset]
                    offset += 1
                    if flags == 0xFF, byteCount - offset >= 8, outputLimit - outputPosition >= 8 {
                        output.advanced(by: outputPosition).update(from: bytes.advanced(by: offset), count: 8)
                        outputPosition += 8
                        offset += 8
                        continue
                    }
                    flagCount = 8
                }
                let literal = flags & 1 != 0
                flags >>= 1
                flagCount -= 1
                guard offset < byteCount else { throw KaitoError.truncated }
                let low = bytes[offset]
                offset += 1
                if literal {
                    output[outputPosition] = low
                    outputPosition += 1
                    continue
                }
                guard offset < byteCount else { throw KaitoError.truncated }
                let high = Int(bytes[offset])
                offset += 1
                position = ((Int(low) | ((high & 0xF0) << 4)) + 18) & windowMask
                length = (high & 15) + 3
            }

            guard UInt64(length) <= remainingOutput - UInt64(outputPosition) else {
                throw KaitoError.malformed("LArc match exceeds the declared output size")
            }
            let backward = (start &+ outputPosition &- position) & windowMask
            distance = backward == 0 ? windowSize : backward
            remaining = length
        }

        finished = UInt64(outputPosition) == remainingOutput
        return outputPosition
    }
}
