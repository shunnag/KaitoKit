// Clean-room format inputs: 指定レポート Ch.04 の method 13、method13.json の固定表と meta code に基づく。
// 表の転記の出自は research/THIRD_PARTY_DATA.md に記載されている。
// XADMaster / The Unarchiver / stuffit-go 等の実装ソースは参照していない。
import Foundation

/// StuffIt method 13: 64 KiB 窓の LZ77。literal/length 木二本（直前が match かどうかで切り替える）と距離木の
/// canonical Huffman で、表は preset 5 種から選ぶか 37 記号の meta 符号で読む。
final class StuffItMethod13: Decompressor {
    private static let metaCapacity = 37 * 12 + 1
    private let input: StuffItPackedInput
    private let first: StuffItPrefixTree
    private let second: StuffItPrefixTree
    private let distance: StuffItPrefixTree
    private let history: UnsafeMutablePointer<UInt8>
    private var position = 0
    private var remaining: UInt64
    private var afterMatch = false
    private var pending = 0
    private var copyDistance = 0
    var isFinished: Bool { remaining == 0 }

    init(input: StuffItPackedInput, size: UInt64, limits: ReadLimits) throws {
        // 木の未使用枝も含め、構築時の最大領域を先に予算へ計上する。
        try Checked.size(2 * StuffItPrefixTree.budget(canonicalSymbols: 321) + StuffItPrefixTree.budget(canonicalSymbols: 17)
                         + StuffItPrefixTree.budget(capacity: Self.metaCapacity) + 65_536, limit: limits.maxDictionarySize)
        self.input = input; remaining = size
        let h = Int(try input.byte()), preset = h >> 4
        guard preset <= 5 else { throw KaitoError.malformed("StuffIt method 13 table selector") }
        if preset > 0 {
            first = try .canonical(StuffItTables.first[preset - 1])
            second = try .canonical(StuffItTables.second[preset - 1])
            distance = try .canonical(StuffItTables.distance[preset - 1])
        } else {
            let meta = StuffItPrefixTree(capacity: Self.metaCapacity)
            for symbol in 0..<37 {
                try meta.insert(symbol: symbol, code: UInt64(StuffItTables.metaCodes[symbol]),
                                length: StuffItTables.metaLengths[symbol], lowBitFirst: true)
            }
            first = try .canonical(Self.lengths(321, input: input, meta: meta))
            second = h & 8 != 0 ? first : try .canonical(Self.lengths(321, input: input, meta: meta))
            distance = try .canonical(Self.lengths((h & 7) + 10, input: input, meta: meta))
        }
        history = .allocate(capacity: 65_536); history.initialize(repeating: 0, count: 65_536)
    }
    deinit { history.deallocate() }

    private static func lengths(_ count: Int, input: StuffItPackedInput, meta: StuffItPrefixTree) throws -> [Int] {
        var result: [Int] = [], length = 0
        result.reserveCapacity(count)
        while result.count < count {
            let symbol = try meta.decode(input, lsb: true)
            var run = 1
            switch symbol {
            case 0...30: length = symbol + 1
            case 31: length = -1
            case 32: length += 1
            case 33: length -= 1
            case 34: run = 1 + (try input.bits(1, lsb: true))
            case 35: run = 3 + (try input.bits(3, lsb: true))
            case 36: run = 11 + (try input.bits(6, lsb: true))
            default: throw KaitoError.malformed("StuffIt method 13 meta symbol")
            }
            guard (-1...32).contains(length), run <= count - result.count else { throw KaitoError.malformed("StuffIt method 13 length run") }
            result.append(contentsOf: repeatElement(length, count: run))
        }
        return result
    }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let count = Int(min(UInt64(buffer.count), remaining))
        guard count > 0, let base = buffer.baseAddress else { return 0 }
        let destination = base.assumingMemoryBound(to: UInt8.self)
        let first = self.first.decoder, second = self.second.decoder, distance = self.distance.decoder
        var written = 0
        defer {
            appendLZHistory(window: history, windowMask: 65_535, windowPosition: &position,
                            output: destination, count: written)
        }
        while written < count {
            if pending == 0 {
                let symbol = try (afterMatch ? second : first).decode(input, lsb: true)
                if symbol < 256 {
                    let literal = UInt8(symbol)
                    destination[written] = literal
                    written += 1; remaining -= 1; afterMatch = false
                    continue
                }
                if symbol == 320 { throw KaitoError.truncated }
                pending = symbol <= 317 ? symbol - 253 : 65 + (try input.bits(symbol == 318 ? 10 : 15, lsb: true))
                let category = try distance.decode(input, lsb: true)
                copyDistance = category < 2 ? category + 1 : (1 << (category - 1)) + (try input.bits(category - 1, lsb: true)) + 1
                guard copyDistance <= 65_536, UInt64(pending) <= remaining else { throw KaitoError.malformed("StuffIt method 13 match extent") }
                afterMatch = true
            }
            let n = min(pending, count - written)
            copyLZMatch(window: history, windowMask: 65_535, windowPosition: position,
                        distance: copyDistance, output: destination, outputPosition: written, count: n)
            written += n; remaining -= UInt64(n); pending -= n
        }
        return written
    }
}
