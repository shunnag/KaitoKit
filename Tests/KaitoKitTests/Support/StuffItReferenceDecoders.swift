import Foundation
@testable import KaitoKit

// 2026-12 の書き換え前の StuffIt decoder の写し。名前だけを変え、中身は変えない。
// StuffItCodecReferenceDifferentialTests が、現在の実装の出力・部分出力・誤りをこれと比べる。
// 入力の読み手と木（StuffItPackedInput・StuffItPrefixTree・StuffItXBitReader）は本体のものを使う。

// Clean-room format inputs: 指定レポート Ch.04 の method 2 と共通 bit 規則に基づく。
// XADMaster / The Unarchiver / stuffit-go 等の実装ソースは参照していない。
final class ReferenceStuffItLZW: Decompressor {
    private let input: StuffItPackedInput
    private let prefixes: UnsafeMutablePointer<Int>
    private let suffixes: UnsafeMutablePointer<UInt8>
    private let expansion: UnsafeMutablePointer<UInt8>
    private var pending = 0
    private var width = 9
    private var next = 257
    private var previous = -1
    private var codeCount = 0
    private var remaining: UInt64
    var isFinished: Bool { remaining == 0 }

    init(input: StuffItPackedInput, size: UInt64, limits: ReadLimits) throws {
        try Checked.size(16_384 * UInt64(MemoryLayout<Int>.stride + 2), limit: limits.maxDictionarySize)
        self.input = input; remaining = size
        prefixes = .allocate(capacity: 16_384); suffixes = .allocate(capacity: 16_384)
        expansion = .allocate(capacity: 16_384)
        prefixes.initialize(repeating: -1, count: 16_384)
        suffixes.initialize(repeating: 0, count: 16_384)
        for i in 0..<256 { suffixes[i] = UInt8(i) }
    }
    deinit { prefixes.deallocate(); suffixes.deallocate(); expansion.deallocate() }

    private func token() throws {
        var code: Int
        while true {
            code = try input.bits(width, lsb: true)
            codeCount = (codeCount + 1) & 7
            if code != 256 { break }
            if codeCount != 0 {
                for _ in codeCount..<8 { _ = try input.bits(width, lsb: true) }
            }
            width = 9; next = 257; previous = -1; codeCount = 0
        }
        if previous == -1 {
            guard code < 256 else { throw KaitoError.malformed("StuffIt LZW first code") }
            expansion[0] = UInt8(code); pending = 1; previous = code
            return
        }
        guard code <= next, code < 16_384 else { throw KaitoError.malformed("StuffIt LZW dictionary code") }
        let special = code == next
        var current = special ? previous : code
        pending = special ? 1 : 0
        // prefix は常に挿入位置より小さい。検査済みの辞書だけを辿り、展開領域も一語以内に収める。
        while current >= 256 {
            guard current > 256, current < next, pending < 16_383 else { throw KaitoError.malformed("StuffIt LZW prefix chain") }
            expansion[pending] = suffixes[current]; pending += 1
            let parent = prefixes[current]
            guard parent >= 0, parent < current else { throw KaitoError.malformed("StuffIt LZW prefix cycle") }
            current = parent
        }
        let first = UInt8(current)
        expansion[pending] = first; pending += 1
        if special { expansion[0] = first }
        if next < 16_384 {
            prefixes[next] = previous; suffixes[next] = first; next += 1
            if width < 14 && next == (1 << width) { width += 1 }
        }
        previous = code
    }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let count = Int(min(UInt64(buffer.count), remaining))
        guard count > 0, let base = buffer.baseAddress else { return 0 }
        let destination = base.assumingMemoryBound(to: UInt8.self)
        var written = 0
        while written < count {
            if pending == 0 {
                try token()
                guard UInt64(pending) <= remaining else { throw KaitoError.malformed("StuffIt LZW output length") }
            }
            let n = min(pending, count - written)
            for i in 0..<n { destination[written + i] = expansion[pending - i - 1] }
            pending -= n; written += n; remaining -= UInt64(n)
        }
        return written
    }
}

// 指定レポート Ch.04 の installer の木記述・不安定 partition・距離式に基づく。
final class ReferenceStuffItInstaller: Decompressor {
    private let input: StuffItPackedInput
    private let history: UnsafeMutablePointer<UInt8>
    private var literals: StuffItPrefixTree?
    private var distances: StuffItPrefixTree?
    private var blocks: Int
    private var blockRemaining: UInt64 = 0
    private var remaining: UInt64
    private var position = 0
    private var pending = 0
    private var copyDistance = 0
    static let maximumTreeDepth = 16
    var isFinished: Bool { remaining == 0 }

    init(input: StuffItPackedInput, size: UInt64, limits: ReadLimits) throws {
        // 主木・距離木・入れ子の meta 木が同時に生存する最大領域を計上する。
        let nodes = (308 + 75 + Self.maximumTreeDepth * 32) * 38 + 2 + Self.maximumTreeDepth
        try Checked.size(UInt64(262_144 + nodes * 3 * MemoryLayout<Int>.stride), limit: limits.maxDictionarySize)
        self.input = input; remaining = size
        blocks = try input.bits(16, lsb: true)
        history = .allocate(capacity: 262_144); history.initialize(repeating: 0, count: 262_144)
    }
    deinit { history.deallocate() }

    static func orderedSymbols(_ lengths: [Int]) -> [Int] {
        var symbols = Array(lengths.indices)
        var ranges: [(Int, Int)] = lengths.count > 1 ? [(0, lengths.count - 1)] : []
        while let (low, high) = ranges.popLast() {
            let pivot = lengths[symbols[low]]
            var left = low + 1, right = high
            while true {
                while left <= high && lengths[symbols[left]] < pivot { left += 1 }
                while right > low && lengths[symbols[right]] > pivot { right -= 1 }
                if left >= right { break }
                symbols.swapAt(left, right); left += 1; right -= 1
            }
            symbols.swapAt(low, right)
            if right - low > 1 { ranges.append((low, right - 1)) }
            if high - right > 1 { ranges.append((right + 1, high)) }
        }
        return symbols
    }

    private static func tree(_ count: Int, input: StuffItPackedInput, depth: Int = 0) throws -> StuffItPrefixTree {
        guard depth < maximumTreeDepth else { throw KaitoError.malformed("StuffIt installer meta depth") }
        let absent = try input.bits(1, lsb: true) != 0
        let width = try input.bits(2, lsb: true) + 2
        let bias = try input.bits(3, lsb: true) + 1
        let useMeta = try input.bits(2, lsb: true) & 1 != 0
        let meta = try useMeta ? tree(1 << width, input: input, depth: depth + 1) : nil
        func token() throws -> Int { try meta?.decode(input, lsb: true) ?? input.bits(width, lsb: true) }
        let maximum = (1 << width) - 1
        var lengths: [Int] = []
        lengths.reserveCapacity(count)
        while lengths.count < count {
            let value = try token()
            if value == maximum {
                guard let previous = lengths.last else { throw KaitoError.malformed("StuffIt installer initial repeat") }
                let run = try token() + 3
                guard run <= count - lengths.count else { throw KaitoError.malformed("StuffIt installer length run") }
                lengths.append(contentsOf: repeatElement(previous, count: run))
            } else { lengths.append(absent && value == maximum - 1 ? 0 : value + bias) }
        }
        input.alignToByte()
        let result = StuffItPrefixTree(capacity: count * 38 + 1)
        var code: UInt64 = 0, previousLength = 0
        for symbol in orderedSymbols(lengths) where lengths[symbol] > 0 {
            let length = lengths[symbol]
            code <<= length - previousLength
            try result.insert(symbol: symbol, code: code, length: length)
            code += 1; previousLength = length
        }
        return result
    }

    private func startBlock() throws {
        while blockRemaining == 0 {
            guard blocks > 0 else { throw KaitoError.truncated }
            input.alignToByte()
            _ = try input.bits(32, lsb: true)
            blockRemaining = UInt64(try input.bits(32, lsb: true)); blocks -= 1
            guard blockRemaining <= remaining else { throw KaitoError.malformed("StuffIt installer block extent") }
            // 前 block の表は破棄し、履歴だけを維持する。
            literals = nil; distances = nil
            literals = try Self.tree(308, input: input)
            distances = try Self.tree(75, input: input)
        }
    }

    private func value(_ symbol: Int, distance: Bool) throws -> Int {
        let threshold = distance ? 3 : 4
        var base = distance ? 1 : 4
        for i in 0..<symbol { base += 1 << (i < threshold ? 0 : (i - threshold) / 4) }
        let extra = symbol < threshold ? 0 : (symbol - threshold) / 4
        return try base + input.bits(extra, lsb: true)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let count = Int(min(UInt64(buffer.count), remaining))
        guard count > 0, let base = buffer.baseAddress else { return 0 }
        let destination = base.assumingMemoryBound(to: UInt8.self)
        for i in 0..<count {
            let byte: UInt8
            if pending == 0 {
                if blockRemaining == 0 { try startBlock() }
                guard let literals, let distances else { throw KaitoError.malformed("StuffIt installer missing trees") }
                let token = try literals.decode(input, lsb: true)
                if token < 256 { byte = UInt8(token) }
                else {
                    pending = try value(token - 256, distance: false)
                    copyDistance = try value(distances.decode(input, lsb: true), distance: true)
                    guard UInt64(pending) <= blockRemaining else { throw KaitoError.malformed("StuffIt installer match extent") }
                    byte = history[(position - copyDistance) & 262_143]; pending -= 1
                }
            } else { byte = history[(position - copyDistance) & 262_143]; pending -= 1 }
            destination[i] = byte; history[position] = byte; position = (position + 1) & 262_143
            remaining -= 1; blockRemaining -= 1
        }
        return count
    }
}

// 指定資料 Ch.07 §5・Ch.37 から独立に実装した 6 bit 距離個数の Deflate。
final class ReferenceStuffItXDeflate: Decompressor {
    private final class Huffman {
        let width: Int
        private let table: UnsafeMutablePointer<UInt32>
        init(_ lengths: [Int]) throws {
            width = lengths.max() ?? 0
            guard width <= 15, lengths.allSatisfy({ $0 >= 0 }) else { throw KaitoError.malformed("StuffIt X Deflate code length") }
            var counts = [Int](repeating: 0, count: 16), next = counts, available = 1, code = 0
            for length in lengths where length != 0 { counts[length] += 1 }
            for bits in 1...15 {
                available = available * 2 - counts[bits]
                guard available >= 0 else { throw KaitoError.malformed("StuffIt X Deflate oversubscribed tree") }
                code = (code + counts[bits - 1]) << 1; next[bits] = code
            }
            table = .allocate(capacity: 1 << width); table.initialize(repeating: 0, count: 1 << width)
            for (symbol, length) in lengths.enumerated() where length > 0 {
                var word = next[length], reversed = 0
                next[length] += 1
                for _ in 0..<length { reversed = (reversed << 1) | (word & 1); word >>= 1 }
                let value = UInt32((symbol << 5) | length)
                for i in stride(from: reversed, to: 1 << width, by: 1 << length) { table[i] = value }
            }
        }
        deinit { table.deallocate() }
        @inline(__always) func symbol(_ input: StuffItXBitReader) throws -> Int {
            let value = table[try input.peek(width)], length = Int(value & 31)
            guard length > 0 else { throw KaitoError.malformed("StuffIt X Deflate undefined code") }
            _ = try input.bits(length)
            return Int(value >> 5)
        }
    }
    private let input: StuffItXBitReader
    private let history: UnsafeMutablePointer<UInt8>
    private let mask: Int
    private var remaining: UInt64
    private let knownLength: Bool
    private var position: UInt64 = 0
    private var needHeader = true
    private var finalBlock = false
    private var stored = 0
    private var storedBlock = false
    private var pending = 0
    private var distance = 0
    private var literals: Huffman?
    private var distances: Huffman?
    private(set) var isFinished = false

    init(input: StuffItXBitReader, exponent: Int, size: UInt64?, limits: ReadLimits) throws {
        guard (10...25).contains(exponent) else { throw KaitoError.malformed("StuffIt X Deflate window exponent") }
        let capacity = 1 << exponent
        try Checked.size(UInt64(capacity), limit: limits.maxDictionarySize)
        self.input = input; remaining = size ?? limits.maxTotalUncompressedSize; knownLength = size != nil; mask = capacity - 1
        history = .allocate(capacity: capacity)
    }
    deinit { history.deallocate() }
    private func header() throws {
        finalBlock = try input.bits(1) != 0
        let type = try input.bits(2)
        needHeader = false; storedBlock = type == 0
        switch type {
        case 0:
            input.align()
            let count = try input.bits(16), complement = try input.bits(16)
            guard count ^ complement == 0xffff else { throw KaitoError.malformed("StuffIt X Deflate stored complement") }
            stored = Int(count)
            guard count <= remaining else { throw KaitoError.malformed("StuffIt X Deflate stored length") }
        case 1:
            literals = try Huffman((0..<288).map { $0 <= 143 ? 8 : ($0 <= 255 ? 9 : ($0 <= 279 ? 7 : 8)) })
            distances = try Huffman([Int](repeating: 5, count: 32))
        case 2:
            let nl = Int(try input.bits(5)) + 257, nd = Int(try input.bits(6)) + 1, nc = Int(try input.bits(4)) + 4
            guard nl <= 286, nd <= 50 else { throw KaitoError.malformed("StuffIt X Deflate alphabet count") }
            let order = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15]
            var lengths = [Int](repeating: 0, count: 19)
            for i in 0..<nc { lengths[order[i]] = Int(try input.bits(3)) }
            let tree = try Huffman(lengths)
            lengths = []; lengths.reserveCapacity(nl + nd)
            while lengths.count < nl + nd {
                let symbol = try tree.symbol(input)
                if symbol < 16 { lengths.append(symbol); continue }
                let value: Int, count: Int
                switch symbol {
                case 16:
                    guard let last = lengths.last else { throw KaitoError.malformed("StuffIt X Deflate missing repeat predecessor") }
                    value = last; count = Int(try input.bits(2)) + 3
                case 17: value = 0; count = Int(try input.bits(3)) + 3
                case 18: value = 0; count = Int(try input.bits(7)) + 11
                default: throw KaitoError.malformed("StuffIt X Deflate secondary symbol")
                }
                guard count <= nl + nd - lengths.count else { throw KaitoError.malformed("StuffIt X Deflate repeat overflow") }
                lengths.append(contentsOf: repeatElement(value, count: count))
            }
            guard lengths[256] > 0 else { throw KaitoError.malformed("StuffIt X Deflate missing end code") }
            literals = try Huffman(Array(lengths[..<nl])); distances = try Huffman(Array(lengths[nl...]))
        default: throw KaitoError.malformed("StuffIt X Deflate block type")
        }
    }
    private func endBlock() throws {
        if finalBlock {
            guard !knownLength || remaining == 0 else { throw KaitoError.truncated }
            input.align()
            guard input.isAtEnd else { throw KaitoError.malformed("StuffIt X Deflate trailing bytes") }
            isFinished = true
        } else { needHeader = true }
    }
    @inline(__always) private func emit(_ byte: UInt8, to output: UnsafeMutableBufferPointer<UInt8>, at index: Int) {
        history[Int(truncatingIfNeeded: position) & mask] = byte; output[index] = byte
        remaining -= 1; position += 1
    }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if isFinished || buffer.isEmpty { return 0 }
        let output = buffer.bindMemory(to: UInt8.self)
        var written = 0
        while written < buffer.count || remaining == 0 {
            if isFinished { break }
            if pending > 0 {
                while pending > 0 && written < buffer.count {
                    let byte = history[(Int(truncatingIfNeeded: position) - distance) & mask]
                    emit(byte, to: output, at: written); written += 1; pending -= 1
                }
                if pending > 0 { break }
                continue
            }
            if needHeader { try header() }
            if storedBlock {
                while stored > 0 && written < buffer.count {
                    emit(try input.byte(), to: output, at: written); written += 1; stored -= 1
                }
                if stored > 0 { break }
                try endBlock(); continue
            }
            guard let literals, let distances else { throw KaitoError.malformed("StuffIt X Deflate missing tree") }
            let symbol = try literals.symbol(input)
            if symbol == 256 { try endBlock(); continue }
            guard remaining > 0 else { throw KaitoError.malformed("StuffIt X Deflate excess output") }
            if symbol < 256 {
                emit(UInt8(symbol), to: output, at: written); written += 1; continue
            }
            guard symbol <= 285 else { throw KaitoError.malformed("StuffIt X Deflate reserved length") }
            if symbol <= 264 { pending = symbol - 254 }
            else if symbol == 285 { pending = 258 }
            else {
                let bases = [11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227]
                pending = bases[symbol - 265] + Int(try input.bits((symbol - 261) / 4))
            }
            guard UInt64(pending) <= remaining else { throw KaitoError.malformed("StuffIt X Deflate match length") }
            let d = try distances.symbol(input)
            guard d < 50 else { throw KaitoError.malformed("StuffIt X Deflate distance symbol") }
            if d < 4 { distance = d + 1 }
            else {
                let width = d / 2 - 1
                distance = 1 + ((2 + d % 2) << width) + Int(try input.bits(width))
            }
            guard distance <= mask + 1, UInt64(distance) <= position else { throw KaitoError.malformed("StuffIt X Deflate history distance") }
        }
        return written
    }
}
