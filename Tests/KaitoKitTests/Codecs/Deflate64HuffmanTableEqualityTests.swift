import Foundation
@testable import KaitoKit
import XCTest

/// Deflate64 の Huffman 表が、木をたどって作る変更前の表と全 slot で一致することを確かめる。
///
/// 未割当ての slot が持つ bit 数（最初に欠ける枝の深さ）は、不正な符号と切断の区別に使われる。
final class Deflate64HuffmanTableEqualityTests: XCTestCase {
    /// 4 記号・長さ 0〜5 の全組合せ。空・不完全・過剰割当てを含み、主表を狭くして副表も作る。
    func testEverySmallLengthSetMatchesTheTrie() throws {
        var tally = Tally()
        for value in 0..<(6 * 6 * 6 * 6) {
            let lengths = [value % 6, value / 6 % 6, value / 36 % 6, value / 216].map { UInt8($0) }
            for primaryBits in 1...3 { try compare(lengths, primaryBits: primaryBits, tally: &tally) }
        }
        XCTAssertGreaterThan(tally.secondary, 500)
        XCTAssertGreaterThan(tally.incomplete, 500)
        XCTAssertGreaterThan(tally.oversubscribed, 500)
        XCTAssertEqual(tally.empty, 3)
    }

    func testRandomCompleteAndIncompleteSetsMatchTheTrie() throws {
        var random = Generator(state: 0x2026_1222_64)
        var tally = Tally()
        for turn in 0..<1_500 {
            let alphabet = [19, 30, 32, 257, 286, 288][random.int(6)]
            let maximum = alphabet == 19 ? 7 : 15
            let symbols = min(2 + random.int(alphabet - 1), alphabet)
            var lengths = completeLengths(symbols: symbols, alphabet: alphabet, maximum: maximum,
                                          skew: turn % 3 != 0, using: &random)
            switch turn % 5 {
            case 1: // 符号を抜く
                for _ in 0..<(1 + random.int(symbols)) { lengths[random.int(alphabet)] = 0 }
            case 2: // 符号を長くする
                for _ in 0..<(1 + random.int(4)) {
                    let symbol = random.int(alphabet)
                    if lengths[symbol] > 0 { lengths[symbol] = min(UInt8(maximum), lengths[symbol] + UInt8(random.int(6))) }
                }
            case 3: // 完全な符号へ一つ足す
                lengths[random.int(alphabet)] = UInt8(1 + random.int(maximum))
            default: break
            }
            for primaryBits in [7, 9] { try compare(lengths, primaryBits: primaryBits, tally: &tally) }
        }
        XCTAssertGreaterThan(tally.complete, 500)
        XCTAssertGreaterThan(tally.incomplete, 300)
        XCTAssertGreaterThan(tally.oversubscribed, 20)
        XCTAssertGreaterThan(tally.secondary, 500)
    }

    /// 少数の長い符号と、符号が一つだけの表。主表と副表の大部分が未割当てになる。
    func testSparseLongAndSingleCodeSetsMatchTheTrie() throws {
        var random = Generator(state: 0x2026_1222_65)
        var tally = Tally()
        for length in 1...15 {
            for alphabet in [1, 32, 286] {
                var lengths = [UInt8](repeating: 0, count: alphabet)
                lengths[random.int(alphabet)] = UInt8(length)
                for primaryBits in [1, 7, 9] { try compare(lengths, primaryBits: primaryBits, tally: &tally) }
            }
        }
        for _ in 0..<600 {
            var lengths = [UInt8](repeating: 0, count: 286)
            for _ in 0..<(1 + random.int(24)) { lengths[random.int(286)] = UInt8(5 + random.int(11)) }
            for primaryBits in [7, 9] { try compare(lengths, primaryBits: primaryBits, tally: &tally) }
        }
        XCTAssertEqual(tally.empty, 0)
        XCTAssertGreaterThan(tally.incomplete, 1_000)
    }

    /// 誤りは長さの上限、空、過剰割当ての順。長さの上限は並びの最初の違反で決まる。
    func testRejectedSetsReportTheSameErrors() throws {
        let cases: [([UInt8], KaitoError)] = [
            ([], .malformed("Deflate64 test alphabet is empty")),
            ([0, 0, 0], .malformed("Deflate64 test alphabet is empty")),
            ([16], .malformed("Deflate64 test code length exceeds 15 bits")),
            ([0, 0, 255], .malformed("Deflate64 test code length exceeds 15 bits")),
            ([1, 1, 1, 16], .malformed("Deflate64 test code length exceeds 15 bits")),
            ([1, 1, 1], .malformed("Deflate64 test alphabet is oversubscribed")),
            ([1, 1, 15], .malformed("Deflate64 test alphabet is oversubscribed")),
            ([1, 2, 2, 15], .malformed("Deflate64 test alphabet is oversubscribed"))
        ]
        for (lengths, expected) in cases {
            for primaryBits in [7, 9] {
                XCTAssertThrowsError(try Deflate64Decompressor.testingHuffmanTable(
                    lengths: lengths, alphabet: "test", primaryBits: primaryBits
                ), "\(lengths)") { XCTAssertEqual($0 as? KaitoError, expected, "\(lengths)") }
                XCTAssertThrowsError(try TrieHuffmanTable(lengths: lengths, alphabet: "test", primaryBits: primaryBits)) {
                    XCTAssertEqual($0 as? KaitoError, expected, "\(lengths)")
                }
            }
        }
    }

    // MARK: - 比較

    /// 生成した符号長が狙った種類を実際に含むことを確かめる件数。
    private struct Tally {
        var complete = 0, incomplete = 0, oversubscribed = 0, empty = 0, secondary = 0
    }

    private func compare(_ lengths: [UInt8], primaryBits: Int, tally: inout Tally,
                         file: StaticString = #filePath, line: UInt = #line) throws {
        // 2^-15 を単位とする符号の占有量。
        let space = lengths.reduce(0) { $0 + ($1 == 0 ? 0 : 1 << (15 - Int($1))) }
        let reference: TrieHuffmanTable
        do {
            reference = try TrieHuffmanTable(lengths: lengths, alphabet: "test", primaryBits: primaryBits)
        } catch {
            if space == 0 { tally.empty += 1 } else { tally.oversubscribed += 1 }
            XCTAssertThrowsError(try Deflate64Decompressor.testingHuffmanTable(
                lengths: lengths, alphabet: "test", primaryBits: primaryBits
            ), "\(lengths)", file: file, line: line) {
                XCTAssertEqual($0 as? KaitoError, error as? KaitoError, "\(lengths)", file: file, line: line)
            }
            return
        }
        if space == 1 << 15 { tally.complete += 1 } else { tally.incomplete += 1 }
        if reference.table.count > 1 << reference.primaryBits { tally.secondary += 1 }
        let actual = try Deflate64Decompressor.testingHuffmanTable(
            lengths: lengths, alphabet: "test", primaryBits: primaryBits
        )
        XCTAssertEqual(actual.primaryBits, reference.primaryBits, "\(lengths)", file: file, line: line)
        XCTAssertEqual(actual.primaryMask, reference.primaryMask, "\(lengths)", file: file, line: line)
        XCTAssertEqual(actual.maximumLength, reference.maximumLength, "\(lengths)", file: file, line: line)
        XCTAssertEqual(actual.slots, reference.table.map(\.storage), "\(lengths)", file: file, line: line)
    }

    /// 葉を分割していった完全な符号。`skew` なら深い葉を選びやすくし、長い符号を増やす。
    private func completeLengths(symbols: Int, alphabet: Int, maximum: Int, skew: Bool,
                                 using random: inout Generator) -> [UInt8] {
        var leaves = [0]
        while leaves.count < symbols {
            var index = random.int(leaves.count)
            if skew { for _ in 0..<2 { let other = random.int(leaves.count); if leaves[other] > leaves[index] { index = other } } }
            guard leaves[index] < maximum else { continue }
            leaves[index] += 1
            leaves.append(leaves[index])
        }
        var result = [UInt8](repeating: 0, count: alphabet)
        var free = Array(0..<alphabet)
        for leaf in leaves { result[free.remove(at: random.int(free.count))] = UInt8(leaf) }
        return result
    }

    private struct Generator {
        var state: UInt64
        mutating func int(_ upperBound: Int) -> Int {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Int(state % UInt64(upperBound))
        }
    }
}

// MARK: - 変更前の表の作り方

/// 符号長から木を作り、全 slot を木に沿って引く `Deflate64HuffmanDecoder` の initialiser。表の基準で、試験だけが使う。
private struct TrieHuffmanTable {
    private struct Node {
        var zeroChild: Int?
        var oneChild: Int?
        var symbol: Int?
    }

    // Nonnegative value: symbol; -1: invalid prefix; <= -2: secondary offset.
    struct Entry {
        let storage: UInt32

        init(value: Int32, bitCount: UInt8, lookupBits: UInt8) {
            storage = (UInt32(bitPattern: value) & 0x00ff_ffff)
                | UInt32(bitCount) << 24 | UInt32(lookupBits) << 28
        }
    }

    let table: [Entry]
    let primaryBits: Int
    let primaryMask: UInt64
    let maximumLength: Int

    init(lengths: [UInt8], alphabet: String, primaryBits: Int) throws {
        var counts = [Int](repeating: 0, count: 16)
        var maximumLength = 0
        for lengthByte in lengths {
            let length = Int(lengthByte)
            guard length <= 15 else {
                throw KaitoError.malformed(
                    "Deflate64 \(alphabet) code length exceeds 15 bits"
                )
            }
            if length > 0 {
                counts[length] += 1
                maximumLength = max(maximumLength, length)
            }
        }
        guard maximumLength > 0 else {
            throw KaitoError.malformed("Deflate64 \(alphabet) alphabet is empty")
        }

        // Kraft の不等式で過剩割り当てを確保前に拒否する。不完全木は RFC 1951 互換のため許す。
        var remainingCodes = 1
        for bitLength in 1...15 {
            remainingCodes *= 2
            guard counts[bitLength] <= remainingCodes else {
                throw KaitoError.malformed(
                    "Deflate64 \(alphabet) alphabet is oversubscribed"
                )
            }
            remainingCodes -= counts[bitLength]
        }

        var nextCode = [Int](repeating: 0, count: 16)
        var code = 0
        if maximumLength > 0 {
            for bitLength in 1...maximumLength {
                code = (code + counts[bitLength - 1]) << 1
                nextCode[bitLength] = code
            }
        }

        var nodes = [Node(zeroChild: nil, oneChild: nil, symbol: nil)]
        for (symbol, lengthByte) in lengths.enumerated() where lengthByte != 0 {
            let length = Int(lengthByte)
            let assignedCode = nextCode[length]
            nextCode[length] += 1
            var nodeIndex = 0

            for shift in stride(from: length - 1, through: 0, by: -1) {
                guard nodes[nodeIndex].symbol == nil else {
                    throw KaitoError.malformed(
                        "Deflate64 \(alphabet) alphabet has a prefix collision"
                    )
                }

                let bit = (assignedCode >> shift) & 1
                let existing = bit == 0
                    ? nodes[nodeIndex].zeroChild
                    : nodes[nodeIndex].oneChild
                if let existing {
                    nodeIndex = existing
                } else {
                    let childIndex = nodes.count
                    nodes.append(Node(zeroChild: nil, oneChild: nil, symbol: nil))
                    if bit == 0 {
                        nodes[nodeIndex].zeroChild = childIndex
                    } else {
                        nodes[nodeIndex].oneChild = childIndex
                    }
                    nodeIndex = childIndex
                }
            }

            guard nodes[nodeIndex].symbol == nil,
                  nodes[nodeIndex].zeroChild == nil,
                  nodes[nodeIndex].oneChild == nil else {
                throw KaitoError.malformed(
                    "Deflate64 \(alphabet) alphabet has duplicate codes"
                )
            }
            nodes[nodeIndex].symbol = symbol
        }

        // Keep the original canonical-tree validation above, including its error
        // messages and acceptance of incomplete alphabets. The tree is used only
        // to construct tables and is not retained by the streaming decoder.
        let rootBits = min(primaryBits, maximumLength)
        let invalid = Entry(value: -1, bitCount: 0, lookupBits: 0)
        var table = [Entry](repeating: invalid, count: 1 << rootBits)

        func lookup(node: Int, bits: Int, count: Int, depth: Int) -> (Entry, Int?) {
            var index = node
            for step in 0..<count {
                let bit = (bits >> step) & 1
                let child = bit == 0 ? nodes[index].zeroChild : nodes[index].oneChild
                guard let child else {
                    return (Entry(value: -1, bitCount: UInt8(depth + step + 1), lookupBits: 0), nil)
                }
                index = child
                if let symbol = nodes[index].symbol {
                    return (Entry(value: Int32(symbol), bitCount: UInt8(depth + step + 1), lookupBits: 0), nil)
                }
            }
            return (invalid, index)
        }

        func depthBelow(_ index: Int) -> Int {
            if nodes[index].symbol != nil { return 0 }
            return 1 + max(nodes[index].zeroChild.map(depthBelow) ?? 0,
                           nodes[index].oneChild.map(depthBelow) ?? 0)
        }

        for prefix in 0..<(1 << rootBits) {
            let (entry, node) = lookup(node: 0, bits: prefix, count: rootBits, depth: 0)
            guard let node else {
                table[prefix] = entry
                continue
            }
            let extraBits = depthBelow(node)
            let offset = table.count
            table[prefix] = Entry(value: -Int32(offset) - 2,
                                  bitCount: UInt8(rootBits), lookupBits: UInt8(extraBits))
            for suffix in 0..<(1 << extraBits) {
                table.append(lookup(node: node, bits: suffix, count: extraBits, depth: rootBits).0)
            }
        }
        self.table = table
        self.primaryBits = rootBits
        self.primaryMask = UInt64((1 << rootBits) - 1)
        self.maximumLength = maximumLength
    }
}
