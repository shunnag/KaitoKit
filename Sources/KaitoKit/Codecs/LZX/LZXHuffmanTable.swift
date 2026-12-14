// Microsoft [MS-PATCH] v20160613 §2.4 の正準符号。外部の LZX 実装は参照していない。
final class LZXHuffmanTable {
    private let entries: UnsafeMutableBufferPointer<UInt16>
    private let firstLong: Int
    private let shortShift: Int
    private let longShift: Int
    private let longBase: Int
    let literalWidth: Int
    private let literalCount: Int

    deinit { entries.deallocate() }

    init(lengths: [Int], allowEmpty: Bool = false, xpress: Bool = false) throws {
        guard !lengths.isEmpty, lengths.count <= 656 else {
            throw KaitoError.malformed("cab LZX Huffman alphabet")
        }
        var counts = [Int](repeating: 0, count: 17)
        var longest = 1
        for length in lengths {
            guard (0...16).contains(length) else { throw KaitoError.malformed("cab LZX Huffman length") }
            counts[length] += 1
            longest = max(longest, length)
        }
        let width = min(longest, 10)
        var starts = [Int](repeating: 0, count: 17)
        var limit = 0
        for length in 1...longest {
            starts[length] = limit
            limit += counts[length] << (16 - length)
        }
        guard limit <= 65536 else {
            throw KaitoError.malformed(xpress ? "xpress Huffman table overflow" : "cab LZX oversubscribed Huffman tree")
        }
        guard limit == 65536 || (allowEmpty && limit == 0) else {
            throw KaitoError.malformed(xpress ? "xpress Huffman table incomplete" : "cab LZX incomplete Huffman tree")
        }
        let boundary = longest > width ? starts[width + 1] : 65536
        if counts[8] >= 192, starts[8] == 0 {
            literalWidth = 8
        } else if counts[7] >= 96, starts[7] == 0 {
            literalWidth = 7
        } else {
            literalWidth = 0
        }
        let groupWidth = literalWidth
        literalCount = groupWidth == 0 ? 0 : lengths.prefix(256).count { $0 == groupWidth }
        let shortCount = boundary >> (16 - width)
        let longCount = (65536 - boundary) >> (16 - longest)
        let table = UnsafeMutableBufferPointer<UInt16>.allocate(capacity: shortCount + longCount)
        let offset = shortCount - (boundary >> (16 - longest))
        if limit == 0 { table.initialize(repeating: 0) }
        for (symbol, length) in lengths.enumerated() where length > 0 {
            let shift = length <= width ? 16 - width : 16 - longest
            let start = (starts[length] >> shift) + (length <= width ? 0 : offset)
            let count = 1 << (16 - shift - length)
            let record = UInt16(length << 10 | symbol)
            table.baseAddress!.advanced(by: start).initialize(repeating: record, count: count)
            starts[length] += 1 << (16 - length)
        }
        entries = table
        firstLong = boundary
        shortShift = 16 - width
        longShift = 16 - longest
        longBase = offset
    }

    @inline(__always)
    func fourLiterals(_ head: Int) -> UInt32? {
        literalWidth == 8 ? fourLiterals(head, width: 8) : fourLiterals(head, width: 7)
    }

    @inline(__always)
    private func fourLiterals(_ head: Int, width: Int) -> UInt32? {
        let mask = (1 &<< width) &- 1
        let first = (head &>> (32 &- width)) & mask
        let second = (head &>> (32 &- 2 &* width)) & mask
        let third = (head &>> (32 &- 3 &* width)) & mask
        let fourth = (head &>> (32 &- 4 &* width)) & mask
        guard max(max(first, second), max(third, fourth)) < literalCount else { return nil }
        let shift = 16 &- shortShift &- width
        let low = UInt32(entries[first &<< shift]) & 255 | (UInt32(entries[second &<< shift]) & 255) << 8
        let high = UInt32(entries[third &<< shift]) & 255 | UInt32(entries[fourth &<< shift]) << 8
        return (low | (high << 16)).littleEndian
    }

    @inline(__always)
    func lookup(_ bits: UInt16) -> Int {
        let prefix = Int(bits)
        let index = prefix < firstLong ? prefix &>> shortShift : (prefix &>> longShift) &+ longBase
        return Int(entries[index])
    }

    @inline(__always)
    func decode(_ bits: inout LZXBitReader) throws -> Int {
        let record = lookup(UInt16(truncatingIfNeeded: try bits.peekPadded(16)))
        guard record != 0 else { throw KaitoError.malformed("cab LZX empty Huffman tree used") }
        try bits.consume(record >> 10)
        return record & 1023
    }
}
