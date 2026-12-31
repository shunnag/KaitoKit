// 指定レポート Ch.04 の installer の木記述・不安定 partition・距離式に基づく。
import Foundation

final class StuffItInstaller: Decompressor {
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
    private static let windowMask = 262_143
    private static func treeCapacity(_ symbols: Int) -> Int { symbols * 38 + 1 }
    var isFinished: Bool { remaining == 0 }

    init(input: StuffItPackedInput, size: UInt64, limits: ReadLimits) throws {
        // 主木・距離木・入れ子の meta 木が同時に生存する最大領域を計上する。
        let trees = StuffItPrefixTree.budget(capacity: Self.treeCapacity(308)) + StuffItPrefixTree.budget(capacity: Self.treeCapacity(75))
            + UInt64(Self.maximumTreeDepth) * StuffItPrefixTree.budget(capacity: Self.treeCapacity(32))
        try Checked.size(262_144 + trees, limit: limits.maxDictionarySize)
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
        let result = StuffItPrefixTree(capacity: treeCapacity(count))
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

    // 記号が表す最小値。それより前の記号が受け持つ範囲の大きさを順に足した値で、記号の数は木の大きさで決まる。
    static let lengthBases = bases(count: 308 - 256, first: 4, threshold: 4)
    static let distanceBases = bases(count: 75, first: 1, threshold: 3)
    private static func bases(count: Int, first: Int, threshold: Int) -> [Int] {
        var result = [first]
        for symbol in 0..<count - 1 { result.append(result[symbol] + 1 << extraBits(symbol, threshold: threshold)) }
        return result
    }
    @inline(__always) private static func extraBits(_ symbol: Int, threshold: Int) -> Int {
        symbol < threshold ? 0 : (symbol - threshold) / 4
    }

    private func value(_ symbol: Int, distance: Bool) throws -> Int {
        let base = distance ? Self.distanceBases[symbol] : Self.lengthBases[symbol]
        return try base + input.bits(Self.extraBits(symbol, threshold: distance ? 3 : 4), lsb: true)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let count = Int(min(UInt64(buffer.count), remaining))
        guard count > 0, let base = buffer.baseAddress else { return 0 }
        let destination = base.assumingMemoryBound(to: UInt8.self)
        var written = 0
        // 窓には read の終わりにまとめて書く。誤りで抜けるときも、それまでに出力した分だけを残す。
        defer {
            appendLZHistory(window: history, windowMask: Self.windowMask, windowPosition: &position,
                            output: destination, count: written)
        }
        while written < count {
            if pending == 0 {
                if blockRemaining == 0 { try startBlock() }
                guard let literals, let distances else { throw KaitoError.malformed("StuffIt installer missing trees") }
                let token = try literals.decode(input, lsb: true)
                if token < 256 {
                    destination[written] = UInt8(token)
                    written += 1; remaining -= 1; blockRemaining -= 1
                    continue
                }
                pending = try value(token - 256, distance: false)
                copyDistance = try value(distances.decode(input, lsb: true), distance: true)
                guard UInt64(pending) <= blockRemaining else { throw KaitoError.malformed("StuffIt installer match extent") }
            }
            let n = min(pending, count - written)
            // 距離の記号は窓より大きい値も表す。窓は一周で同じ位置に戻るので、窓の大きさ以下へ折り返しても同じ byte を指す。
            copyLZMatch(window: history, windowMask: Self.windowMask, windowPosition: position,
                        distance: ((copyDistance - 1) & Self.windowMask) + 1,
                        output: destination, outputPosition: written, count: n)
            written += n; pending -= n; remaining -= UInt64(n); blockRemaining -= UInt64(n)
        }
        return written
    }
}
