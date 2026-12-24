import Foundation

// Provenance: RAR 1.5-4.x format notes §16-17 and RAR 2.50 black-box archives.
// No 7-Zip Rar20, unrar source, XADMaster, or The Unarchiver source was used.
final class RAR20Decoder: Decompressor {
    static let windowSize = 1 << 20
    private static let windowMask = windowSize - 1
    private static let mainSymbolCount = 298
    private static let distanceSymbolCount = 48
    private static let lengthSymbolCount = 28
    private static let levelSymbolCount = 19
    private static let combinedLengthCount = mainSymbolCount + distanceSymbolCount + lengthSymbolCount
    private static let audioSymbolCount = 257
    private static let maximumTableLength = 1_028

    enum BlockMode {
        case lz
        case audio(channels: Int)
    }

    struct AudioChannelState {
        var k = SIMD8<Int16>.zero
        var features = SIMD8<Int16>.zero
        var lastDelta: Int16 = 0
        var lastChar: Int16 = 0
        var byteCount: UInt8 = 0
        var dif = SIMD16<UInt16>.zero
    }

    private static let lengthBases = [0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20,
        24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224]
    private static let lengthBits = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2,
        2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5]
    private static let distanceBases = [0, 1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 48,
        64, 96, 128, 192, 256, 384, 512, 768, 1_024, 1_536, 2_048, 3_072,
        4_096, 6_144, 8_192, 12_288, 16_384, 24_576, 32_768, 49_152, 65_536,
        98_304, 131_072, 196_608, 262_144, 327_680, 393_216, 458_752, 524_288,
        589_824, 655_360, 720_896, 786_432, 851_968, 917_504, 983_040]
    private static let distanceBits = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4,
        5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13, 14, 14,
        15, 15, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16, 16]
    private static let shortBases = [0, 4, 8, 16, 32, 64, 128, 192]
    private static let shortBits = [2, 2, 3, 4, 5, 6, 6, 6]

    final class SolidState {
        /// The position wraps at windowSize, also where a member's own window is shorter. Matches are
        /// checked against historySize, so a byte is read only after it was written.
        fileprivate let window: UnsafeMutableBufferPointer<UInt8>
        var windowPosition = 0
        var historySize = 0
        var oldDistances = SIMD4<Int>.zero
        var oldDistancePointer = 0
        var lastDistance = 0
        var lastLength = 0
        var previousLengths = [UInt8](repeating: 0, count: RAR20Decoder.maximumTableLength)
        var levelLengths = [UInt8](repeating: 0, count: RAR20Decoder.levelSymbolCount)
        let levelTable = RAR20HuffmanTable()
        let mainTable = RAR20HuffmanTable()
        let distanceTable = RAR20HuffmanTable()
        let lengthTable = RAR20HuffmanTable()
        let audioTables = (0..<4).map { _ in RAR20HuffmanTable() }
        var audioChannels = [RAR20Decoder.AudioChannelState](repeating: .init(), count: 4)
        var channelDelta: Int16 = 0
        var currentChannel = 0
        var tablesWereRead = false
        var mode: RAR20Decoder.BlockMode = .lz

        init(dictionarySize: UInt64) throws {
            window = .allocate(capacity: RAR20Decoder.windowSize)
            window.initialize(repeating: 0)
        }

        /// The state of one member that no other member continues. Its window holds what the member writes.
        fileprivate init(memberSize: UInt64) {
            window = .allocate(capacity: Int(min(memberSize, UInt64(RAR20Decoder.windowSize))))
        }

        deinit { window.deallocate() }
    }

    private let state: SolidState
    private let expectedSize: UInt64
    private var bits: MSBFirstBitReader
    private var produced: UInt64 = 0
    private var pendingDistance = 0
    private var pendingLength = 0
    private var finished = false
    private var terminalError: (any Error)?

    var isFinished: Bool { finished && terminalError == nil }

    init(
        source: any ByteSource,
        offset: UInt64,
        compressedSize: UInt64,
        expectedSize: UInt64,
        unpackVersion: UInt8,
        method: UInt8,
        dictionarySize: UInt64,
        isSolid: Bool,
        limits: ReadLimits,
        solidState suppliedSolidState: SolidState? = nil
    ) throws {
        guard unpackVersion == 20 || unpackVersion == 26 else {
            throw KaitoError.unsupportedMethod("RAR4 unpack version \(unpackVersion)")
        }
        guard (0x31...0x35).contains(method) else {
            throw KaitoError.unsupportedMethod(String(format: "RAR4 method 0x%02x", method))
        }
        guard !isSolid || suppliedSolidState != nil else {
            throw KaitoError.unsupportedMethod("RAR4 solid continuation requires shared state")
        }
        let end = try Checked.add(offset, compressedSize)
        guard end <= source.length else { throw KaitoError.truncated }
        try Checked.size(expectedSize, limit: limits.maxEntrySize)
        try Checked.size(compressedSize, limit: limits.maxEntrySize)
        try Checked.size(UInt64(Self.windowSize), limit: limits.maxDictionarySize)
        _ = dictionarySize
        let count = try Checked.toInt(compressedSize)
        let input = try readByteRange(source: source, offset: offset, count: count)
        bits = MSBFirstBitReader(bytes: input)
        state = suppliedSolidState ?? SolidState(memberSize: expectedSize)
        self.expectedSize = expectedSize
        if expectedSize > 0, !isSolid || !state.tablesWereRead { try readTables(&bits) }
        finished = expectedSize == 0
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if let terminalError { throw terminalError }
        guard !finished, !buffer.isEmpty else { return 0 }
        do {
            let limit = Int(min(UInt64(buffer.count), expectedSize - produced))
            let output = buffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
            let window = state.window.baseAddress!
            try decode(&bits, into: output, limit: limit, window: window)
            appendLZHistory(window: window, windowMask: Self.windowMask, windowPosition: &state.windowPosition,
                            output: output, count: limit)
            state.historySize = min(state.historySize + min(limit, Self.windowSize), Self.windowSize)
            produced += UInt64(limit)
            finished = produced == expectedSize
            return limit
        } catch {
            terminalError = error
            throw error
        }
    }

    private func decode(_ bits: inout MSBFirstBitReader, into output: UnsafeMutablePointer<UInt8>,
                        limit: Int, window: UnsafePointer<UInt8>) throws {
        var count = 0
        while count < limit {
            if pendingLength > 0 {
                guard pendingDistance > 0, pendingDistance - count <= state.historySize else {
                    throw KaitoError.malformed("RAR4 match distance exceeds history")
                }
                let available = min(pendingLength, limit - count)
                copyLZMatchFillingBuffer(window: window, windowMask: Self.windowMask, windowPosition: state.windowPosition,
                    distance: pendingDistance, output: output, outputPosition: count,
                    count: available, outputLimit: limit, block: SIMD16<UInt8>.self)
                pendingLength -= available
                count += available
                continue
            }
            if case .audio(let channels) = state.mode {
                var channel = state.currentChannel
                var delta = state.channelDelta
                try state.audioChannels.withUnsafeMutableBufferPointer { values in
                    while count < limit {
                        let number = try state.audioTables[channel].decode(&bits)
                        guard !bits.overrun else { throw KaitoError.truncated }
                        if number == 256 { break }
                        output[count] = Self.decodeAudio(number, value: &values[channel], channelDelta: &delta)
                        count += 1
                        channel = channel + 1 == channels ? 0 : channel + 1
                    }
                }
                state.currentChannel = channel
                state.channelDelta = delta
                if count < limit { try readTables(&bits) }
                continue
            }
            let number = try state.mainTable.decode(&bits)
            guard !bits.overrun else { throw KaitoError.truncated }
            switch number {
            case 0...255:
                output[count] = UInt8(number)
                count += 1
            case 256:
                guard state.lastDistance > 0, state.lastLength > 0 else {
                    throw KaitoError.malformed("RAR4 repeat match has no previous match")
                }
                try appendMatch(distance: state.lastDistance, length: state.lastLength)
            case 257...260:
                let distance = state.oldDistances[(state.oldDistancePointer - (number - 256)) & 3]
                let lengthNumber = try state.lengthTable.decode(&bits)
                var length = Self.lengthBases[lengthNumber] + 2
                length += try bits.readRequired(Self.lengthBits[lengthNumber])
                if distance >= 0x101 { length += 1 }
                if distance >= 0x2000 { length += 1 }
                if distance >= 0x40000 { length += 1 }
                try appendMatch(distance: distance, length: length)
            case 261...268:
                let index = number - 261
                var distance = Self.shortBases[index] + 1
                distance += try bits.readRequired(Self.shortBits[index])
                try appendMatch(distance: distance, length: 2)
            case 269:
                try readTables(&bits)
            case 270...297:
                let index = number - 270
                var length = Self.lengthBases[index] + 3
                length += try bits.readRequired(Self.lengthBits[index])
                let distanceNumber = try state.distanceTable.decode(&bits)
                var distance = Self.distanceBases[distanceNumber] + 1
                distance += try bits.readRequired(Self.distanceBits[distanceNumber])
                if distance >= 0x2000 { length += 1 }
                if distance >= 0x40000 { length += 1 }
                try appendMatch(distance: distance, length: length)
            default:
                throw KaitoError.malformed("RAR4 main symbol \(number)")
            }
        }
    }

    private func readTables(_ bits: inout MSBFirstBitReader) throws {
        let field = try bits.peek(16)
        guard !bits.overrun else { throw KaitoError.truncated }
        _ = try bits.readRequired(2)
        let keepPrevious = field & 0x4000 != 0
        let isAudio = field & 0x8000 != 0
        let channels = isAudio ? Int((field >> 12) & 3) + 1 : 1
        let tableSize = isAudio ? channels * Self.audioSymbolCount : Self.combinedLengthCount
        if isAudio {
            _ = try bits.readRequired(2)
            if state.currentChannel >= channels { state.currentChannel = 0 }
        }
        state.mode = isAudio ? .audio(channels: channels) : .lz
        if !keepPrevious {
            state.previousLengths.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
        }
        for index in 0..<Self.levelSymbolCount {
            state.levelLengths[index] = UInt8(try bits.readRequired(4))
        }
        let levelTable = state.levelTable
        try levelTable.build(state.levelLengths)
        var index = 0
        while index < tableSize {
            let symbol = try levelTable.decode(&bits)
            switch symbol {
            case 0...15:
                state.previousLengths[index] = UInt8((Int(state.previousLengths[index]) + symbol) & 0x0f)
                index += 1
            case 16:
                guard index > 0 else { throw KaitoError.malformed("RAR4 length repeat has no predecessor") }
                let run = try bits.readRequired(2) + 3
                guard run <= tableSize - index else {
                    throw KaitoError.malformed("RAR4 length repeat exceeds the table")
                }
                let repeated = state.previousLengths[index - 1]
                for destination in index..<(index + run) { state.previousLengths[destination] = repeated }
                index += run
            case 17:
                let run = try bits.readRequired(3) + 3
                guard run <= tableSize - index else {
                    throw KaitoError.malformed("RAR4 zero run exceeds the table")
                }
                for destination in index..<(index + run) { state.previousLengths[destination] = 0 }
                index += run
            case 18:
                let run = try bits.readRequired(7) + 11
                guard run <= tableSize - index else {
                    throw KaitoError.malformed("RAR4 zero run exceeds the table")
                }
                for destination in index..<(index + run) { state.previousLengths[destination] = 0 }
                index += run
            default:
                throw KaitoError.malformed("RAR4 level symbol \(symbol)")
            }
        }
        if isAudio {
            for channel in 0..<channels {
                let start = channel * Self.audioSymbolCount
                try state.audioTables[channel].build(state.previousLengths[start..<(start + Self.audioSymbolCount)])
            }
        } else {
            let mainEnd = Self.mainSymbolCount
            let distanceEnd = mainEnd + Self.distanceSymbolCount
            try state.mainTable.build(state.previousLengths[0..<mainEnd])
            try state.distanceTable.build(state.previousLengths[mainEnd..<distanceEnd], requireSymbol: false)
            try state.lengthTable.build(state.previousLengths[distanceEnd..<Self.combinedLengthCount], requireSymbol: false)
        }
        state.tablesWereRead = true
    }

    private static func decodeAudio(_ delta: Int, value: inout AudioChannelState, channelDelta: inout Int16) -> UInt8 {
        value.byteCount &+= 1
        let features = SIMD8<Int16>(value.lastDelta, value.lastDelta &- value.features[0],
                                    value.features[1], value.features[2], channelDelta, 0, 0, 0)
        value.features = features
        let prediction = 8 &* value.lastChar &+ (value.k &* features).wrappedSum()
        let decoded = ((prediction >> 3) &- Int16(delta)) & 0xff
        let error = Int16(Int8(truncatingIfNeeded: delta)) << 3
        let residual = SIMD8<Int16>(repeating: error)
        let differences = SIMD16<Int16>(lowHalf: residual &- features, highHalf: residual &+ features)
        let sign = differences &>> 15
        value.dif &+= SIMD16<UInt16>(truncatingIfNeeded: (differences ^ sign) &- sign)
        let nextDelta = Int16(Int8(truncatingIfNeeded: decoded &- value.lastChar))
        channelDelta = nextDelta
        value.lastDelta = nextDelta
        value.lastChar = decoded
        if value.byteCount & 0x1f == 0 {
            var minimum = value.dif[5], winner = 0
            for index in 0..<5 {
                if value.dif[index] < minimum {
                    minimum = value.dif[index]
                    winner = 2 * index + 1
                }
                if value.dif[index + 8] < minimum {
                    minimum = value.dif[index + 8]
                    winner = 2 * index + 2
                }
            }
            value.dif = .zero
            if winner > 0 {
                let index = (winner - 1) / 2
                if winner % 2 == 1 {
                    if value.k[index] >= -16 { value.k[index] -= 1 }
                } else if value.k[index] < 16 { value.k[index] += 1 }
            }
        }
        return UInt8(decoded)
    }

    private func appendMatch(distance: Int, length: Int) throws {
        guard distance > 0, length > 0 else { throw KaitoError.malformed("RAR4 invalid match") }
        state.oldDistances[state.oldDistancePointer] = distance
        state.oldDistancePointer = (state.oldDistancePointer + 1) & 3
        state.lastDistance = distance
        state.lastLength = length
        pendingDistance = distance
        pendingLength = length
    }
}

private extension MSBFirstBitReader {
    mutating func readRequired(_ count: Int) throws -> Int {
        let value = try read(count)
        guard !overrun else { throw KaitoError.truncated }
        return Int(value)
    }
}

final class RAR20HuffmanTable {
    private static let primaryBits = 10
    private static let primaryCount = 1 << primaryBits
    private let primary: UnsafeMutablePointer<UInt32>
    private var counts = [Int](repeating: 0, count: 16)
    private var firstCodes = [Int](repeating: 0, count: 16)
    private var firstSymbols = [Int](repeating: 0, count: 16)
    private var symbols = [Int]()

    init() {
        primary = .allocate(capacity: Self.primaryCount)
        primary.initialize(repeating: 0, count: Self.primaryCount)
    }

    deinit {
        primary.deinitialize(count: Self.primaryCount)
        primary.deallocate()
    }

    /// Reuses the table's storage: a member may start a new block every few hundred bytes. The lengths are
    /// checked before the table changes.
    func build(_ lengths: some Collection<UInt8>, requireSymbol: Bool = true) throws {
        try withUnsafeTemporaryAllocation(of: Int.self, capacity: 48) { scratch in
            scratch.initialize(repeating: 0)
            let base = scratch.baseAddress!
            try build(
                lengths, requireSymbol: requireSymbol, newCounts: base,
                nextCodes: base.advanced(by: 16), nextSymbols: base.advanced(by: 32)
            )
        }
    }

    /// newCounts holds zeros. The three buffers have an element for each length 0...15.
    private func build(
        _ lengths: some Collection<UInt8>, requireSymbol: Bool, newCounts: UnsafeMutablePointer<Int>,
        nextCodes: UnsafeMutablePointer<Int>, nextSymbols: UnsafeMutablePointer<Int>
    ) throws {
        var populated = 0
        for length in lengths {
            guard length <= 15 else { throw KaitoError.malformed("RAR4 Huffman length exceeds 15") }
            if length > 0 {
                newCounts[Int(length)] += 1
                populated += 1
            }
        }
        guard populated > 0 || !requireSymbol else { throw KaitoError.malformed("RAR4 Huffman table is empty") }
        var available = 1
        for length in 1...15 {
            available = (available << 1) - newCounts[length]
            guard available >= 0 else { throw KaitoError.malformed("RAR4 oversubscribed Huffman table") }
        }
        var code = 0, index = 0
        for length in 1...15 {
            code = (code + newCounts[length - 1]) << 1
            counts[length] = newCounts[length]
            firstCodes[length] = code
            firstSymbols[length] = index
            nextCodes[length] = code
            nextSymbols[length] = index
            index += newCounts[length]
        }
        symbols.removeAll(keepingCapacity: true)
        symbols.append(contentsOf: repeatElement(0, count: populated))
        var primaryFilled = 0
        try symbols.withUnsafeMutableBufferPointer { symbols in
            for (symbol, length) in lengths.enumerated() where length > 0 {
                let count = Int(length)
                let canonicalCode = nextCodes[count]
                guard canonicalCode < 1 << count else { throw KaitoError.malformed("RAR4 canonical Huffman code") }
                symbols[nextSymbols[count]] = symbol
                nextSymbols[count] += 1
                nextCodes[count] += 1
                if count <= Self.primaryBits {
                    let first = canonicalCode << (Self.primaryBits - count)
                    let repetitions = 1 << (Self.primaryBits - count)
                    let record = UInt32(count) << 16 | UInt32(symbol + 1)
                    primary.advanced(by: first).update(repeating: record, count: repetitions)
                    primaryFilled = max(primaryFilled, first + repetitions)
                }
            }
        }
        if primaryFilled < Self.primaryCount {
            primary.advanced(by: primaryFilled).update(
                repeating: 0, count: Self.primaryCount - primaryFilled
            )
        }
    }

    @inline(__always)
    func decode(_ bits: inout MSBFirstBitReader) throws -> Int {
        let record = primary[Int(try bits.peekPadded(Self.primaryBits))]
        if record != 0 {
            try bits.consume(Int(record >> 16))
            return Int(record & 0xffff) - 1
        }
        return try decodeLong(&bits)
    }

    @inline(never)
    private func decodeLong(_ bits: inout MSBFirstBitReader) throws -> Int {
        let prefix = Int(try bits.peekPadded(15))
        for length in (Self.primaryBits + 1)...15 {
            let code = prefix >> (15 - length)
            let relative = code - firstCodes[length]
            if relative >= 0, relative < counts[length] {
                try bits.consume(length)
                let index = firstSymbols[length] + relative
                guard symbols.indices.contains(index) else { throw KaitoError.malformed("RAR4 Huffman symbol") }
                return symbols[index]
            }
        }
        try bits.consume(15)
        guard !bits.overrun else { throw KaitoError.truncated }
        throw KaitoError.malformed("RAR4 invalid Huffman code")
    }
}
