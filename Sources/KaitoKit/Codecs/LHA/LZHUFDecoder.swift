import Darwin
import Foundation

// Provenance:
// - Haruhiko Okumura, "Data Compression Algorithms of LARC and LHarc":
//   https://gamedev.net/tutorials/programming/general-and-gameplay-programming/data-compression-algorithms-of-larc-and-lharc-r295
// - LHa for UNIX header.doc (the -lh1- method parameters):
//   https://github.com/jca02266/lha/blob/master/header.doc.md
// - LZHUF format notes (adaptive literal/length alphabet and position coding):
//   https://ciderpress2.com/formatdoc/LZHuf-notes.html
// - A search UI auto-displayed a short Debian `lzhuf.c` snippet containing the
//   exact 64-symbol position prefix-length distribution. No file was opened or
//   code copied; raw liblhasa black-box vectors independently confirmed it.
// - Lhasa's method documentation and public raw-decoder API documentation:
//   https://github.com/fragglet/lhasa/blob/master/doc/lha.1
//   https://fragglet.github.io/lhasa/
// The installed `lha`/liblhasa executable was used only as a black-box oracle.
// No Lhasa implementation source, XADMaster, or The Unarchiver was consulted.

/// Streaming decoder for the original LHarc `-lh1-` (LZHUF) method.
///
/// Literal bytes and lengths 3...60 share a 314-symbol adaptive Huffman tree.
/// A match position is a fixed prefix code for the upper six bits followed by
/// six verbatim bits. The archive member's original size terminates the stream;
/// `-lh1-` has no in-band end marker.
final class LZHUFDecoder: Decompressor {
    private static let symbolCount = 314
    private static let nodeCount = symbolCount * 2 - 1
    private static let rootNode = nodeCount - 1
    private static let leafOffset = nodeCount
    private static let maximumFrequency = 0x8000
    private static let hintCount = 257
    private static let windowSize = 4_096
    private static let windowMask = windowSize - 1
    private static let maximumMatchLength = 60

    // The fixed position alphabet is canonical in symbol order. Its code
    // lengths are: 3; 4 x3; 5 x8; 6 x12; 7 x24; 8 x16.
    private static let positionTable: [UInt16] = {
        let lengths = lzhufPositionCodeLengths

        var result = [UInt16](repeating: 0, count: 256)
        var code = 0
        var previousLength = 0
        for symbol in 0..<lengths.count {
            let length = lengths[symbol]
            code <<= length - previousLength
            let first = code << (8 - length)
            let repetitions = 1 << (8 - length)
            let packed = UInt16((symbol << 8) | length)
            for suffix in 0..<repetitions {
                result[first | suffix] = packed
            }
            code += 1
            previousLength = length
        }
        return result
    }()

    private final class AdaptiveTree {
        // One sentinel frequency follows the 627 real nodes. Parent storage
        // also addresses the 314 synthetic leaf identifiers at 627...940.
        let frequencies: UnsafeMutablePointer<Int>
        let parents: UnsafeMutablePointer<Int>
        let frequencyHints = UnsafeMutablePointer<Int>.allocate(capacity: LZHUFDecoder.hintCount)
        let children: UnsafeMutablePointer<Int>

        init() {
            frequencies = UnsafeMutablePointer<Int>.allocate(
                capacity: LZHUFDecoder.nodeCount + 1
            )
            parents = UnsafeMutablePointer<Int>.allocate(
                capacity: LZHUFDecoder.nodeCount + LZHUFDecoder.symbolCount
            )
            children = UnsafeMutablePointer<Int>.allocate(
                capacity: LZHUFDecoder.nodeCount
            )
            frequencies.initialize(repeating: 0, count: LZHUFDecoder.nodeCount + 1)
            parents.initialize(
                repeating: 0,
                count: LZHUFDecoder.nodeCount + LZHUFDecoder.symbolCount
            )
            children.initialize(repeating: 0, count: LZHUFDecoder.nodeCount)

            for symbol in 0..<LZHUFDecoder.symbolCount {
                frequencies[symbol] = 1
                children[symbol] = symbol + LZHUFDecoder.leafOffset
                parents[symbol + LZHUFDecoder.leafOffset] = symbol
            }

            var child = 0
            var node = LZHUFDecoder.symbolCount
            while node <= LZHUFDecoder.rootNode {
                frequencies[node] = frequencies[child] + frequencies[child + 1]
                children[node] = child
                parents[child] = node
                child += 2
                node += 1
            }
            frequencies[LZHUFDecoder.nodeCount] = 0xFFFF
            parents[LZHUFDecoder.rootNode] = 0
            frequencyHints.initialize(repeating: 0, count: LZHUFDecoder.hintCount)
        }

        deinit {
            frequencies.deinitialize(count: LZHUFDecoder.nodeCount + 1)
            parents.deinitialize(
                count: LZHUFDecoder.nodeCount + LZHUFDecoder.symbolCount
            )
            children.deinitialize(count: LZHUFDecoder.nodeCount)
            frequencyHints.deinitialize(count: LZHUFDecoder.hintCount)
            frequencies.deallocate()
            parents.deallocate()
            children.deallocate()
            frequencyHints.deallocate()
        }
    }

    private let expectedSize: UInt64
    private let inputStorage: LHAPackedInputStorage
    private let window: UnsafeMutablePointer<UInt8>
    private let tree: AdaptiveTree
    private var bits: LHAStaticBitCursor

    private var windowPosition = LZHUFDecoder.windowSize
        - LZHUFDecoder.maximumMatchLength
    private var produced: UInt64 = 0
    private var pendingDistance = 0
    private var pendingLength = 0
    private var finished: Bool

    /// Creates an `-lh1-` decoder over one exactly bounded member payload.
    init(
        source: any ByteSource,
        offset: UInt64,
        compressedSize: UInt64,
        uncompressedSize: UInt64,
        limits: ReadLimits
    ) throws {
        try Checked.size(compressedSize, limit: limits.maxEntrySize)
        try Checked.size(uncompressedSize, limit: limits.maxEntrySize)
        try Checked.size(UInt64(Self.windowSize), limit: limits.maxDictionarySize)
        let end = try Checked.add(offset, compressedSize)
        guard end <= source.length else { throw KaitoError.truncated }

        let inputCount = try Checked.toInt(compressedSize)
        guard inputCount <= Int.max / 8 else {
            throw KaitoError.limitExceeded("LZHUF compressed input size")
        }
        let inputStorage = try LHAPackedInputStorage(
            source: source,
            offset: offset,
            count: inputCount,
            sentinelCount: 8
        )
        guard let allocation = malloc(Self.windowSize) else {
            throw KaitoError.limitExceeded("unable to allocate LZHUF dictionary")
        }
        let window = allocation.bindMemory(to: UInt8.self, capacity: Self.windowSize)
        // The LHarc ring begins at N-F with a preset space history. Filling the
        // whole allocation also makes unusual positions deterministic.
        window.initialize(repeating: 0x20, count: Self.windowSize)

        self.expectedSize = uncompressedSize
        self.inputStorage = inputStorage
        self.window = window
        self.tree = AdaptiveTree()
        self.bits = LHAStaticBitCursor(
            bytes: UnsafePointer(inputStorage.bytes),
            physicalByteCount: inputStorage.physicalCount,
            logicalBitCount: inputCount * 8
        )
        self.finished = uncompressedSize == 0
    }

    deinit {
        window.deinitialize(count: Self.windowSize)
        free(UnsafeMutableRawPointer(window))
    }

    var isFinished: Bool { finished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !finished else { return 0 }
        guard let output = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
            throw KaitoError.malformed("LZHUF output buffer has no storage")
        }

        let remainingOutput = try Checked.sub(expectedSize, produced)
        let outputLimit = try Checked.toInt(min(UInt64(buffer.count), remainingOutput))
        var outputPosition = 0

        var localBits = bits
        var remaining = pendingLength
        var copyDistance = pendingDistance
        let start = windowPosition
        defer {
            bits = localBits
            pendingLength = remaining
            pendingDistance = copyDistance
            produced += UInt64(outputPosition)
            if !finished, outputPosition > 0 {
                appendLZHistory(
                    window: window, windowMask: Self.windowMask, windowPosition: &windowPosition,
                    output: output, count: outputPosition
                )
            }
        }

        while outputPosition < outputLimit {
            if remaining > 0 {
                let count = min(remaining, outputLimit - outputPosition)
                copyLZMatchFillingBuffer(
                    window: window, windowMask: Self.windowMask, windowPosition: start,
                    distance: copyDistance, output: output, outputPosition: outputPosition,
                    count: count, outputLimit: outputLimit, block: SIMD16<UInt8>.self
                )
                outputPosition += count
                remaining -= count
                continue
            }

            let symbol = try decodeSymbol(&localBits)
            if symbol < 256 {
                output[outputPosition] = UInt8(symbol)
                outputPosition += 1
                continue
            }

            let length = symbol - 253
            guard (3...Self.maximumMatchLength).contains(length) else {
                throw KaitoError.malformed("invalid LZHUF match length")
            }
            let distance = try decodePosition(&localBits) + 1
            guard (1...Self.windowSize).contains(distance) else {
                throw KaitoError.malformed("invalid LZHUF match distance")
            }
            guard UInt64(length) <= remainingOutput - UInt64(outputPosition) else {
                throw KaitoError.malformed("LZHUF match exceeds the declared output size")
            }
            remaining = length
            copyDistance = distance
        }

        finished = UInt64(outputPosition) == remainingOutput
        return outputPosition
    }

    @inline(__always)
    private func decodeSymbol(_ bits: inout LHAStaticBitCursor) throws -> Int {
        var selected = Self.rootNode
        var node = tree.children[Self.rootNode]
        while node < Self.nodeCount {
            guard node >= 0, node < Self.rootNode else {
                throw KaitoError.malformed("invalid LZHUF adaptive tree")
            }
            selected = node + Int(bits.read(1))
            node = tree.children[selected]
        }
        guard !bits.overrun else { throw KaitoError.truncated }
        let symbol = node - Self.leafOffset
        guard (0..<Self.symbolCount).contains(symbol) else {
            throw KaitoError.malformed("invalid LZHUF adaptive symbol")
        }
        if tree.frequencies[Self.rootNode] >= Self.maximumFrequency {
            try reconstructTree()
            selected = tree.parents[node]
        }
        node = selected
        while node != Self.rootNode {
            guard node >= 0, node < Self.rootNode else {
                throw KaitoError.malformed("invalid LZHUF adaptive parent")
            }
            let promoted = try promote(node)
            node = tree.parents[promoted & ~1]
        }
        tree.frequencies[Self.rootNode] += 1
        return symbol
    }

    @inline(__always)
    private func decodePosition(_ bits: inout LHAStaticBitCursor) throws -> Int {
        let value = bits.peek(14)
        let prefix = Int(value >> 6)
        let entry = Self.positionTable[prefix]
        let length = Int(entry & 0x00FF)
        let upper = Int(entry >> 8)
        guard (3...8).contains(length), (0..<64).contains(upper) else {
            throw KaitoError.malformed("invalid LZHUF position prefix")
        }
        bits.consumePeeked(length + 6)
        guard !bits.overrun else { throw KaitoError.truncated }
        let lower = Int(value >> (8 - length)) & 63
        return (upper << 6) | lower
    }

    @inline(__always)
    private func promote(_ node: Int) throws -> Int {
        let frequency = tree.frequencies[node]
        var target = node
        if frequency == tree.frequencies[node + 1] {
            target = node + 1
            if frequency < Self.hintCount {
                let hint = tree.frequencyHints[frequency]
                if hint >= target, tree.frequencies[hint] == frequency {
                    target = hint
                }
            }
            while frequency == tree.frequencies[target + 1] {
                target += 1
                guard target < Self.rootNode else {
                    throw KaitoError.malformed("invalid LZHUF frequency ordering")
                }
            }
            if frequency < Self.hintCount { tree.frequencyHints[frequency] = target - 1 }
            let child = tree.children[node]
            try setParent(of: child, to: target)
            try setParent(of: tree.children[target], to: node)
            tree.children[node] = tree.children[target]
            tree.children[target] = child
        }
        tree.frequencies[target] = frequency + 1
        return target
    }

    private func reconstructTree() throws {
        var leafCount = 0
        for node in 0..<Self.nodeCount where tree.children[node] >= Self.leafOffset {
            guard leafCount < Self.symbolCount else {
                throw KaitoError.malformed("too many LZHUF leaves")
            }
            tree.frequencies[leafCount] = (tree.frequencies[node] + 1) >> 1
            tree.children[leafCount] = tree.children[node]
            leafCount += 1
        }
        guard leafCount == Self.symbolCount else {
            throw KaitoError.malformed("incomplete LZHUF adaptive tree")
        }

        var child = 0
        var nextNode = Self.symbolCount
        while nextNode < Self.nodeCount {
            guard child + 1 < nextNode else {
                throw KaitoError.malformed("invalid LZHUF reconstruction pair")
            }
            let frequency = tree.frequencies[child] + tree.frequencies[child + 1]
            var insertion = nextNode
            while insertion > 0, frequency < tree.frequencies[insertion - 1] {
                tree.frequencies[insertion] = tree.frequencies[insertion - 1]
                tree.children[insertion] = tree.children[insertion - 1]
                insertion -= 1
            }
            guard insertion > child else {
                throw KaitoError.malformed("invalid LZHUF reconstruction order")
            }
            tree.frequencies[insertion] = frequency
            tree.children[insertion] = child
            child += 2
            nextNode += 1
        }

        for node in 0..<Self.nodeCount {
            try setParent(of: tree.children[node], to: node)
        }
        tree.frequencies[Self.nodeCount] = 0xFFFF
        tree.parents[Self.rootNode] = 0
    }

    @inline(__always)
    private func setParent(of children: Int, to parent: Int) throws {
        guard (0..<(Self.leafOffset + Self.symbolCount)).contains(children) else {
            throw KaitoError.malformed("invalid LZHUF child identifier")
        }
        tree.parents[children] = parent
    }
}
