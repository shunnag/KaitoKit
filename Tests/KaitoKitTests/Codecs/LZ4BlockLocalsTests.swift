import Foundation
@testable import KaitoKit
import XCTest

/// LZ4 block の復号が、throw した後も含めて変更前と同じ状態を buffer に残すことを確かめる。
///
/// 出力の byte と誤りだけでなく、使い回す buffer の outputCount・履歴・容量も、写しておいた変更前の
/// decoder と比べる。変更前からある入口だけを使うので、復号の実装を元に戻してもこの試験はそのまま通る。
final class LZ4BlockLocalsTests: XCTestCase {
    private static let maximumSize = 64

    // MARK: - throw する箇所ごとの状態

    /// 出力を書いた後の throw。書いた分だけが outputCount に残り、履歴は動かず、容量は要る分だけ広がる。
    func testEveryThrowAfterOutputKeepsWhatWasWritten() throws {
        for start in Start.allCases {
            for site in Self.throwSites {
                let label = "\(start), \(site.name)"
                let pair = try start.makePair()
                let before = State(pair.live, error: nil)
                let (live, frozen) = pair.decode(Self.prefix(history: before.history.count)
                                                    + site.bytes(before.history.count),
                                                 maximumSize: Self.maximumSize)
                let written = Self.prefixOutput(history: before.history) + site.written
                XCTAssertEqual(live, frozen, label)
                XCTAssertEqual(live.error, site.error, label)
                XCTAssertEqual(live.outputCount, written.count, label)
                XCTAssertEqual(live.output, written, label)
                XCTAssertEqual(live.history, before.history, label)
                XCTAssertEqual(live.capacity > before.capacity, start.mustGrow, label)

                // 残った出力を履歴にして、同じ buffer で次の block を復号できる。
                pair.each { $0.finishBlock(keepHistory: true) }
                let next = Self.prefix(history: before.history.count + written.count) + [0x80] + [UInt8](21...28)
                let (after, expected) = pair.decode(next, maximumSize: Self.maximumSize)
                XCTAssertEqual(after, expected, label)
                XCTAssertNil(after.error, label)
                XCTAssertEqual(after.history, before.history + written, label)
                XCTAssertEqual(after.output, Self.prefixOutput(history: after.history) + [UInt8](21...28), label)
            }
        }
    }

    /// 何も書かないうちの throw。前の block の outputCount が残っていても 0 になり、容量は変わらない。
    func testThrowBeforeAnyOutputClearsTheCount() throws {
        let blocks: [(bytes: [UInt8], error: KaitoError)] = [
            ([], .malformed("LZ4 block has no final literal sequence")),
            ([0xF0], .truncated),
            ([0xF0, 255], .limitExceeded("LZ4 block output")),
            ([0x50, 1, 2], .truncated),
            ([0x00, 1], .truncated),
            ([0x00, 0, 0], .malformed("LZ4 match distance")),
            ([0x00, 0xFF, 0xFF], .malformed("LZ4 match distance"))
        ]
        for start in Start.allCases {
            for block in blocks {
                let label = "\(start), \(block.bytes.prefix(4))"
                let pair = try start.makePair()
                let before = State(pair.live, error: nil)
                let (live, frozen) = pair.decode(block.bytes, maximumSize: Self.maximumSize)
                XCTAssertEqual(live, frozen, label)
                XCTAssertEqual(live.error, block.error, label)
                XCTAssertEqual(live.outputCount, 0, label)
                XCTAssertEqual(live.history, before.history, label)
                XCTAssertEqual(live.capacity, before.capacity, label)
            }
        }
    }

    /// 上限と履歴の長さの検査は復号を始める前にあり、前の block の出力をそのまま残す。
    func testBoundsErrorKeepsThePreviousOutput() throws {
        for start in Start.allCases {
            let pair = try start.makePair()
            let previous = [UInt8](31...50)
            let decoded = pair.decode(Self.literalBlock(previous), maximumSize: Self.maximumSize)
            XCTAssertEqual(decoded.live, decoded.frozen, "\(start)")
            XCTAssertNil(decoded.live.error, "\(start)")
            let (live, frozen) = pair.decode(Self.literalBlock([1]), maximumSize: -1)
            XCTAssertEqual(live, frozen, "\(start)")
            XCTAssertEqual(live.error, .malformed("LZ4 block bounds"), "\(start)")
            XCTAssertEqual(live.output, previous, "\(start)")
        }
        let cases: [(count: Int, error: KaitoError?)] = [(65_536, nil), (65_537, .malformed("LZ4 block bounds"))]
        for (count, error) in cases {
            let pair = Pair()
            let history = (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7) }
            pair.each { buffer in
                buffer.setHistory(history)
                [UInt8](1...3).withUnsafeBytes { buffer.store($0) }
            }
            let (live, frozen) = pair.decode(Self.literalBlock([4, 5]), maximumSize: Self.maximumSize)
            XCTAssertTrue(live == frozen, "history \(count)")
            XCTAssertEqual(live.error, error, "history \(count)")
            XCTAssertEqual(live.output, error == nil ? [4, 5] : [1, 2, 3], "history \(count)")
            XCTAssertTrue(live.history == history, "history \(count)")
        }
    }

    /// frame の decoder は、失敗した block の途中までの出力を次の read でも渡さず、同じ誤りを返し続ける。
    func testFrameDecoderDoesNotReturnTheOutputOfAFailedBlock() throws {
        for site in Self.throwSites where site.error != .limitExceeded("LZ4 block output") {
            let failing = Self.prefix(history: 0) + site.bytes(0)
            var stream: [UInt8] = [0x02, 0x21, 0x4C, 0x18]
            for block in [Self.literalBlock([1, 2, 3, 4, 5]), failing] {
                stream += Self.littleEndian(block.count) + [0, 0] + block
            }
            let decoder = try LZ4FrameDecompressor(source: DataByteSource(Data(stream)))
            var output = [UInt8](repeating: 0xA5, count: 32)
            XCTAssertEqual(try output.withUnsafeMutableBytes { try decoder.read(into: $0) }, 5, site.name)
            XCTAssertEqual(output, [1, 2, 3, 4, 5] + [UInt8](repeating: 0xA5, count: 27), site.name)
            for _ in 0..<3 {
                XCTAssertThrowsError(try output.withUnsafeMutableBytes { try decoder.read(into: $0) }, site.name) {
                    XCTAssertEqual($0 as? KaitoError, site.error, site.name)
                }
                XCTAssertEqual(output, [1, 2, 3, 4, 5] + [UInt8](repeating: 0xA5, count: 27), site.name)
                XCTAssertFalse(decoder.isFinished, site.name)
            }
        }
    }

    // MARK: - 乱数

    /// 履歴を引き継ぐ・捨てる・出力を取り出す・片付けずに続ける block の列で、二つの buffer が同じ状態を保つ。
    func testRandomBlockRunsKeepBothBuffersInTheSameState() throws {
        var random = Generator(state: 0x2026_1222_60)
        let fullHistory = noise(count: 65_536, using: &random)
        var succeeded = 0
        var partial: [String: Int] = [:]
        for turn in 0..<8_000 {
            let pair = Pair()
            if turn % 5 == 0 {
                let count = [random.int(2_000), random.int(2_000), 65_535, 65_536][random.int(4)]
                pair.each { $0.setHistory(Array(fullHistory.prefix(count))) }
            }
            for _ in 0..<(1 + random.int(4)) {
                var bytes = randomBlock(using: &random, history: pair.live.historyCount)
                switch random.int(4) {
                case 0 where !bytes.isEmpty:
                    for _ in 0..<(1 + random.int(3)) { bytes[random.int(bytes.count)] = UInt8(random.int(256)) }
                case 1: bytes.removeLast(random.int(bytes.count + 1))
                default: break
                }
                let maximum = [-1, 0, 5, 100, 4_096, 65_536, 1 << 22][random.int(7)]
                let (live, frozen) = pair.decode(bytes, maximumSize: maximum)
                guard live == frozen else {
                    return XCTFail("turn \(turn): \(live.summary), expected \(frozen.summary)")
                }
                if let error = live.error {
                    if live.outputCount > 0 { partial["\(error)", default: 0] += 1 }
                } else {
                    succeeded += 1
                }
                switch random.int(6) {
                case 0: pair.each { $0.reset() }
                case 1: pair.each { $0.finishBlock(keepHistory: false) }
                case 2 where pair.live.historyCount == 0:
                    XCTAssertEqual(pair.live.takeOutput(), pair.frozen.takeOutput(), "turn \(turn)")
                case 3: break
                default: pair.each { $0.finishBlock(keepHistory: true) }
                }
            }
        }
        // 空回りしていないこと。出力が残る誤りは、切断・上限・距離・末尾の条件・末尾の literal が無い・復号前の検査の 6 種。
        XCTAssertGreaterThan(succeeded, 1_000)
        XCTAssertEqual(partial.count, 6, "\(partial)")
        XCTAssertTrue(partial.values.allSatisfy { $0 >= 50 }, "\(partial)")
    }

    // MARK: - block の組立て

    private struct ThrowSite {
        let name: String
        let error: KaitoError
        /// 前置きの後に続ける byte。履歴の長さで決まる距離があるので、それを受け取る。
        let bytes: @Sendable (_ history: Int) -> [UInt8]
        /// 前置きの後、throw までに書かれる出力。
        let written: [UInt8]
    }

    /// `LZ4BlockDecoder.decode` が復号の途中で throw する箇所。上限は `maximumSize`、前置きの出力は 7 byte。
    private static let throwSites: [ThrowSite] = [
        ThrowSite(name: "literal length is cut", error: .truncated, bytes: { _ in [0xF0] }, written: []),
        ThrowSite(name: "literal length exceeds the limit", error: .limitExceeded("LZ4 block output"),
                  bytes: { _ in [0xF0, 255] }, written: []),
        ThrowSite(name: "literals are cut", error: .truncated, bytes: { _ in [0x50, 9, 9, 9, 9] }, written: []),
        // 60 <= 64 なので長さは読めるが、残りの 57 byte に入らない。
        ThrowSite(name: "literals exceed the limit", error: .limitExceeded("LZ4 block output"),
                  bytes: { _ in [0xF0, 45] + [UInt8](repeating: 9, count: 60) }, written: []),
        ThrowSite(name: "fewer than five final literals", error: .malformed("LZ4 block end conditions"),
                  bytes: { _ in [0x40, 9, 8, 7, 6] }, written: [9, 8, 7, 6]),
        ThrowSite(name: "last match is too close to the end", error: .malformed("LZ4 block end conditions"),
                  bytes: { _ in [0x70, 9, 8, 7, 6, 5, 4, 3] }, written: [9, 8, 7, 6, 5, 4, 3]),
        ThrowSite(name: "distance is cut", error: .truncated, bytes: { _ in [0x10, 9, 1] }, written: [9]),
        ThrowSite(name: "distance is zero", error: .malformed("LZ4 match distance"),
                  bytes: { _ in [0x10, 9, 0, 0] }, written: [9]),
        ThrowSite(name: "distance passes the history", error: .malformed("LZ4 match distance"),
                  bytes: { [0x10, 9] + LZ4BlockLocalsTests.littleEndian($0 + 7 + 1 + 1) }, written: [9]),
        ThrowSite(name: "match length is cut", error: .truncated, bytes: { _ in [0x1F, 9, 1, 0] }, written: [9]),
        ThrowSite(name: "match length exceeds the limit", error: .limitExceeded("LZ4 block output"),
                  bytes: { _ in [0x1F, 9, 1, 0, 255] }, written: [9]),
        // 60 <= 64 なので長さは読めるが、残りの 56 byte に入らない。
        ThrowSite(name: "match exceeds the limit", error: .limitExceeded("LZ4 block output"),
                  bytes: { _ in [0x1F, 9, 1, 0, 41] }, written: [9]),
        ThrowSite(name: "block ends after a match", error: .malformed("LZ4 block has no final literal sequence"),
                  bytes: { _ in [0x10, 9, 1, 0] }, written: [9, 9, 9, 9, 9])
    ]

    /// literal 3 byte と、履歴の先頭から始まる 4 byte の一致。
    private static func prefix(history: Int) -> [UInt8] {
        [0x30, 11, 12, 13] + littleEndian(history + 3)
    }

    private static func prefixOutput(history: [UInt8]) -> [UInt8] {
        let reach = history + [11, 12, 13]
        return [11, 12, 13] + (0..<4).map { reach[$0 % reach.count] }
    }

    fileprivate static func literalBlock(_ literals: [UInt8]) -> [UInt8] {
        [UInt8(min(literals.count, 15) << 4)] + extraLength(literals.count - 15) + literals
    }

    private static func littleEndian(_ value: Int) -> [UInt8] {
        [UInt8(value & 255), UInt8(value >> 8)]
    }

    /// 4 bit に収まらない長さの続き。`rest` が負なら続きは無い。
    private static func extraLength(_ rest: Int) -> [UInt8] {
        rest < 0 ? [] : [UInt8](repeating: 255, count: rest / 255) + [UInt8(rest % 255)]
    }

    private func randomBlock(using random: inout Generator, history: Int) -> [UInt8] {
        var block: [UInt8] = []
        var produced = 0
        for _ in 0..<random.int(14) {
            let literals = [0, 1, 3, 14, 15, 16, 17, 40, 300][random.int(9)]
            let match = [4, 5, 8, 18, 19, 20, 33, 64, 700, 9_000][random.int(10)]
            let reach = history + produced + literals
            guard reach > 0 else { continue }
            let distances = [1, 2, 3, 7, 8, 9, 15, 16, 31, reach, reach - 1, 1 + random.int(reach)]
            let distance = min(65_535, max(1, distances[random.int(distances.count)]))
            block.append(UInt8(min(literals, 15) << 4 | min(match - 4, 15)))
            block += Self.extraLength(literals - 15) + noise(count: literals, using: &random)
            block += Self.littleEndian(distance) + Self.extraLength(match - 4 - 15)
            produced += literals + match
        }
        // ときどき一致で終わらせる。
        if random.int(8) == 0 { return block }
        return block + Self.literalBlock(noise(count: [5, 12, 13, 15, 40][random.int(5)], using: &random))
    }

    private func noise(count: Int, using random: inout Generator) -> [UInt8] {
        (0..<count).map { _ in UInt8(random.int(256)) }
    }

    private struct Generator {
        var state: UInt64
        mutating func int(_ upper: Int) -> Int {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Int(state % UInt64(upper))
        }
    }
}

// MARK: - 二つの buffer

private protocol LZ4BlockBufferState: AnyObject {
    var capacity: Int { get }
    var historyCount: Int { get }
    var outputCount: Int { get }
    var outputAddress: UnsafeMutableRawPointer { get }
    func setHistory(_ history: [UInt8])
    func finishBlock(keepHistory: Bool)
    func reset()
    func store(_ input: UnsafeRawBufferPointer)
    func withOutputBytes<T>(_ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T
}

extension LZ4BlockBuffer: LZ4BlockBufferState {}

private struct State: Equatable {
    let error: KaitoError?
    let outputCount: Int
    let capacity: Int
    let output: [UInt8]
    let history: [UInt8]

    var summary: String {
        "\(error.map { "\($0)" } ?? "ok") output \(outputCount) history \(history.count) capacity \(capacity)"
    }

    init(_ buffer: any LZ4BlockBufferState, error: KaitoError?) {
        self.error = error
        outputCount = buffer.outputCount
        capacity = buffer.capacity
        output = buffer.withOutputBytes { Array($0) }
        // 履歴は出力の直前に置かれる。一度も確保していない buffer には番地が無い。
        history = buffer.historyCount == 0 ? [] : Array(UnsafeRawBufferPointer(
            start: buffer.outputAddress.advanced(by: -buffer.historyCount), count: buffer.historyCount))
    }
}

private struct Pair {
    let live = LZ4BlockBuffer()
    let frozen = FrozenLZ4BlockBuffer()

    func each(_ body: (any LZ4BlockBufferState) -> Void) {
        body(live)
        body(frozen)
    }

    func decode(_ block: [UInt8], maximumSize: Int) -> (live: State, frozen: State) {
        func run(_ buffer: any LZ4BlockBufferState, _ decode: (UnsafeRawBufferPointer) throws -> Void) -> State {
            do {
                try block.withUnsafeBytes(decode)
                return State(buffer, error: nil)
            } catch {
                XCTAssertTrue(error is KaitoError, "\(error)")
                return State(buffer, error: error as? KaitoError)
            }
        }
        return (run(live) { try LZ4BlockDecoder.decode($0, into: live, maximumSize: maximumSize) },
                run(frozen) { try FrozenLZ4BlockDecoder.decode($0, into: frozen, maximumSize: maximumSize) })
    }
}

/// 復号を始めるときの buffer。
private enum Start: CaseIterable {
    /// 一度も確保していない。
    case unallocated
    /// 履歴だけで容量が尽きていて、最初の出力で広がる。
    case tightHistory
    /// 履歴があり、前の block で広げた容量が余っている。
    case spareHistory
    /// 履歴は無く、容量が余っている。
    case spareWithoutHistory
    /// 履歴と容量に加え、前の block の outputCount が残っている。
    case unfinishedBlock

    var mustGrow: Bool { self == .unallocated || self == .tightHistory }

    func makePair() throws -> Pair {
        let pair = Pair()
        switch self {
        case .unallocated:
            break
        case .tightHistory:
            pair.each { $0.setHistory([UInt8](101...140)) }
        case .spareHistory, .spareWithoutHistory, .unfinishedBlock:
            try decode([UInt8](repeating: 200, count: 5_000), into: pair)
            pair.each { $0.finishBlock(keepHistory: false) }
            if self == .spareWithoutHistory { break }
            try decode([UInt8](101...140), into: pair)
            pair.each { $0.finishBlock(keepHistory: true) }
            if self == .unfinishedBlock { try decode([UInt8](151...175), into: pair) }
        }
        XCTAssertEqual(State(pair.live, error: nil), State(pair.frozen, error: nil), "\(self)")
        XCTAssertEqual(pair.live.historyCount, self == .unallocated || self == .spareWithoutHistory ? 0 : 40)
        XCTAssertEqual(pair.live.outputCount, self == .unfinishedBlock ? 25 : 0)
        return pair
    }

    private func decode(_ literals: [UInt8], into pair: Pair) throws {
        let (live, _) = pair.decode(LZ4BlockLocalsTests.literalBlock(literals), maximumSize: literals.count)
        if let error = live.error { throw error }
    }
}

// MARK: - 変更前の decoder

// 68d9eb1 の LZ4BlockDecoder と LZ4BlockBuffer の写し。配列を受け取る decode だけを省いた。
private enum FrozenLZ4BlockDecoder {
    static func decode(_ input: UnsafeRawBufferPointer, into buffer: FrozenLZ4BlockBuffer,
                       maximumSize: Int) throws {
        guard maximumSize >= 0, buffer.historyCount <= 65_536 else {
            throw KaitoError.malformed("LZ4 block bounds")
        }
        var cursor = 0
        buffer.outputCount = 0
        var lastMatchStart: Int?

        func length(_ nibble: Int, minimum: Int = 0) throws -> Int {
            var result = nibble + minimum
            if nibble == 15 {
                while true {
                    guard cursor < input.count else { throw KaitoError.truncated }
                    let extra = Int(input[cursor])
                    cursor += 1
                    guard result <= maximumSize, extra <= maximumSize - result else {
                        throw KaitoError.limitExceeded("LZ4 block output")
                    }
                    result += extra
                    if extra != 255 { break }
                }
            }
            return result
        }

        while cursor < input.count {
            let token = input[cursor]
            cursor += 1
            let literals = try length(Int(token >> 4))
            guard literals <= input.count - cursor else { throw KaitoError.truncated }
            guard literals <= maximumSize - buffer.outputCount else {
                throw KaitoError.limitExceeded("LZ4 block output")
            }
            if literals > 0 {
                buffer.reserveOutput(buffer.outputCount + literals)
                let target = buffer.outputAddress.advanced(by: buffer.outputCount)
                // Unlike Zstd's padded literal storage, encoded LZ4 has no input
                // slack. Use its copy16 pattern only for complete chunks.
                let source = input.baseAddress!.advanced(by: cursor)
                var position = 0
                while literals - position >= 16 {
                    copy16(from: source.advanced(by: position), to: target.advanced(by: position))
                    position += 16
                }
                target.advanced(by: position).copyMemory(from: source.advanced(by: position),
                                                       byteCount: literals - position)
            }
            buffer.outputCount += literals
            cursor += literals
            if cursor == input.count {
                if let lastMatchStart {
                    guard literals >= 5, buffer.outputCount - lastMatchStart >= 12 else {
                        throw KaitoError.malformed("LZ4 block end conditions")
                    }
                }
                return
            }
            guard input.count - cursor >= 2 else { throw KaitoError.truncated }
            let distance = Int(input[cursor]) | Int(input[cursor + 1]) << 8
            cursor += 2
            guard distance > 0, distance <= buffer.historyCount + buffer.outputCount else {
                throw KaitoError.malformed("LZ4 match distance")
            }
            let count = try length(Int(token & 15), minimum: 4)
            guard count <= maximumSize - buffer.outputCount else {
                throw KaitoError.limitExceeded("LZ4 block output")
            }
            lastMatchStart = buffer.outputCount
            buffer.reserveOutput(buffer.outputCount + count)
            copyMatch(output: buffer.outputAddress.advanced(by: buffer.outputCount),
                      length: count, offset: distance)
            buffer.outputCount += count
        }
        throw KaitoError.malformed("LZ4 block has no final literal sequence")
    }

    // Same wide-copy and period-expansion technique as the private Zstd helpers.
    // All match reads precede the current write; overcopy stays in 32-byte slack.
    @inline(__always)
    private static func copy16(from source: UnsafeRawPointer, to target: UnsafeMutableRawPointer) {
        target.storeBytes(of: source.loadUnaligned(as: UInt64.self), as: UInt64.self)
        target.storeBytes(of: source.loadUnaligned(fromByteOffset: 8, as: UInt64.self),
                          toByteOffset: 8, as: UInt64.self)
    }

    @inline(__always)
    private static func copyMatch(output: UnsafeMutableRawPointer, length: Int, offset: Int) {
        var position = 0
        if offset >= 16 {
            repeat {
                copy16(from: output.advanced(by: position - offset), to: output.advanced(by: position))
                position += 16
            } while position < length
            return
        }
        var distance = offset
        if offset < 8 {
            let prefix = min(8, length)
            while position < prefix {
                output.storeBytes(of: output.load(fromByteOffset: position - offset, as: UInt8.self),
                                  toByteOffset: position, as: UInt8.self)
                position += 1
            }
            distance = offset * ((8 + offset - 1) / offset)
        }
        while position < length {
            output.storeBytes(of: output.loadUnaligned(fromByteOffset: position - distance, as: UInt64.self),
                              toByteOffset: position, as: UInt64.self)
            position += 8
        }
    }
}

// Reused across blocks: [retained history | decoded output | 32-byte slack].
// Grow only after validation, so tiny malformed blocks cannot allocate block max.
private final class FrozenLZ4BlockBuffer: LZ4BlockBufferState {
    private var storage: UnsafeMutableRawPointer?
    private(set) var capacity = 0
    private(set) var historyCount = 0
    var outputCount = 0

    deinit { storage?.deallocate() }

    var outputAddress: UnsafeMutableRawPointer { storage!.advanced(by: historyCount) }

    func reserveOutput(_ count: Int) {
        let needed = historyCount + count + 32
        guard needed > capacity else { return }
        let nextCapacity = max(needed, capacity <= Int.max / 2 ? capacity * 2 : needed)
        let next = UnsafeMutableRawPointer.allocate(byteCount: nextCapacity, alignment: 16)
        if let storage {
            next.copyMemory(from: storage, byteCount: historyCount + outputCount)
            storage.deallocate()
        }
        storage = next
        capacity = nextCapacity
    }

    func setHistory(_ history: [UInt8]) {
        historyCount = 0
        outputCount = 0
        reserveOutput(history.count)
        history.withUnsafeBytes { bytes in
            if !bytes.isEmpty { storage!.copyMemory(from: bytes.baseAddress!, byteCount: bytes.count) }
        }
        historyCount = history.count
    }

    func finishBlock(keepHistory: Bool) {
        let retained = keepHistory ? min(65_536, historyCount + outputCount) : 0
        if retained > 0 {
            memmove(storage!, storage!.advanced(by: historyCount + outputCount - retained), retained)
        }
        historyCount = retained
        outputCount = 0
    }

    func reset() { historyCount = 0; outputCount = 0 }

    func store(_ input: UnsafeRawBufferPointer) {
        reserveOutput(input.count)
        if !input.isEmpty { outputAddress.copyMemory(from: input.baseAddress!, byteCount: input.count) }
        outputCount = input.count
    }

    func withOutputBytes<T>(_ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
        try body(UnsafeRawBufferPointer(start: storage.map { $0.advanced(by: historyCount) }, count: outputCount))
    }

    func takeOutput() -> Data {
        precondition(historyCount == 0)
        guard let storage else { return Data() }
        let result = Data(bytesNoCopy: storage, count: outputCount,
                          deallocator: .custom { pointer, _ in pointer.deallocate() })
        self.storage = nil
        capacity = 0
        outputCount = 0
        return result
    }
}