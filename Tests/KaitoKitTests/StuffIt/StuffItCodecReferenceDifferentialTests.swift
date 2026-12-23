// StuffIt の method 2・14 と StuffIt X Deflate を、書き換え前の実装の写し（StuffItReferenceDecoders.swift）と比べる。
// 比べるのは read 一回ごとの byte 数、誤り、buffer の全内容、isFinished で、誤りまでに書いた部分出力も含む。
import Darwin
import Foundation
@testable import KaitoKit
import Synchronization
import XCTest

final class StuffItCodecReferenceDifferentialTests: XCTestCase {
    // MARK: - 比較

    private enum Codec: CaseIterable {
        case lzw, installer, deflate

        /// X Deflate だけは長さの宣言が無い stream を受理する。
        func make(reference: Bool, source: any ByteSource, size: UInt64?) throws -> any Decompressor {
            let limits = ReadLimits()
            if self == .deflate {
                guard reference else { return try StuffItXCodec.make(method: 3, source: source, size: size, limits: limits) }
                let input = try StuffItXBitReader(source: source)
                return try ReferenceStuffItXDeflate(input: input, exponent: Int(input.byte()), size: size, limits: limits)
            }
            let size = try XCTUnwrap(size)
            guard reference else {
                return try StuffItCodec.make(method: self == .lzw ? 2 : 14, source: source, offset: 0,
                                             stored: source.length, size: size, limits: limits)
            }
            let input = try StuffItPackedInput(source: source, offset: 0, size: source.length)
            if self == .lzw { return try ReferenceStuffItLZW(input: input, size: size, limits: limits) }
            return try ReferenceStuffItInstaller(input: input, size: size, limits: limits)
        }
    }

    /// 一回の read を maximum byte までに制限し、failure 以降は読み出しの誤りにする入力。
    private final class PartialSource: ByteSource {
        private let base: DataByteSource
        private let maximum: Int
        private let failure: Int
        init(_ data: Data, maximum: Int, failure: Int) {
            base = DataByteSource(data); self.maximum = maximum; self.failure = failure
        }
        var length: UInt64 { base.length }
        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            guard offset < UInt64(failure) else { throw KaitoError.io(5) }
            let count = min(buffer.count, maximum, failure - Int(offset))
            return try base.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer.prefix(count)), at: offset)
        }
    }

    private struct Outcome {
        var produced = 0
        var error: String?
        var isFinished = false
    }

    /// 二つの decoder を同じ大きさの read で並べて進める。resumedReads は、最初の誤りの後も続ける read の回数。
    /// 誤りの後の状態は型の契約の外だが、窓と残りの match が変わっていないことをここで見る。
    @discardableResult
    private func compare(_ codec: Codec, _ bytes: Data, size: Int?, chunks: [Int], sourceChunk: Int = .max,
                         failure: Int = .max, resumedReads: Int = 0, _ name: @autoclosure () -> String,
                         file: StaticString = #filePath, line: UInt = #line) throws -> Outcome {
        let source = PartialSource(bytes, maximum: sourceChunk, failure: failure), size = size.map { UInt64($0) }
        let expected: any Decompressor
        do { expected = try codec.make(reference: true, source: source, size: size) } catch {
            let wanted = String(reflecting: error)
            XCTAssertThrowsError(try codec.make(reference: false, source: source, size: size), name(), file: file, line: line) {
                XCTAssertEqual(String(reflecting: $0), wanted, name(), file: file, line: line)
            }
            return Outcome(error: wanted)
        }
        let actual = try codec.make(reference: false, source: source, size: size)
        let capacity = try XCTUnwrap(chunks.max())
        let first = UnsafeMutableRawBufferPointer.allocate(byteCount: capacity, alignment: 16)
        let second = UnsafeMutableRawBufferPointer.allocate(byteCount: capacity, alignment: 16)
        defer { first.deallocate(); second.deallocate() }
        func step(_ decoder: any Decompressor, _ buffer: UnsafeMutableRawBufferPointer) -> (Int, String?) {
            memset(buffer.baseAddress!, 0xA5, buffer.count)
            do { return (try decoder.read(into: buffer), nil) } catch { return (-1, String(reflecting: error)) }
        }
        var outcome = Outcome(), turn = 0, resumed = 0
        while true {
            let count = chunks[turn % chunks.count]
            turn += 1
            let left = UnsafeMutableRawBufferPointer(rebasing: first[..<count])
            let right = UnsafeMutableRawBufferPointer(rebasing: second[..<count])
            let wanted = step(expected, left), got = step(actual, right)
            outcome.isFinished = expected.isFinished
            guard wanted == got, expected.isFinished == actual.isFinished,
                  memcmp(left.baseAddress!, right.baseAddress!, count) == 0 else {
                XCTFail("\(name()): read \(turn) (\(count) byte) at \(outcome.produced): \(got) != \(wanted)", file: file, line: line)
                return outcome
            }
            outcome.error = outcome.error ?? wanted.1
            outcome.produced += max(0, wanted.0)
            if outcome.error != nil {
                if resumed == resumedReads { return outcome }
                resumed += 1
            } else if wanted.0 == 0 { return outcome }
        }
    }

    private func assertDecodes(_ codec: Codec, _ stream: (bytes: Data, size: Int), chunks: [Int], sourceChunk: Int = .max,
                               _ name: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let outcome = try compare(codec, stream.bytes, size: stream.size, chunks: chunks, sourceChunk: sourceChunk,
                                  "\(name) chunks=\(chunks)", file: file, line: line)
        XCTAssertNil(outcome.error, name, file: file, line: line)
        XCTAssertEqual(outcome.produced, stream.size, name, file: file, line: line)
        XCTAssertTrue(outcome.isFinished, name, file: file, line: line)
    }

    // MARK: - stream の組み立て

    /// 下位 bit から詰める書き手。code は上位 bit から書く。
    private struct BitWriter {
        private(set) var bytes: [UInt8] = []
        private var reservoir: UInt64 = 0
        private var count = 0
        mutating func bits(_ value: Int, _ width: Int) {
            reservoir |= (UInt64(truncatingIfNeeded: value) & ((UInt64(1) << width) - 1)) << count; count += width
            while count >= 8 { bytes.append(UInt8(truncatingIfNeeded: reservoir)); reservoir >>= 8; count -= 8 }
        }
        mutating func code(_ value: Int, _ length: Int) {
            for shift in stride(from: length - 1, through: 0, by: -1) { bits(value >> shift & 1, 1) }
        }
        mutating func align() { if count > 0 { bits(0, 8 - count) } }
        mutating func raw(_ data: [UInt8]) { align(); bytes.append(contentsOf: data) }
        var data: Data { var copy = self; copy.align(); return Data(copy.bytes) }
    }

    /// method 2 の符号列。復号器と同じ時点で辞書と符号幅を進め、展開後の長さを数える。
    private struct LZWStream {
        var writer = BitWriter()
        private(set) var size = 0
        private(set) var width = 9
        private(set) var next = 257
        private(set) var previous: Int?
        private var slot = 0
        private var lengths = [Int](repeating: 1, count: 16_384)
        var result: (bytes: Data, size: Int) { (writer.data, size) }

        mutating func put(_ code: Int) {
            writer.bits(code, width); slot = (slot + 1) & 7
            if let previous, next < 16_384 {
                lengths[next] = lengths[previous] + 1; next += 1
                if width < 14, next == 1 << width { width += 1 }
            }
            size += lengths[code]; previous = code
        }
        /// 256 は辞書を初期化し、八符号の組の残りを読み飛ばす。
        mutating func clear(filler: Int) {
            writer.bits(256, width); slot = (slot + 1) & 7
            if slot != 0 { for _ in slot..<8 { writer.bits(filler, width) } }
            width = 9; next = 257; previous = nil; slot = 0
        }

        static func random(_ random: inout ZipDeterministicRandom, codes: Int, clearOdds: Int) -> LZWStream {
            var stream = LZWStream()
            for _ in 0..<codes {
                if random.next(clearOdds) == 0 { stream.clear(filler: random.next(1 << 14)); continue }
                let choice = random.next(8)
                if stream.previous == nil || choice == 0 { stream.put(random.next(256)) }
                else if choice <= 2, stream.next < 16_384 { stream.put(stream.next) }
                else if stream.next > 257 { stream.put(257 + random.next(stream.next - 257)) }
                else { stream.put(random.next(256)) }
            }
            return stream
        }
        /// 本文を貪欲に符号化する。辞書が満ちたら初期化する。
        static func encoding(_ text: [UInt8]) -> LZWStream {
            var stream = LZWStream(), table: [Int: Int] = [:], current: Int?
            for byte in text {
                guard let prefix = current else { current = Int(byte); continue }
                if let code = table[prefix << 8 | Int(byte)] { current = code; continue }
                stream.put(prefix)
                if stream.next < 16_384 { table[prefix << 8 | Int(byte)] = stream.next }
                else { stream.clear(filler: 0); table.removeAll(keepingCapacity: true) }
                current = Int(byte)
            }
            if let current { stream.put(current) }
            return stream
        }
    }

    private enum Token {
        case literal(Int)
        /// installer は記号と付加 bit、Deflate は実際の長さと距離を持つ。
        case match(length: Int, lengthExtra: Int, distance: Int, distanceExtra: Int)
    }

    /// 全記号に符号を割り当てた長さの列。Kraft の和が 1 を超えない範囲で乱数の長さに置き換える。
    private static func randomLengths(_ count: Int, maximum: Int, _ random: inout ZipDeterministicRandom) -> [Int] {
        var base = 1
        while 1 << base < count { base += 1 }
        base += 1
        var lengths = [Int](repeating: base, count: count), used = count << (maximum - base)
        for _ in 0..<count * 2 {
            let symbol = random.next(count), length = 2 + random.next(maximum - 1)
            let released = 1 << (maximum - lengths[symbol]), taken = 1 << (maximum - length)
            if used - released + taken <= 1 << maximum { used += taken - released; lengths[symbol] = length }
        }
        return lengths
    }

    /// installer の長さ・距離の記号が表す最小値と付加 bit 数。仕様の漸化式をそのまま計算する。
    private static func installerBase(_ symbol: Int, distance: Bool) -> (base: Int, extra: Int) {
        let threshold = distance ? 3 : 4
        var base = distance ? 1 : 4
        for i in 0..<symbol { base += 1 << (i < threshold ? 0 : (i - threshold) / 4) }
        return (base, symbol < threshold ? 0 : (symbol - threshold) / 4)
    }

    private struct InstallerStream {
        var writer = BitWriter()
        private(set) var size = 0
        var result: (bytes: Data, size: Int) { (writer.data, size) }

        init(blocks: Int) { writer.bits(blocks, 16) }

        private mutating func tree(_ lengths: [Int]) -> [Int] {
            // 欠番あり、5 bit の長さ、bias 1、meta 木なし。
            writer.bits(1, 1); writer.bits(3, 2); writer.bits(0, 3); writer.bits(0, 2)
            for length in lengths { writer.bits(length == 0 ? 30 : length - 1, 5) }
            writer.align()
            var codes = [Int](repeating: 0, count: lengths.count), code = 0, previous = 0
            for symbol in ReferenceStuffItInstaller.orderedSymbols(lengths) where lengths[symbol] > 0 {
                code <<= lengths[symbol] - previous
                codes[symbol] = code; code += 1; previous = lengths[symbol]
            }
            return codes
        }
        mutating func block(_ literals: [Int], _ distances: [Int], _ tokens: [Token]) {
            var count = 0
            for token in tokens {
                if case let .match(length, extra, _, _) = token { count += installerBase(length, distance: false).base + extra }
                else { count += 1 }
            }
            writer.align(); writer.bits(0x5aa5_c33c, 32); writer.bits(count, 32); size += count
            let literalCodes = tree(literals), distanceCodes = tree(distances)
            for token in tokens {
                switch token {
                case let .literal(byte): writer.code(literalCodes[byte], literals[byte])
                case let .match(length, lengthExtra, distance, distanceExtra):
                    writer.code(literalCodes[256 + length], literals[256 + length])
                    writer.bits(lengthExtra, installerBase(length, distance: false).extra)
                    writer.code(distanceCodes[distance], distances[distance])
                    writer.bits(distanceExtra, installerBase(distance, distance: true).extra)
                }
            }
        }
        static func random(_ random: inout ZipDeterministicRandom, blocks: Int, tokens: Int, longest: Int,
                           farthest: Int = 75) -> InstallerStream {
            var stream = InstallerStream(blocks: blocks)
            for index in 0..<blocks {
                var list: [Token] = []
                // 長さ 0 の block も木を持ち、読み飛ばされる。最後の block には必ず出力を置く。
                for _ in 0..<(index + 1 < blocks && random.next(4) == 0 ? 0 : 1 + random.next(tokens)) {
                    if random.next(3) == 0 {
                        let length = random.next(longest), distance = random.next(farthest)
                        list.append(.match(length: length, lengthExtra: random.next(1 << installerBase(length, distance: false).extra),
                                           distance: distance, distanceExtra: random.next(1 << installerBase(distance, distance: true).extra)))
                    } else { list.append(.literal(random.next(256))) }
                }
                stream.block(randomLengths(308, maximum: 18, &random), randomLengths(75, maximum: 14, &random), list)
            }
            return stream
        }
    }

    private struct DeflateStream {
        var writer = BitWriter()
        private(set) var size = 0
        let window: Int
        private static let lengthBases = [11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227]
        static let fixedLiterals = [Int](repeating: 8, count: 144) + [Int](repeating: 9, count: 112)
            + [Int](repeating: 7, count: 24) + [Int](repeating: 8, count: 8)
        var result: (bytes: Data, size: Int) { (writer.data, size) }

        init(exponent: Int) { writer.bits(exponent, 8); window = 1 << exponent }

        private static func codes(_ lengths: [Int]) -> [Int] {
            var result = [Int](repeating: 0, count: lengths.count), code = 0
            for length in 1...15 {
                code <<= 1
                for symbol in lengths.indices where lengths[symbol] == length { result[symbol] = code; code += 1 }
            }
            return result
        }
        mutating func stored(_ payload: [UInt8], final: Bool) {
            writer.bits(final ? 1 : 0, 1); writer.bits(0, 2); writer.align()
            writer.bits(payload.count, 16); writer.bits(~payload.count, 16); writer.raw(payload); size += payload.count
        }
        private static func distanceBase(_ symbol: Int) -> Int {
            let width = symbol / 2 - 1
            return 1 + (2 + symbol % 2) << width
        }
        /// 長さの列を省くと固定木の block にする。
        mutating func block(_ literals: [Int]? = nil, _ distances: [Int]? = nil, _ tokens: [Token], final: Bool) {
            writer.bits(final ? 1 : 0, 1)
            if let literals, let distances {
                writer.bits(2, 2); writer.bits(literals.count - 257, 5); writer.bits(distances.count - 1, 6); writer.bits(15, 4)
                // 長さ 0...15 に 4 bit ずつ割り当てると、符号語は長さの値そのものになる。
                for symbol in [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15] { writer.bits(symbol < 16 ? 4 : 0, 3) }
                for length in literals + distances { writer.code(length, 4) }
            } else { writer.bits(1, 2) }
            let literals = literals ?? Self.fixedLiterals, distances = distances ?? [Int](repeating: 5, count: 32)
            let literalCodes = Self.codes(literals), distanceCodes = Self.codes(distances)
            func literal(_ symbol: Int, _ writer: inout BitWriter) { writer.code(literalCodes[symbol], literals[symbol]) }
            for token in tokens {
                switch token {
                case let .literal(byte): literal(byte, &writer); size += 1
                case let .match(length, _, distance, _):
                    size += length
                    if length <= 10 { literal(254 + length, &writer) }
                    else if length == 258 { literal(285, &writer) }
                    else {
                        let index = Self.lengthBases.lastIndex { $0 <= length }!
                        literal(265 + index, &writer); writer.bits(length - Self.lengthBases[index], (index + 4) / 4)
                    }
                    var symbol = distance - 1, extra = 0, width = 0
                    if distance > 4 {
                        symbol = (4..<50).last { Self.distanceBase($0) <= distance }!
                        width = symbol / 2 - 1; extra = distance - Self.distanceBase(symbol)
                    }
                    writer.code(distanceCodes[symbol], distances[symbol]); writer.bits(extra, width)
                }
            }
            literal(256, &writer)
        }
        static func random(_ random: inout ZipDeterministicRandom, exponent: Int, blocks: Int, tokens: Int) -> DeflateStream {
            var stream = DeflateStream(exponent: exponent)
            for index in 0..<blocks {
                let final = index + 1 == blocks, kind = random.next(3)
                if kind == 0 {
                    stream.stored((0..<random.next(tokens * 4)).map { _ in UInt8(random.next(256)) }, final: final); continue
                }
                var list: [Token] = [], position = stream.size
                for _ in 0..<random.next(tokens) {
                    if position == 0 || random.next(3) == 0 { list.append(.literal(random.next(256))); position += 1; continue }
                    let farthest = min(position, stream.window, kind == 1 ? 65_536 : .max)
                    let distance = 1 + random.next(random.next(2) == 0 ? min(farthest, 20) : farthest)
                    let length = random.next(4) == 0 ? 3 + random.next(256) : 3 + random.next(16)
                    list.append(.match(length: length, lengthExtra: 0, distance: distance, distanceExtra: 0)); position += length
                }
                if kind == 1 { stream.block(nil, nil, list, final: final) }
                else { stream.block(randomLengths(286, maximum: 15, &random), randomLengths(50, maximum: 15, &random), list, final: final) }
            }
            return stream
        }
    }

    /// 一度の read で組み替える境界を総当たりできる大きさの stream。
    private static func smallStreams(_ random: inout ZipDeterministicRandom) -> [(codec: Codec, name: String, stream: (bytes: Data, size: Int))] {
        var lzw = LZWStream()
        // 直前の句を延ばす符号が続いた後に、組の途中と先頭で辞書を初期化する。
        lzw.put(65); for _ in 0..<9 { lzw.put(lzw.next) }
        lzw.clear(filler: 256)
        lzw.put(66); lzw.put(67); lzw.put(257); lzw.put(258); lzw.put(lzw.next); lzw.clear(filler: 511); lzw.clear(filler: 0)
        for byte in [1, 2, 3, 4, 5, 6, 7] { lzw.put(byte) }
        lzw.clear(filler: 3); lzw.put(68); lzw.put(lzw.next)
        return [(.lzw, "lzw special", lzw.result),
                (.lzw, "lzw random", LZWStream.random(&random, codes: 90, clearOdds: 20).result),
                (.installer, "installer", InstallerStream.random(&random, blocks: 3, tokens: 24, longest: 20).result),
                (.deflate, "deflate", DeflateStream.random(&random, exponent: 10, blocks: 6, tokens: 24).result)]
    }

    // MARK: - 差分試験

    func testRandomTokenStreamsMatchReference() throws {
        var random = ZipDeterministicRandom(state: 0x5354_5546)
        let patterns = [[1], [3], [7, 1, 64], [255, 257], [1_023, 1_025, 1], [4_096], [65_537]]
        for round in 0..<12 {
            let lzw = LZWStream.random(&random, codes: 600, clearOdds: 40 + round * 40).result
            let installer = InstallerStream.random(&random, blocks: 1 + round % 4, tokens: 120, longest: 28).result
            let deflate = DeflateStream.random(&random, exponent: 10 + round % 3, blocks: 1 + round, tokens: 160).result
            for chunks in patterns {
                try assertDecodes(.lzw, lzw, chunks: chunks, sourceChunk: round % 3 == 0 ? 1 : .max, "lzw \(round)")
                try assertDecodes(.installer, installer, chunks: chunks, sourceChunk: round % 3 == 1 ? 5 : .max, "installer \(round)")
                try assertDecodes(.deflate, deflate, chunks: chunks, sourceChunk: round % 3 == 2 ? 3 : .max, "deflate \(round)")
                let unknown = try compare(.deflate, deflate.bytes, size: nil, chunks: chunks, "unknown length \(round)")
                XCTAssertNil(unknown.error); XCTAssertEqual(unknown.produced, deflate.size)
            }
            // 宣言が実長より短い・長い場合の誤りと、その read の部分出力。
            for size in [lzw.size - 1, lzw.size + 1] {
                try compare(.lzw, lzw.bytes, size: size, chunks: [97], resumedReads: 3, "lzw size \(size)")
                try compare(.lzw, lzw.bytes, size: size, chunks: [1 << 20], resumedReads: 3, "lzw size \(size)")
            }
            for size in [installer.size - 1, installer.size + 1] {
                try compare(.installer, installer.bytes, size: size, chunks: [97, 1 << 20], "installer size \(size)")
            }
            for size in [deflate.size - 1, deflate.size + 1] where size >= 0 {
                try compare(.deflate, deflate.bytes, size: size, chunks: [97, 1 << 20], "deflate size \(size)")
            }
        }
    }

    func testFullDictionaryAndWindowWrapsMatchReference() throws {
        var random = ZipDeterministicRandom(state: 0x5749_4e44)
        let lzw = LZWStream.random(&random, codes: 40_000, clearOdds: 25_000)
        XCTAssertEqual(lzw.next, 16_384)
        // 同じ byte の連続は、一語ごとに一 byte ずつ長くなる最長の句を作る。
        var run = LZWStream(); run.put(90); for _ in 0..<900 { run.put(run.next) }
        for chunks in [[4_096], [65_537], [313, 1]] {
            try assertDecodes(.lzw, lzw.result, chunks: chunks, "lzw full dictionary")
            try assertDecodes(.lzw, run.result, chunks: chunks, "lzw run")
        }
        // 窓は 256 KiB。長さは 16 KiB、距離は 1 MiB まであり、窓や出力済みの長さを超える距離は窓の中で折り返す。
        let installer = InstallerStream.random(&random, blocks: 4, tokens: 1_500, longest: 52).result
        XCTAssertGreaterThan(installer.size, 3 * 262_144)
        for chunks in [[4_096], [65_537], [262_143], [262_144], [262_145], [installer.size + 1]] {
            try assertDecodes(.installer, installer, chunks: chunks, "installer wrap")
        }
        for exponent in [10, 15, 16] {
            let deflate = DeflateStream.random(&random, exponent: exponent, blocks: 24, tokens: 2_000).result
            XCTAssertGreaterThan(deflate.size, 4 << exponent)
            for chunks in [[1_023], [1_024], [65_535, 1], [deflate.size + 1]] {
                try assertDecodes(.deflate, deflate, chunks: chunks, "deflate window \(exponent)")
            }
        }
    }

    func testInstallerBaseTablesEqualFormula() {
        XCTAssertEqual(StuffItInstaller.lengthBases, (0..<52).map { Self.installerBase($0, distance: false).base })
        XCTAssertEqual(StuffItInstaller.distanceBases, (0..<75).map { Self.installerBase($0, distance: true).base })
    }

    func testInstallerDistancesBeyondWindowMatchReference() throws {
        let literals = [Int](repeating: 9, count: 308), distances = [Int](repeating: 7, count: 75)
        for prefix in [1, 300, 262_200] {
            var tokens: [Token] = []
            var count = 0
            while count < prefix {
                if prefix - count > 20_000, count > 200 {
                    tokens.append(.match(length: 47, lengthExtra: 5, distance: 20, distanceExtra: 3))
                    count += Self.installerBase(47, distance: false).base + 5
                } else { tokens.append(.literal(count * 7 & 255)); count += 1 }
            }
            for symbol in 0..<75 {
                let extra = Self.installerBase(symbol, distance: true).extra
                for value in extra == 0 ? [0] : [0, (1 << extra) - 1] {
                    tokens.append(.match(length: symbol % 24, lengthExtra: 0, distance: symbol, distanceExtra: value))
                }
            }
            // 窓の大きさのちょうど一倍と三倍の距離。どちらも書込み位置そのものを指す。
            for multiple in [1, 3] {
                let target = multiple * 262_144
                let symbol = try XCTUnwrap((0..<75).last { Self.installerBase($0, distance: true).base <= target })
                tokens.append(.match(length: 30, lengthExtra: 1, distance: symbol,
                                     distanceExtra: target - Self.installerBase(symbol, distance: true).base))
            }
            var stream = InstallerStream(blocks: 1)
            stream.block(literals, distances, tokens)
            for chunks in [[1_000, 1], [65_536], [stream.size + 1]] {
                try assertDecodes(.installer, stream.result, chunks: chunks, "distance after \(prefix)")
            }
        }
    }

    /// 最初の read を 1...全長 byte にして、直前の句を延ばす符号・辞書の初期化・match・block の境をすべて跨ぐ。
    func testEveryReadBoundaryMatchesReference() throws {
        var random = ZipDeterministicRandom(state: 0x424f_554e)
        for (codec, name, stream) in Self.smallStreams(&random) {
            for split in 1...stream.size {
                try assertDecodes(codec, stream, chunks: [split, stream.size + 1], name)
                try assertDecodes(codec, stream, chunks: [split], name)
            }
        }
    }

    func testTruncationAndReadFailureAtEveryByteMatchReference() throws {
        var random = ZipDeterministicRandom(state: 0x5452_554e)
        for (codec, name, stream) in Self.smallStreams(&random) {
            // X Deflate の窓は初期化しないため、誤りの後は比べない。
            let resumed = codec == .deflate ? 0 : 3
            for end in 0..<stream.bytes.count {
                for chunks in [[1], [7], [4_096]] {
                    let short = try compare(codec, Data(stream.bytes.prefix(end)), size: stream.size, chunks: chunks,
                                            resumedReads: resumed, "\(name) cut at \(end)")
                    XCTAssertNotNil(short.error, "\(name) \(end)")
                    try compare(codec, stream.bytes, size: stream.size, chunks: chunks, sourceChunk: 1, failure: end,
                                resumedReads: resumed, "\(name) read failure at \(end)")
                }
            }
        }
        // stored block の途中で入力が終わる場合。
        var stored = DeflateStream(exponent: 10)
        stored.stored((0..<40).map { UInt8($0) }, final: false); stored.stored([], final: false)
        stored.stored((0..<30_000).map { UInt8(truncatingIfNeeded: $0 * 11) }, final: true)
        for end in Array(0..<80) + [16_383, 16_384, 16_385, 29_999, stored.result.bytes.count - 1] {
            for chunks in [[1_000, 3], [65_536]] {
                try compare(.deflate, Data(stored.result.bytes.prefix(end)), size: stored.size, chunks: chunks, "stored cut at \(end)")
                try compare(.deflate, stored.result.bytes, size: stored.size, chunks: chunks, sourceChunk: 777, failure: end, "stored failure at \(end)")
            }
        }
    }

    /// 誤りの後に続けて読み、窓・書込み位置・残りの match が写しと同じことを見る。
    func testHistoryAfterFailureMatchesReference() throws {
        let distances = [Int](repeating: 6, count: 50), literals = [Int](repeating: 9, count: 286)
        var stream = DeflateStream(exponent: 10)
        var tokens: [Token] = (0..<1_500).map { .literal($0 * 13 & 255) }
        tokens.append(.match(length: 200, lengthExtra: 0, distance: 1_000, distanceExtra: 0))
        // 窓を超える距離は、長さと距離を記録した後で拒否される。
        tokens.append(.match(length: 258, lengthExtra: 0, distance: 1_024 + 77, distanceExtra: 0))
        stream.block(literals, distances, tokens, final: true)
        for chunks in [[1_700, 100], [900, 50], [1], [4_096]] {
            let outcome = try compare(.deflate, stream.writer.data, size: stream.size, chunks: chunks, resumedReads: 2, "far distance")
            XCTAssertEqual(outcome.error, String(reflecting: KaitoError.malformed("StuffIt X Deflate history distance")))
        }
        // 長さを読んだ後、距離を読む前に入力が尽きる場合。直前の距離が残る。
        for removed in 1...4 {
            let bytes = Data(stream.writer.data.dropLast(removed))
            for chunks in [[1_700, 40], [333]] {
                try compare(.deflate, bytes, size: stream.size, chunks: chunks, resumedReads: 2, "cut \(removed)")
            }
        }
        // block の残りを超える match は、長さと距離を記録した後で拒否される。残りの範囲で読み続けられる。
        var installer = InstallerStream(blocks: 1)
        tokens = (0..<200).map { .literal($0) }
        tokens.append(.match(length: 24, lengthExtra: 0, distance: 25, distanceExtra: 2))
        installer.block([Int](repeating: 9, count: 308), [Int](repeating: 7, count: 75), tokens)
        var bytes = installer.writer.data
        bytes[6] = 230; bytes[7] = 0
        for chunks in [[210, 10], [3], [200, 1]] {
            let outcome = try compare(.installer, bytes, size: 230, chunks: chunks, resumedReads: 1, "match extent")
            XCTAssertEqual(outcome.error, String(reflecting: KaitoError.malformed("StuffIt installer match extent")))
        }
    }

    func testMutatedStreamsMatchReference() throws {
        var random = ZipDeterministicRandom(state: 0x4d55_5441)
        let chunks = [[1], [7], [257], [4_096]]
        var errors: Set<String> = []
        for round in 0..<3_000 {
            let codec = Codec.allCases[round % 3], stream: (bytes: Data, size: Int)
            switch codec {
            case .lzw: stream = LZWStream.random(&random, codes: 80, clearOdds: 30).result
            case .installer: stream = InstallerStream.random(&random, blocks: 1 + random.next(2), tokens: 20, longest: 20).result
            case .deflate: stream = DeflateStream.random(&random, exponent: 10, blocks: 3, tokens: 30).result
            }
            let outcome = try compare(codec, random.mutate(stream.bytes, operation: random.next(4)),
                                      size: codec == .deflate && round % 2 == 0 ? nil : max(1, stream.size + random.next(3) - 1),
                                      chunks: chunks[random.next(4)], sourceChunk: random.next(5) == 0 ? 1 : .max,
                                      resumedReads: codec == .lzw ? 2 : 0, "mutation \(round)")
            if let error = outcome.error { errors.insert(error) }
        }
        XCTAssertGreaterThan(errors.count, 12, "変異が拒否の経路に届いていない: \(errors.sorted())")
    }

    /// 復号器が固定の本文を正しく戻すことを、写しとは独立に確かめる。
    func testLZWEncodedTextRoundTrip() throws {
        let text = Self.text(60_000), stream = LZWStream.encoding(text)
        XCTAssertEqual(stream.size, text.count)
        for chunk in [1, 313, 65_536] {
            XCTAssertEqual(try StuffItTestSupport.decode(stream.writer.data, method: 2, size: text.count, chunk: chunk), Data(text))
        }
    }

    // MARK: - fixture

    private static func forks(_ data: Data) throws -> [(method: Int, bytes: Data, size: Int)] {
        let limits = ReadLimits()
        guard let source = try FormatDetector.stuffItInput(source: DataByteSource(data), limits: limits)?.data else { return [] }
        let prefix = try readByteRange(source: source, offset: 0, count: Int(min(source.length, 100)))
        guard let container = StuffItHeader.signature(prefix) else {
            guard prefix.starts(with: "StuffIt!".utf8) else { return [] }
            guard let elements = try? StuffItXElementParser(source: source, limits: limits).parse() else { return [] }
            return try elements.filter { !$0.data.isEmpty }.map {
                let framed = try StuffItXFramedInput(source: source, ranges: $0.data)
                let bytes = try readByteRange(source: framed, offset: 0, count: Int(framed.length))
                return (100 + Int($0.compression ?? 99), Data(bytes), Int($0.attributes[5] ?? 4_096))
            }
        }
        var parser = StuffItParser(source: source, limits: limits)
        if container == "classic" { try parser.classic() } else { try parser.stuffIt5() }
        return try parser.records.filter { !$0.directory && !$0.encrypted }.map {
            let bytes = try readByteRange(source: source, offset: $0.offset, count: Int($0.stored))
            return ($0.method, Data(bytes), Int($0.size))
        }
    }

    func testCheckedInFixturesMatchReference() throws {
        let slice2 = try JSONDecoder().decode([StuffItSlice2CodecTests.Vector].self,
                                              from: Data(contentsOf: TestFixtures.url("stuffit/slice2-vectors.json")))
        var checked = 0
        for vector in slice2 where vector.method == 14 {
            let stream = (bytes: StuffItTestSupport.hex(vector.input_hex), size: vector.expected_hex.count / 2)
            for chunk in 1...stream.size + 1 { try assertDecodes(.installer, stream, chunks: [chunk], vector.name) }
            checked += 1
        }
        for vector in try StuffItXCodecTests.vectors() where vector.method == 103 {
            let stream = (bytes: Data([15]) + StuffItTestSupport.hex(vector.input_hex), size: vector.output_hex.count / 2)
            for chunk in 1...stream.size + 1 { try assertDecodes(.deflate, stream, chunks: [chunk], vector.name) }
            checked += 1
        }
        XCTAssertEqual(checked, 5)
        // 書庫の fork は、宣言された方式によらず三つの復号器へ渡す。別方式の圧縮列は任意の入力として働く。
        let names = try FileManager.default.contentsOfDirectory(atPath: TestFixtures.url("stuffit").path).filter { $0.hasSuffix(".b64") }
        var forks = 0
        for name in names.sorted() {
            for fork in try Self.forks(TestFixtures.base64("stuffit/" + String(name.dropLast(4)))) {
                forks += 1
                for (codec, prefix) in [(Codec.lzw, Data()), (.installer, Data()), (.deflate, Data([15]))] {
                    for chunks in [[4_096], [255, 1]] {
                        try compare(codec, prefix + fork.bytes, size: fork.size, chunks: chunks, "\(name) \(codec)")
                    }
                }
            }
        }
        XCTAssertGreaterThan(forks, 100)
    }

    func testExternalCorpusForksMatchReference() throws {
        let root = TestFixtures.repositoryRoot.appendingPathComponent("inbox/stuffit-corpus")
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw XCTSkip("外部の標本は fixture に収録しない")
        }
        let methods: [Int: Codec] = [2: .lzw, 14: .installer, 103: .deflate]
        var counts: [Int: Int] = [:]
        for case let url as URL in files {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            guard let forks = try? Self.forks(Data(contentsOf: url, options: .mappedIfSafe)) else { continue }
            for fork in forks {
                guard let codec = methods[fork.method] else { continue }
                counts[fork.method, default: 0] += 1
                for chunks in [[65_536], [4_093, 1]] {
                    try compare(codec, fork.bytes, size: fork.size, chunks: chunks, url.lastPathComponent)
                }
            }
        }
        guard !counts.isEmpty else { throw XCTSkip("外部の標本は fixture に収録しない") }
        print("StuffIt external forks: \(counts.sorted { $0.key < $1.key })")
    }

    // MARK: - 上限と誤りの順序

    /// maxDictionarySize の拒否は宣言上の見積りで決まる。実際の確保量を減らしても、この値は動かさない。
    func testDictionaryBudgetsStayAtDocumentedSizes() throws {
        let packed = Data(repeating: 0x10, count: 64)
        for (method, budget) in [(2, 163_840), (3, 24_552), (5, 88_384), (6, 80_464), (13, 582_400), (14, 1_078_816)] as [(Int, UInt64)] {
            func make(_ limit: UInt64) throws {
                _ = try StuffItCodec.make(method: method, source: DataByteSource(packed), offset: 0, stored: 64, size: 0,
                                          limits: ReadLimits(maxDictionarySize: limit))
            }
            XCTAssertNoThrow(try make(budget), "method \(method)")
            XCTAssertThrowsError(try make(budget - 1), "method \(method)") {
                XCTAssertEqual($0 as? KaitoError, .limitExceeded("size \(budget) exceeds limit \(budget - 1)"))
            }
        }
        for exponent in 10...16 {
            func make(_ limit: UInt64) throws {
                _ = try StuffItXCodec.make(method: 3, source: DataByteSource(Data([UInt8(exponent), 0])), size: 0,
                                           limits: ReadLimits(maxDictionarySize: limit))
            }
            XCTAssertNoThrow(try make(1 << exponent))
            XCTAssertThrowsError(try make(1 << exponent - 1)) {
                guard case KaitoError.limitExceeded = $0 else { return XCTFail("\($0)") }
            }
        }
    }

    func testMethod13ReportsBudgetThenInputThenSelector() throws {
        func error(_ packed: [UInt8], limit: UInt64 = 1 << 30) -> KaitoError? {
            do {
                _ = try StuffItCodec.make(method: 13, source: DataByteSource(Data(packed)), offset: 0, stored: UInt64(packed.count),
                                          size: 1, limits: ReadLimits(maxDictionarySize: limit))
                return nil
            } catch { return error as? KaitoError }
        }
        XCTAssertEqual(error([], limit: 1), .limitExceeded("size 582400 exceeds limit 1"))
        XCTAssertEqual(error([0xF0], limit: 1), .limitExceeded("size 582400 exceeds limit 1"))
        XCTAssertEqual(error([]), .truncated)
        for selector: UInt8 in 6...15 {
            for low: UInt8 in [0, 8, 15] {
                XCTAssertEqual(error([selector << 4 | low]), .malformed("StuffIt method 13 table selector"))
            }
        }
        for selector: UInt8 in 1...5 { XCTAssertNil(error([selector << 4 | 15])) }
    }

    func testHeaderMetadataHexNotation() throws {
        var classic = Array(StuffItContainerTests.classic())
        classic[24] = 200
        for index in 25..<88 { classic[index] = UInt8(truncatingIfNeeded: index * 37) }
        classic[96] = 0x0A; classic[97] = 0xB0
        StuffItContainerTests.put(UInt64(CRC16.checksum(Array(classic[22..<132]))), 2, 132, &classic)
        let entry = try XCTUnwrap(ArchiveReader.open(data: Data(classic)).entries.first)
        XCTAssertEqual(entry.formatSpecific["classicNameLength"], "200")
        XCTAssertEqual(entry.formatSpecific["classicNameStorage"],
                       (25..<88).map { String(format: "%02x", $0 * 37 & 255) }.joined())
        XCTAssertEqual(entry.formatSpecific["finderFlags"], "0ab0")
        let bytes: [UInt8] = [0, 9, 10, 0x7f, 0x80, 0xff]
        XCTAssertEqual(StuffItHeader.hex(bytes[1...]), "090a7f80ff")
        XCTAssertEqual(StuffItHeader.hex(bytes[..<0]), "")
    }

    // MARK: - 計測

    /// 単語を並べた、内容の決まった本文。
    private static func text(_ count: Int) -> [UInt8] {
        let words = "archive buffer branch byte cache change check chunk code compression context data decoder dictionary distance".split(separator: " ")
        var random = ZipDeterministicRandom(state: 0x7465_7874), result: [UInt8] = []
        result.reserveCapacity(count + 16)
        while result.count < count {
            result.append(contentsOf: words[random.next(words.count)].utf8)
            result.append(random.next(12) == 0 ? 10 : 32)
        }
        return Array(result.prefix(count))
    }

    private static func smallEntryVectors() -> [(method: Int, name: String, stream: (bytes: Data, size: Int))] {
        [(13, "preset1", "1009ad9cafce02", 6), (13, "preset2", "20cd7e7c69ef03", 6), (13, "preset3", "308949f89bfd3f", 6),
         (13, "preset4", "40fe0af5cd16", 6), (13, "preset5", "50ba56e467ec07", 6), (5, "lzah", "e680", 1),
         (6, "fixed", "0000000d000000020002004104fffffff980fe420000000c0000000200010004", 5)]
            .map { (method: $0.0, name: $0.1, stream: (bytes: StuffItTestSupport.hex($0.2), size: $0.3)) }
    }

    private static func longStreams() -> [(codec: Codec, name: String, stream: (bytes: Data, size: Int))] {
        var run = LZWStream(); run.put(90); for _ in 0..<1_450 { run.put(run.next) }
        var random = ZipDeterministicRandom(state: 0x4c4f_4e47)
        var installer = InstallerStream(blocks: 4)
        for _ in 0..<4 {
            var tokens: [Token] = (0..<300).map { _ in .literal(random.next(256)) }
            for _ in 0..<1_200 {
                tokens.append(.literal(random.next(256)))
                tokens.append(.match(length: 24 + random.next(16), lengthExtra: random.next(32), distance: random.next(64), distanceExtra: random.next(1_024)))
            }
            installer.block([Int](repeating: 9, count: 308), [Int](repeating: 7, count: 75), tokens)
        }
        let literals = [Int](repeating: 9, count: 286), distances = [Int](repeating: 6, count: 50)
        var deflate = DeflateStream(exponent: 18), stored = DeflateStream(exponent: 15), short = DeflateStream(exponent: 15)
        var tokens: [Token] = (0..<2_000).map { _ in .literal(random.next(256)) }, position = 2_000
        for _ in 0..<16_000 {
            tokens.append(.match(length: 258, lengthExtra: 0, distance: 1 + random.next(min(position, 1 << 18)), distanceExtra: 0)); position += 258
        }
        deflate.block(literals, distances, tokens, final: true)
        for index in 0..<64 { stored.stored((0..<65_535).map { UInt8(truncatingIfNeeded: $0 * 7 ^ index) }, final: index == 63) }
        tokens = [.literal(65)]; position = 1
        for _ in 0..<150_000 {
            if random.next(2) == 0 { tokens.append(.literal(random.next(256))); position += 1; continue }
            let length = 3 + random.next(8)
            tokens.append(.match(length: length, lengthExtra: 0, distance: 1 + random.next(min(position, 32_768)), distanceExtra: 0)); position += length
        }
        short.block(literals, distances, tokens, final: true)
        return [(.lzw, "text", LZWStream.encoding(text(1 << 20)).result), (.lzw, "run", run.result),
                (.installer, "long-match", installer.result), (.deflate, "long-match", deflate.result),
                (.deflate, "short-match", short.result), (.deflate, "stored", stored.result)]
    }

    /// 本体の復号器だけを release で測る（写しは module を跨ぐので時間を比べる相手にならない）。二つの commit で実行して比べる。
    func testMeasureGeneratedStreams() throws {
        guard ProcessInfo.processInfo.environment["KAITOKIT_STUFFIT_CODEC_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_STUFFIT_CODEC_PROBE=1 to measure the StuffIt codecs")
        }
        func report(_ name: String, _ samples: [UInt64], count: Int) {
            let median = samples.sorted()[samples.count / 2]
            print("KAITOKIT-PROBE\tstuffit\t\(name)\t\(count)\tmedianNS\t\(median)\tsamples_ns\t\(samples.map(String.init).joined(separator: ","))")
        }
        for (method, name, stream) in Self.smallEntryVectors() {
            let source = DataByteSource(stream.bytes), entries = 2_000
            var samples: [UInt64] = []
            for round in 0..<12 {
                var bytes = [UInt8](repeating: 0, count: 64), produced = 0
                let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                try bytes.withUnsafeMutableBytes { buffer in
                    for _ in 0..<entries {
                        produced += try StuffItCodec.make(method: method, source: source, offset: 0, stored: source.length,
                                                          size: UInt64(stream.size), limits: ReadLimits()).read(into: buffer)
                    }
                }
                let elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start
                XCTAssertEqual(produced, entries * stream.size)
                if round > 0 { samples.append(elapsed) }
            }
            report("small-\(method)-\(name)", samples, count: entries)
        }
        for (codec, name, stream) in Self.longStreams() {
            let source = DataByteSource(stream.bytes)
            for chunk in [4_096, 131_072] {
                var samples: [UInt64] = [], bytes = [UInt8](repeating: 0, count: chunk)
                for round in 0..<12 {
                    var produced = 0
                    let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
                    let decoder = try codec.make(reference: false, source: source, size: UInt64(stream.size))
                    try bytes.withUnsafeMutableBytes { buffer in
                        while true {
                            let count = try decoder.read(into: buffer)
                            if count == 0 { break }
                            produced += count
                        }
                    }
                    let elapsed = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start
                    XCTAssertEqual(produced, stream.size); XCTAssertTrue(decoder.isFinished)
                    if round > 0 { samples.append(elapsed) }
                }
                report("\(codec)-\(name)-\(chunk)", samples, count: stream.size)
            }
        }
    }

    /// open と展開を外から測るための classic 書庫を書く。測らない。
    func testWriteMeasurementArchives() throws {
        guard let path = ProcessInfo.processInfo.environment["KAITOKIT_STUFFIT_CODEC_PROBE_DIR"] else {
            throw XCTSkip("set KAITOKIT_STUFFIT_CODEC_PROBE_DIR to write the probe archives")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func write(_ name: String, _ forks: [(method: Int, stream: (bytes: Data, size: Int))]) throws {
            var bytes = [UInt8](repeating: 0, count: 22)
            bytes.replaceSubrange(0..<4, with: "SIT!".utf8); bytes.replaceSubrange(10..<14, with: "rLau".utf8)
            for (index, fork) in forks.enumerated() {
                let output = try StuffItTestSupport.decode(fork.stream.bytes, method: fork.method, size: fork.stream.size, chunk: 65_536)
                var header = [UInt8](repeating: 0, count: 112)
                let label = Array(String(format: "f%05d", index).utf8)
                header[1] = UInt8(fork.method); header[2] = UInt8(label.count); header.replaceSubrange(3..<3 + label.count, with: label)
                StuffItContainerTests.put(UInt64(fork.stream.size), 4, 88, &header)
                StuffItContainerTests.put(UInt64(fork.stream.bytes.count), 4, 96, &header)
                StuffItContainerTests.put(UInt64(CRC16.checksum(Array(output))), 2, 102, &header)
                StuffItContainerTests.put(UInt64(CRC16.checksum(Array(header[..<110]))), 2, 110, &header)
                bytes += header + Array(fork.stream.bytes)
            }
            StuffItContainerTests.put(UInt64(bytes.count), 4, 6, &bytes)
            let archive = directory.appendingPathComponent(name)
            try Data(bytes).write(to: archive)
            let reader = try ArchiveReader.open(url: archive)
            XCTAssertEqual(reader.entries.count, forks.count)
            for entry in reader.entries { _ = try reader.read(entry) }
            print("KAITOKIT-PROBE\tstuffit\tarchive\t\(archive.path)")
        }
        let presets = Self.smallEntryVectors().filter { $0.method == 13 }
        try write("stuffit-method13-small.sit", (0..<10_000).map { (13, presets[$0 % presets.count].stream) })
        for (codec, name, stream) in Self.longStreams() where codec != .deflate {
            try write("stuffit-\(codec)-\(name).sit", [(codec == .lzw ? 2 : 14, stream)])
        }
    }
}

// MARK: - 共有する定数の木

extension StuffItCodecReferenceDifferentialTests {
    private struct TreeOutcome: Equatable {
        var symbols: [Int] = []
        var error: String?
        var isAtEnd = false
    }
    private func decodeAll(_ tree: StuffItPrefixTree.Decoder, _ bytes: Data, lsb: Bool, limit: Int = .max) throws -> TreeOutcome {
        let input = try StuffItPackedInput(source: DataByteSource(bytes), offset: 0, size: UInt64(bytes.count))
        var outcome = TreeOutcome()
        do { while outcome.symbols.count < limit { outcome.symbols.append(try tree.decode(input, lsb: lsb)) } }
        catch { outcome.error = String(reflecting: error) }
        outcome.isAtEnd = input.isAtEnd
        return outcome
    }
    /// 全記号の符号語と乱数の入力を両方の木で読み、記号・誤り・消費した位置が同じことを確かめる。
    private func assertSame(_ fresh: StuffItPrefixTree, _ shared: StuffItPrefixTree.Shared, words: Data, symbols: [Int],
                            lsb: Bool, _ name: String) throws {
        try withExtendedLifetime(fresh) {
            for tree in [fresh.decoder, shared.decoder] {
                XCTAssertEqual(try decodeAll(tree, words, lsb: lsb, limit: symbols.count).symbols, symbols, name)
            }
            var random = ZipDeterministicRandom(state: 0x5452_4545)
            for _ in 0..<64 {
                let bytes = Data((0..<1_024).map { _ in UInt8(random.next(256)) })
                XCTAssertEqual(try decodeAll(shared.decoder, bytes, lsb: lsb), try decodeAll(fresh.decoder, bytes, lsb: lsb), name)
            }
        }
    }

    func testSharedPresetTreesEqualFreshTrees() throws {
        for selector in 1...5 {
            let shared = StuffItMethod13.presetTrees(selector)
            for (name, lengths, tree) in [("first", StuffItTables.first[selector - 1], shared.first),
                                          ("second", StuffItTables.second[selector - 1], shared.second),
                                          ("distance", StuffItTables.distance[selector - 1], shared.distance)] {
                var writer = BitWriter(), symbols: [Int] = [], code = 0
                for length in 1...32 {
                    code <<= 1
                    for symbol in lengths.indices where lengths[symbol] == length {
                        writer.code(code, length); symbols.append(symbol); code += 1
                    }
                }
                XCTAssertEqual(symbols.count, lengths.count)
                try assertSame(.canonical(lengths), tree, words: writer.data, symbols: symbols, lsb: true, "preset \(selector) \(name)")
            }
        }
    }

    func testSharedPositionCodeAndCodebookEqualFreshTrees() throws {
        // 位置の符号長は記号の順に増えるので、符号語は 0 から順に並ぶ。
        var words: [(Int, Int)] = [], code = 0, previous = 0
        for length in lzhufPositionCodeLengths { code <<= length - previous; words.append((code, length)); code += 1; previous = length }
        try assertSame(.canonical(lzhufPositionCodeLengths), StuffItLZAH.positionCode,
                       words: StuffItSlice2CodecTests.pack(words, lsb: false), symbols: Array(0..<64), lsb: false, "position")
        try assertSame(StuffItMethod6.codebook(), StuffItMethod6.sharedCodebook, words: Data(), symbols: [], lsb: false, "codebook")
        var random = ZipDeterministicRandom(state: 0x434f_4445)
        let bytes = Data((0..<262_144).map { _ in UInt8(random.next(256)) })
        XCTAssertEqual(Set(try decodeAll(StuffItMethod6.sharedCodebook.decoder, bytes, lsb: false).symbols).count, 257)
    }

    func testSharedTreesDecodeConcurrently() throws {
        let vectors = Self.smallEntryVectors()
        let expected = try vectors.map { try StuffItTestSupport.decode($0.stream.bytes, method: $0.method, size: $0.stream.size) }
        let inputs = vectors.map { (method: $0.method, bytes: $0.stream.bytes, size: $0.stream.size) }
        let mismatches = Mutex(0)
        DispatchQueue.concurrentPerform(iterations: 512) { index in
            let (method, bytes, size) = inputs[index % inputs.count]
            if (try? StuffItTestSupport.decode(bytes, method: method, size: size)) != expected[index % inputs.count] {
                mismatches.withLock { $0 += 1 }
            }
        }
        XCTAssertEqual(mismatches.withLock { $0 }, 0)
    }
}
