// Swift adaptation of exav's MIT-licensed CAB Quantum decoder. See NOTICE.
private struct QuantumModel {
    var symbols: [Int]
    var cumulative: [Int]
    private var untilReorder = 4

    init(base: Int = 0, count: Int) {
        symbols = Array(base..<(base + count))
        cumulative = Array((0...count).reversed())
    }

    mutating func select(_ scaled: Int) -> (slot: Int, start: Int, end: Int) {
        cumulative.withUnsafeMutableBufferPointer { table in
            var slot = 0
            while table[slot + 1] > scaled {
                table[slot] &+= 8
                slot &+= 1
            }
            let end = table[slot]
            table[slot] &+= 8
            return (slot, table[slot + 1], end)
        }
    }

    mutating func rescale() {
        untilReorder -= 1
        if untilReorder > 0 {
            for index in symbols.indices.reversed() {
                cumulative[index] = max(cumulative[index] / 2, cumulative[index + 1] + 1)
            }
            return
        }
        untilReorder = 50
        var counts = symbols.indices.map { (cumulative[$0] - cumulative[$0 + 1] + 1) / 2 }
        // Equal-frequency ordering depends on each individual exchange.
        for index in counts.indices {
            for other in (index + 1)..<counts.count where counts[other] > counts[index] {
                counts.swapAt(index, other)
                symbols.swapAt(index, other)
            }
        }
        for index in symbols.indices.reversed() {
            cumulative[index] = cumulative[index + 1] + counts[index]
        }
    }
}

private struct QuantumFrame {
    let bytes: [UInt8]
    private var offset = 0
    private var low = 0
    private var high = 0xffff
    private var code = 0

    init(_ bytes: [UInt8]) throws {
        self.bytes = bytes
        code = try bits(16)
    }

    @inline(__always)
    mutating func bits(_ count: Int) throws -> Int {
        guard count > 0 else { return 0 }
        let index = offset >> 3
        if index <= bytes.count - 4 {
            let word = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: index, as: UInt32.self).bigEndian }
            let value = (word &<< (offset & 7)) &>> (32 - count)
            offset += count
            return Int(value)
        }
        // The arithmetic code reads ahead at the frame boundary; only bounded zero padding is valid.
        guard offset + count <= bytes.count * 8 + 64 else { throw KaitoError.truncated }
        var value = 0
        for _ in 0..<count {
            value <<= 1
            if offset / 8 < bytes.count {
                value |= Int((bytes[offset / 8] >> (7 - offset % 8)) & 1)
            }
            offset += 1
        }
        return value
    }

    mutating func symbol(_ model: inout QuantumModel) throws -> Int {
        guard low <= code, code <= high else { throw KaitoError.malformed("cab Quantum interval") }
        let width = high - low + 1
        let total = model.cumulative[0]
        let scaled = ((code - low + 1) * total - 1) / width
        let selected = model.select(scaled)
        let symbol = model.symbols[selected.slot]
        high = low + selected.end * width / total - 1
        low += selected.start * width / total
        if total + 8 > 3800 { model.rescale() }
        let common = UInt16(truncatingIfNeeded: low ^ high).leadingZeroBitCount
        if common > 0 {
            low = (low &<< common) & 0xffff
            high = (((high &+ 1) &<< common) &- 1) & 0xffff
            code = try ((code &<< common) & 0xffff) | bits(common)
        }
        let middle = min(15, UInt16(truncatingIfNeeded: (~low | high) << 1).leadingZeroBitCount)
        if middle > 0 {
            low = (low &<< middle) & 0x7fff
            high = ((((high &+ 1) &<< middle) &- 1) & 0x7fff) | 0x8000
            code = try (code & 0x8000) | ((code &<< middle) & 0x7fff) | bits(middle)
        }
        return symbol
    }
}

/// Models and LZ history persist across CFDATA records. Each record starts a new arithmetic interval.
final class QuantumDecoder {
    private struct Models {
        var selector = QuantumModel(count: 7)
        var literals = (0..<4).map { QuantumModel(base: 64 * $0, count: 64) }
        var lengths = QuantumModel(count: 27)
        var positions: [QuantumModel]
    }

    private var models: Models
    private var window: [UInt8]
    private let mask: Int
    private var cursor = 0

    private struct Slot {
        let base: Int
        let bits: Int

        static func table(count: Int, extraBits: (Int) -> Int) -> [Slot] {
            var base = 0
            return (0..<count).map { index in
                let bits = extraBits(index)
                defer { base += 1 << bits }
                return Slot(base: base, bits: bits)
            }
        }
    }
    private static let lengthSlots = Slot.table(count: 27) { $0 == 26 ? 0 : max(0, $0 - 2) >> 2 }
    private static let positionSlots = Slot.table(count: 42) { max(0, $0 - 2) >> 1 }

    init(windowBits: Int) throws {
        guard (10...21).contains(windowBits) else { throw KaitoError.malformed("cab Quantum window bits") }
        let slotCount = windowBits * 2
        models = Models(positions: [min(24, slotCount), min(36, slotCount), slotCount].map { QuantumModel(count: $0) })
        window = [UInt8](repeating: 0, count: 1 << windowBits)
        mask = window.count - 1
    }

    func decode(_ input: [UInt8], size: Int, into output: inout [UInt8]) throws {
        guard (0...32768).contains(size), size <= output.count else { throw KaitoError.malformed("cab Quantum frame size") }
        var frame = try QuantumFrame(input)
        guard size > 0 else { return }
        try window.withUnsafeMutableBufferPointer { history in
            try output.withUnsafeMutableBufferPointer { destination in
                try decode(
                    &frame, size: size, models: &models, history: history.baseAddress!, output: destination.baseAddress!
                )
            }
        }
    }

    private func decode(
        _ frame: inout QuantumFrame, size: Int, models: inout Models,
        history: UnsafeMutablePointer<UInt8>, output: UnsafeMutablePointer<UInt8>
    ) throws {
        var written = 0
        while written < size {
            let kind = try frame.symbol(&models.selector)
            if kind < 4 {
                let byte = UInt8(try frame.symbol(&models.literals[kind]))
                output[written] = byte
                written += 1
            } else {
                var length = kind - 1
                if kind == 6 {
                    let slot = Self.lengthSlots[try frame.symbol(&models.lengths)]
                    length = try 5 + slot.base + frame.bits(slot.bits)
                }
                let slot = Self.positionSlots[try frame.symbol(&models.positions[kind - 4])]
                let distance = try 1 + slot.base + frame.bits(slot.bits)
                guard length <= size - written else { throw KaitoError.malformed("cab Quantum match length") }
                copyLZMatch(
                    window: history, windowMask: mask, windowPosition: cursor,
                    distance: distance, output: output, outputPosition: written, count: length
                )
                written += length
            }
        }
        appendLZHistory(window: history, windowMask: mask, windowPosition: &cursor, output: output, count: size)
    }
}
