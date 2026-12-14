import Foundation

// Provenance: RAR 1.3/1.5 format notes §6 and RAR 1.54 black-box archives.
// No 7-Zip Rar15, unrar source, XADMaster, or The Unarchiver source was used.
final class RAR15Decoder: Decompressor {
    static let windowSize = 1 << 16
    private static let windowMask = windowSize - 1
    private static let decL1 = [0x8000, 0xa000, 0xc000, 0xd000, 0xe000, 0xea00,
        0xee00, 0xf000, 0xf200, 0xf200, 0xffff]
    private static let posL1 = [0, 0, 0, 2, 3, 5, 7, 11, 16, 20, 24, 32, 32]
    private static let decL2 = [0xa000, 0xc000, 0xd000, 0xe000, 0xea00, 0xee00,
        0xf000, 0xf200, 0xf240, 0xffff]
    private static let posL2 = [0, 0, 0, 0, 5, 7, 9, 13, 18, 22, 26, 34, 36]
    private static let decHf0 = [0x8000, 0xc000, 0xe000, 0xf200, 0xf200, 0xf200,
        0xf200, 0xf200, 0xffff]
    private static let posHf0 = [0, 0, 0, 0, 0, 8, 16, 24, 33, 33, 33, 33, 33]
    private static let decHf1 = [0x2000, 0xc000, 0xe000, 0xf000, 0xf200, 0xf200,
        0xf7e0, 0xffff]
    private static let posHf1 = [0, 0, 0, 0, 0, 0, 4, 44, 60, 76, 80, 80, 127]
    private static let decHf2 = [0x1000, 0x2400, 0x8000, 0xc000, 0xfa00, 0xffff,
        0xffff, 0xffff]
    private static let posHf2 = [0, 0, 0, 0, 0, 0, 2, 7, 53, 117, 233, 0, 0]
    private static let decHf3 = [0x0800, 0x2400, 0xee00, 0xfe80, 0xffff, 0xffff, 0xffff]
    private static let posHf3 = [0, 0, 0, 0, 0, 0, 0, 2, 16, 218, 251, 0, 0]
    private static let decHf4 = [0xff00, 0xffff, 0xffff, 0xffff, 0xffff, 0xffff]
    private static let posHf4 = [0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 0, 0, 0]
    private static let shortLen1 = [1, 3, 4, 4, 5, 6, 7, 8, 8, 4, 4, 5, 6, 6, 4, 0]
    private static let shortXor1 = [0x00, 0xa0, 0xd0, 0xe0, 0xf0, 0xf8, 0xfc, 0xfe,
        0xff, 0xc0, 0x80, 0x90, 0x98, 0x9c, 0xb0]
    private static let shortLen2 = [2, 3, 3, 3, 4, 4, 5, 6, 6, 4, 4, 5, 6, 6, 4, 0]
    private static let shortXor2 = [0x00, 0x40, 0x60, 0xa0, 0xd0, 0xe0, 0xf0, 0xf8,
        0xfc, 0xc0, 0x80, 0x90, 0x98, 0x9c, 0xb0]

    final class SolidState {
        var chSet = UnsafeMutableBufferPointer<Int>.allocate(capacity: 256)
        var chSetA = UnsafeMutableBufferPointer<Int>.allocate(capacity: 256)
        var chSetB = UnsafeMutableBufferPointer<Int>.allocate(capacity: 256)
        var chSetC = UnsafeMutableBufferPointer<Int>.allocate(capacity: 256)
        var nToPl = UnsafeMutableBufferPointer<Int>.allocate(capacity: 256)
        var nToPlB = UnsafeMutableBufferPointer<Int>.allocate(capacity: 256)
        var nToPlC = UnsafeMutableBufferPointer<Int>.allocate(capacity: 256)
        var window = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: RAR15Decoder.windowSize)
        var unpPtr = 0
        var firstWinDone = false
        var avrPlc = 0x3500
        var avrPlcB = 0
        var avrLn1 = 0
        var avrLn2 = 0
        var avrLn3 = 0
        var maxDist3 = 0x2001
        var nhfb = 0x80
        var nlzb = 0x80
        var numHuf = 0
        var buf60 = 0
        var stMode = 0
        var lCount = 0
        var flagBuf = 0
        var flagsCnt = 0
        var oldDistances = SIMD4<Int>(repeating: -1)
        var oldDistancePointer = 0
        var lastDistance = -1
        var lastLength = 0

        init(dictionarySize: UInt64) throws {
            for index in 0..<256 {
                chSet[index] = index << 8
                chSetA[index] = index
                chSetB[index] = index << 8
                chSetC[index] = ((256 - index) & 0xff) << 8
                nToPl[index] = 0
                nToPlB[index] = 0
                nToPlC[index] = 0
            }
            window.initialize(repeating: 0)
            RAR15Decoder.corrHuff(&chSetB, &nToPlB)
        }

        deinit {
            chSet.deallocate()
            chSetA.deallocate()
            chSetB.deallocate()
            chSetC.deallocate()
            nToPl.deallocate()
            nToPlB.deallocate()
            nToPlC.deallocate()
            window.deallocate()
        }
    }

    private let state: SolidState
    private let expectedSize: UInt64
    private var bits: MSBFirstBitReader
    private var produced: UInt64 = 0
    private var pendingDistance = 0
    private var pendingLength = 0
    private var pendingZeroFill = false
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
        guard unpackVersion == 15 || unpackVersion == 13 else {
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
        state = try suppliedSolidState ?? SolidState(dictionarySize: dictionarySize)
        self.expectedSize = expectedSize
        state.flagBuf = 0
        state.flagsCnt = 0
        state.stMode = 0
        state.lCount = 0
        if expectedSize > 0 {
            try getFlagsBuf()
            state.flagsCnt = 8
        }
        finished = expectedSize == 0
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if let terminalError { throw terminalError }
        guard !finished, !buffer.isEmpty else { return 0 }
        do {
            let limit = Int(min(UInt64(buffer.count), expectedSize - produced))
            let buffer = UnsafeMutableRawBufferPointer(rebasing: buffer.prefix(limit))
            var count = 0
            while count < limit {
                if pendingLength > 0 {
                    count += copyMatch(into: buffer, offset: count)
                    continue
                }
                if state.stMode != 0 {
                    try huffDecode(into: buffer, offset: &count)
                    continue
                }
                state.flagsCnt -= 1
                if state.flagsCnt < 0 {
                    try getFlagsBuf()
                    state.flagsCnt = 7
                }
                if state.flagBuf & 0x80 != 0 {
                    state.flagBuf <<= 1
                    if state.nlzb > state.nhfb {
                        try longLZ(offset: count)
                    } else {
                        try huffDecode(into: buffer, offset: &count)
                    }
                } else {
                    state.flagBuf <<= 1
                    state.flagsCnt -= 1
                    if state.flagsCnt < 0 {
                        try getFlagsBuf()
                        state.flagsCnt = 7
                    }
                    if state.flagBuf & 0x80 != 0 {
                        state.flagBuf <<= 1
                        if state.nlzb > state.nhfb {
                            try huffDecode(into: buffer, offset: &count)
                        } else {
                            try longLZ(offset: count)
                        }
                    } else {
                        state.flagBuf <<= 1
                        try shortLZ(offset: count)
                    }
                }
            }
            if count >= Self.windowSize - state.unpPtr { state.firstWinDone = true }
            appendLZHistory(window: state.window.baseAddress!, windowMask: Self.windowMask,
                            windowPosition: &state.unpPtr, output: buffer.baseAddress!.assumingMemoryBound(to: UInt8.self),
                            count: count)
            produced += UInt64(count)
            finished = produced == expectedSize
            return count
        } catch {
            terminalError = error
            throw error
        }
    }

    @inline(__always)
    private func getBits() throws -> Int {
        Int(try bits.peekPadded(16))
    }

    @inline(__always)
    private func addBits(_ count: Int) throws {
        guard (0...32).contains(count) else { throw KaitoError.malformed("RAR4 invalid bit count") }
        try bits.consume(count)
        guard !bits.overrun else { throw KaitoError.truncated }
    }

    private static let tableL1 = makeTable(2, decL1, posL1)
    private static let tableL2 = makeTable(3, decL2, posL2)
    private static let tableHf0 = makeTable(4, decHf0, posHf0)
    private static let tableHf1 = makeTable(5, decHf1, posHf1)
    private static let tableHf2 = makeTable(5, decHf2, posHf2)
    private static let tableHf3 = makeTable(6, decHf3, posHf3)
    private static let tableHf4 = makeTable(8, decHf4, posHf4)

    private static func makeTable(_ start: Int, _ dec: [Int], _ pos: [Int]) -> [UInt16] {
        var index = 0
        return (0..<4096).map { prefix in
            let num = prefix << 4
            while dec[index] <= num { index += 1 }
            let width = start + index
            let base = index > 0 ? dec[index - 1] : 0
            let symbol = ((num - base) >> (16 - width)) + pos[width]
            return UInt16((symbol << 4) | width)
        }
    }

    @inline(__always)
    private func decodeNum(_ table: [UInt16]) throws -> Int {
        try decodeNum(table, field: getBits())
    }

    @inline(__always)
    private func decodeNum(_ table: [UInt16], field: Int) throws -> Int {
        let record = Int(table[field >> 4])
        try addBits(record & 15)
        return record >> 4
    }

    private func getFlagsBuf() throws {
        let place = try decodeNum(Self.tableHf2)
        guard state.chSetC.indices.contains(place) else {
            throw KaitoError.malformed("RAR4 flag position place=\(place)")
        }
        var flags = 0
        var newPlace = 0
        while true {
            flags = state.chSetC[place]
            newPlace = state.nToPlC[flags & 0xff]
            guard state.chSetC.indices.contains(newPlace) else {
                throw KaitoError.malformed("RAR4 flag position place=\(place) newPlace=\(newPlace)")
            }
            state.nToPlC[flags & 0xff] += 1
            flags += 1
            guard flags & 0xff != 0 else {
                Self.corrHuff(&state.chSetC, &state.nToPlC)
                continue
            }
            break
        }
        state.flagBuf = state.chSetC[place] >> 8
        state.chSetC[place] = state.chSetC[newPlace]
        state.chSetC[newPlace] = flags
    }

    private func huffDecode(into buffer: UnsafeMutableRawBufferPointer, offset: inout Int) throws {
        let field = try getBits()
        var place: Int
        if state.avrPlc > 0x75ff {
            place = try decodeNum(Self.tableHf4, field: field)
        } else if state.avrPlc > 0x5dff {
            place = try decodeNum(Self.tableHf3, field: field)
        } else if state.avrPlc > 0x35ff {
            place = try decodeNum(Self.tableHf2, field: field)
        } else if state.avrPlc > 0x0dff {
            place = try decodeNum(Self.tableHf1, field: field)
        } else {
            place = try decodeNum(Self.tableHf0, field: field)
        }
        place &= 0xff
        if state.stMode != 0 {
            if place == 0, field > 0x0fff { place = 0x100 }
            place -= 1
            if place == -1 {
                let control = try getBits()
                try addBits(1)
                if control & 0x8000 != 0 {
                    state.numHuf = 0
                    state.stMode = 0
                    return
                }
                let length = control & 0x4000 != 0 ? 4 : 3
                try addBits(1)
                var distance = try decodeNum(Self.tableHf2)
                distance = (distance << 5) | (try getBits() >> 11)
                try addBits(5)
                appendMatch(distance: distance, length: length, record: false, offset: offset)
                return
            }
        } else if state.numHuf >= 16, state.flagsCnt == 0 {
            state.stMode = 1
        }
        state.avrPlc += place
        state.avrPlc -= state.avrPlc >> 8
        state.nhfb += 16
        if state.nhfb > 0xff {
            state.nhfb = 0x90
            state.nlzb >>= 1
        }
        guard state.chSet.indices.contains(place) else {
            throw KaitoError.malformed("RAR4 literal position place=\(place)")
        }
        let literal = state.chSet[place] >> 8
        guard (0...255).contains(literal) else {
            throw KaitoError.malformed("RAR4 literal state place=\(place) entry=\(state.chSet[place])")
        }
        buffer[offset] = UInt8(literal)
        offset += 1
        state.numHuf += 1
        var current = 0
        var newPlace = 0
        while true {
            current = state.chSet[place]
            newPlace = state.nToPl[current & 0xff]
            guard state.chSet.indices.contains(newPlace) else {
                throw KaitoError.malformed(
                    "RAR4 literal position place=\(place) newPlace=\(newPlace) entry=\(current)"
                )
            }
            state.nToPl[current & 0xff] += 1
            current += 1
            guard current & 0xff > 0xa1 else { break }
            Self.corrHuff(&state.chSet, &state.nToPl)
        }
        state.chSet[place] = state.chSet[newPlace]
        state.chSet[newPlace] = current
    }

    private static let shortTable: [UInt8] = (0..<1024).map { entry in
        let first = entry < 512
        let lengths = first ? shortLen1 : shortLen2
        let codes = first ? shortXor1 : shortXor2
        let prefix = entry & 255
        for length in codes.indices {
            let width = length == (first ? 1 : 3) ? 3 + ((entry >> 8) & 1) : lengths[length]
            if (prefix ^ codes[length]) & ~(0xff >> width) == 0 {
                return UInt8((length << 4) | width)
            }
        }
        return 0
    }

    private func shortLZ(offset: Int) throws {
        state.numHuf = 0
        var field = try getBits()
        if state.lCount == 2 {
            try addBits(1)
            if field >= 0x8000 {
                appendMatch(distance: state.lastDistance, length: state.lastLength, record: false, offset: offset)
                return
            }
            field <<= 1
            state.lCount = 0
        }
        let tableOffset = (state.avrLn1 < 37 ? 0 : 512) | (state.buf60 << 8)
        let record = Int(Self.shortTable[tableOffset | (field >> 8)])
        guard record != 0 else { throw KaitoError.malformed("RAR4 short match code") }
        try addBits(record & 15)
        let length = record >> 4
        if length == 9 {
            state.lCount += 1
            appendMatch(distance: state.lastDistance, length: state.lastLength, record: false, offset: offset)
            return
        }
        if length == 14 {
            state.lCount = 0
            let matchLength = try decodeNum(Self.tableL2) + 5
            let distance = (try getBits() >> 1) | 0x8000
            try addBits(15)
            state.lastDistance = distance
            state.lastLength = matchLength
            appendMatch(distance: distance, length: matchLength, record: false, offset: offset)
            return
        }
        if length >= 10 {
            state.lCount = 0
            let savedLength = length
            let distance = state.oldDistances[(state.oldDistancePointer - (length - 9)) & 3]
            var matchLength = try decodeNum(Self.tableL1) + 2
            if matchLength == 0x101, savedLength == 10 {
                state.buf60 ^= 1
                return
            }
            if distance > 256 { matchLength += 1 }
            if distance >= state.maxDist3 { matchLength += 1 }
            appendMatch(distance: distance, length: matchLength, record: true, offset: offset)
            return
        }
        state.lCount = 0
        state.avrLn1 += length
        state.avrLn1 -= state.avrLn1 >> 4
        let place = try decodeNum(Self.tableHf2) & 0xff
        let distance = state.chSetA[place]
        if place > 0 {
            let previous = state.chSetA[place - 1]
            state.chSetA[place] = previous
            state.chSetA[place - 1] = distance
        }
        appendMatch(distance: distance + 1, length: length + 2, record: true, offset: offset)
    }

    private func longLZ(offset: Int) throws {
        state.numHuf = 0
        state.nlzb += 16
        if state.nlzb > 0xff {
            state.nlzb = 0x90
            state.nhfb >>= 1
        }
        let oldAvr2 = state.avrLn2
        var length: Int
        let field = try getBits()
        if state.avrLn2 >= 122 {
            length = try decodeNum(Self.tableL2, field: field)
        } else if state.avrLn2 >= 64 {
            length = try decodeNum(Self.tableL1, field: field)
        } else if field < 0x100 {
            length = field
            try addBits(16)
        } else {
            length = 0
            while (field << length) & 0x8000 == 0 {
                length += 1
                guard length <= 15 else { throw KaitoError.malformed("RAR4 long match length") }
            }
            try addBits(length + 1)
        }
        state.avrLn2 += length
        state.avrLn2 -= state.avrLn2 >> 5
        let distancePlace: Int
        if state.avrPlcB > 0x28ff {
            distancePlace = try decodeNum(Self.tableHf2)
        } else if state.avrPlcB > 0x6ff {
            distancePlace = try decodeNum(Self.tableHf1)
        } else {
            distancePlace = try decodeNum(Self.tableHf0)
        }
        state.avrPlcB += distancePlace
        state.avrPlcB -= state.avrPlcB >> 8
        let place = distancePlace & 0xff
        var packed = 0
        var newPlace = 0
        while true {
            packed = state.chSetB[place]
            newPlace = state.nToPlB[packed & 0xff]
            guard state.chSetB.indices.contains(newPlace) else {
                throw KaitoError.malformed(
                    "RAR4 distance position place=\(place) newPlace=\(newPlace) entry=\(packed)"
                )
            }
            state.nToPlB[packed & 0xff] += 1
            packed += 1
            guard packed & 0xff == 0 else { break }
            Self.corrHuff(&state.chSetB, &state.nToPlB)
        }
        state.chSetB[place] = state.chSetB[newPlace]
        state.chSetB[newPlace] = packed
        let distance = ((packed & 0xff00) | (try getBits() >> 8)) >> 1
        try addBits(7)
        let oldAvr3 = state.avrLn3
        if length != 1 && length != 4 {
            if length == 0, distance <= state.maxDist3 {
                state.avrLn3 += 1
                state.avrLn3 -= state.avrLn3 >> 8
            } else if state.avrLn3 > 0 {
                state.avrLn3 -= 1
            }
        }
        length += 3
        if distance >= state.maxDist3 { length += 1 }
        if distance <= 256 { length += 8 }
        if oldAvr3 > 0xb0 || (state.avrPlc >= 0x2a00 && oldAvr2 < 0x40) {
            state.maxDist3 = 0x7f00
        } else {
            state.maxDist3 = 0x2001
        }
        appendMatch(distance: distance, length: length, record: true, offset: offset)
    }

    private func appendMatch(distance: Int, length: Int, record: Bool, offset: Int) {
        if record {
            state.oldDistances[state.oldDistancePointer] = distance
            state.oldDistancePointer = (state.oldDistancePointer + 1) & 3
            state.lastDistance = distance
            state.lastLength = length
        }
        pendingDistance = distance
        pendingLength = length
        pendingZeroFill = distance <= 0 || distance > Self.windowSize ||
            (!state.firstWinDone && distance - offset > state.unpPtr)
    }

    private func copyMatch(into buffer: UnsafeMutableRawBufferPointer, offset: Int) -> Int {
        let available = min(pendingLength, buffer.count - offset)
        let output = buffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
        if pendingZeroFill {
            output.advanced(by: offset).update(repeating: 0, count: available)
        } else {
            copyLZMatchFillingBuffer(window: state.window.baseAddress!, windowMask: Self.windowMask,
                                     windowPosition: state.unpPtr, distance: pendingDistance, output: output,
                                     outputPosition: offset, count: available, outputLimit: buffer.count,
                                     block: SIMD16<UInt8>.self)
        }
        pendingLength -= available
        if pendingLength == 0 { pendingDistance = 0 }
        return available
    }

    private static func corrHuff(_ chars: inout UnsafeMutableBufferPointer<Int>,
                                 _ places: inout UnsafeMutableBufferPointer<Int>) {
        var index = 0
        for rank in stride(from: 7, through: 0, by: -1) {
            for _ in 0..<32 {
                chars[index] = (chars[index] & 0xff00) | rank
                index += 1
            }
        }
        places.baseAddress!.update(repeating: 0, count: places.count)
        for rank in stride(from: 6, through: 0, by: -1) {
            places[rank] = (7 - rank) * 32
        }
    }
}
