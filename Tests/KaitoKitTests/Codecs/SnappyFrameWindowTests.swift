import Foundation
@testable import KaitoKit
import XCTest

/// framed Snappy の入力を窓で読んでも、chunk を一つずつ読む変更前の decoder と同じ出力・誤りになることを確かめる。
///
/// 窓は 256 KiB。先読みした範囲の失敗が、それより前の chunk の出力や誤りを追い越してはならない。
final class SnappyFrameWindowTests: XCTestCase {
    private static let window = 256 * 1_024

    // MARK: - 窓の境界

    /// 二つ目以降の chunk の header・CRC・本体のどの byte が窓の終わりに来ても同じ結果になる。
    func testChunksStraddlingTheWindowMatchTheFrozenDecoder() throws {
        let first = noise(count: 90, seed: 1), second = noise(count: 700, seed: 2)
        let tail = StreamBuilder().compressed(period: Array("window".utf8), count: 900).stored(second)
        for beforeWindowEnd in -3...130 {
            // 先頭の読み飛ばす chunk の長さで、続く chunk の位置を 1 byte ずつずらす。
            let lead = Self.window - StreamBuilder.identifierCount - 4 - beforeWindowEnd
            var stream = StreamBuilder().identifier().skippable(0xFE, count: lead).stored(first)
            stream.bytes += tail.bytes
            stream.payload += tail.payload
            let outcome = try compare(stream.bytes, chunk: 1_024, "\(beforeWindowEnd) byte before the window end")
            XCTAssertNil(outcome.error)
            XCTAssertTrue(outcome.output == stream.payload)
        }
    }

    /// 妥当な圧縮 chunk の上限は窓より長い。窓に収まらない chunk も前後の chunk とともに復号する。
    func testLongestCompressedChunkExceedsTheWindow() throws {
        let block = noise(count: 65_536, seed: 3)
        // 65536 を 5 byte の varint で書き、各 byte を 6 byte の literal にした、上限ちょうどの chunk。
        var raw: [UInt8] = [0x80, 0x80, 0x84, 0x80, 0x00]
        for byte in block { raw += [0xFC, 0, 0, 0, 0, byte] }
        XCTAssertEqual(raw.count + 4, 393_225)
        for lead in [0, 1, Self.window - 30, Self.window - 14] {
            var stream = StreamBuilder().identifier()
            if lead > 0 { stream = stream.skippable(0x80, count: lead) }
            stream = stream.stored(noise(count: 5, seed: 4))
                .chunk(0x00, body: raw, uncompressed: block)
                .stored(noise(count: 65_536, seed: 5))
                .chunk(0x00, body: raw, uncompressed: block)
            for chunk in [1_000, 65_536, 300_000] {
                let outcome = try compare(stream.bytes, chunk: chunk, "lead \(lead)")
                XCTAssertNil(outcome.error)
                XCTAssertTrue(outcome.output == stream.payload)
            }
        }
        // 上限を 1 byte 越える chunk は本体を読まずに拒否する。
        let over = StreamBuilder().identifier().stored([1, 2, 3])
            .chunk(0x00, body: raw + [0], uncompressed: block)
        XCTAssertNotNil(try compare(over.bytes, chunk: 4_096, "over the limit").error)
    }

    /// 読み飛ばす chunk の本体は、窓に入った分より先を読まない。本体のどこが読めなくても結果は変わらない。
    func testSkippableBodiesPastTheWindowAreNotRead() throws {
        let body = 3 * 1_024 * 1_024
        for lead in [0, Self.window - 40, Self.window - 30, Self.window - 22, Self.window - 18, Self.window - 17] {
            var stream = StreamBuilder().identifier()
            if lead > 0 { stream = stream.skippable(0x80, count: lead) }
            let start = stream.bytes.count + 4
            stream = stream.skippable(0xFD, count: body).stored(noise(count: 300, seed: 6))
            let source = CallCountingByteSource(FaultySource(bytes: stream.bytes))
            let decoder = try SnappyFrameDecompressor(source: source, limits: ReadLimits())
            XCTAssertEqual(try drain(decoder, bufferSize: 4_096), Data(stream.payload))
            XCTAssertLessThanOrEqual(source.readBytes, 2 * Self.window + 1_024, "lead \(lead)")

            for position in [start, start + 1, start + 200, start + body / 2, start + body - 1] {
                for mode in [FaultySource.Mode.failing, .missing] {
                    let faulty = FaultySource(bytes: stream.bytes, fault: position, mode: mode)
                    let outcome = try compare(faulty, chunk: 4_096, "lead \(lead), \(mode) at \(position)")
                    if mode == .failing {
                        XCTAssertNil(outcome.error)
                        XCTAssertTrue(outcome.output == stream.payload)
                    }
                }
            }
        }
    }

    /// 窓一つ分を一回で読み、読んだ byte を読み直さない。変更前は chunk ごとに 2 回読んでいた。
    func testInputIsReadInWindowSizedRequests() throws {
        var stream = StreamBuilder().identifier()
        for index in 0..<64 { stream = stream.stored(noise(count: 65_536, seed: UInt64(index + 20))) }
        let source = CallCountingByteSource(FaultySource(bytes: stream.bytes))
        let decoder = try SnappyFrameDecompressor(source: source, limits: ReadLimits())
        XCTAssertTrue(try drain(decoder, bufferSize: 65_536) == Data(stream.payload))
        // 窓に残って前へ移るのは、またがった chunk 一つ分（65,544 byte）より短い。ほかに署名の検査で 1 回読む。
        XCTAssertLessThanOrEqual(source.readCount, 2 + stream.bytes.count / (Self.window - 65_544))
        XCTAssertEqual(source.readBytes, stream.bytes.count + StreamBuilder.identifierCount)
    }

    // MARK: - 切断と source の失敗

    /// 小さな stream をどの byte で切っても、変更前と同じ出力の後に同じ誤りになる。
    func testTruncationAtEveryByteMatchesTheFrozenDecoder() throws {
        let stream = smallStream()
        for cut in 0...stream.count {
            for chunk in [1, 7, 4_096] {
                try compare(FaultySource(bytes: Array(stream[..<cut])), chunk: chunk, "cut \(cut)")
            }
            // 長さの申告は変わらず、途中から byte が返らない・読むと失敗する source。
            for mode in [FaultySource.Mode.failing, .missing] {
                for maximumRead in [Int.max, 3] {
                    try compare(FaultySource(bytes: stream, fault: cut, mode: mode, maximumRead: maximumRead),
                                chunk: 4_096, "\(mode) at \(cut)")
                }
            }
            // 宣言した圧縮長で切れる場合。先は source にあっても読まない。
            let reads = CallCountingByteSource(FaultySource(bytes: stream))
            let actual = try outcome(chunk: 4_096) {
                try SnappyFrameDecompressor(source: reads, compressedSize: UInt64(cut), limits: ReadLimits())
            }
            let reference = try outcome(chunk: 4_096) {
                try FrozenSnappyFrameDecompressor(source: FaultySource(bytes: stream), compressedSize: UInt64(cut),
                                                  limits: ReadLimits())
            }
            XCTAssertEqual(actual, reference, "size \(cut)")
            // 署名の検査だけは宣言長より先の 10 byte までを読むことがある。
            XCTAssertTrue(reads.readRanges.allSatisfy { $0.upperBound <= UInt64(max(cut, StreamBuilder.identifierCount)) })
        }
    }

    /// 窓を何度も満たす stream の途中で source が失敗しても、その前の chunk はすべて返す。
    func testSourceFailuresKeepEveryEarlierChunk() throws {
        var stream = StreamBuilder().identifier()
        var edges = [0, StreamBuilder.identifierCount]
        var random = Generator(state: 0x2026_1222_54)
        while stream.bytes.count < 2 * Self.window + 90_000 {
            switch random.int(5) {
            case 0: stream = stream.stored(noise(count: 65_536, seed: UInt64(stream.bytes.count)))
            case 1: stream = stream.compressed(period: noise(count: 1 + random.int(90), seed: 7), count: 65_536)
            case 2: stream = stream.skippable(0x90, count: random.int(40_000))
            case 3: stream = stream.identifier()
            default: stream = stream.stored(noise(count: 1 + random.int(3_000), seed: 8))
            }
            edges.append(stream.bytes.count)
        }
        var positions = Set(edges.flatMap { [$0 - 1, $0, $0 + 3, $0 + 4, $0 + 8] })
        positions.formUnion([Self.window - 1, Self.window, Self.window + 1, 2 * Self.window])
        for _ in 0..<12 { positions.insert(random.int(stream.bytes.count)) }
        XCTAssertTrue(try compare(stream.bytes, chunk: 65_536, "whole").output == stream.payload)
        for position in positions.sorted() where stream.bytes.indices.contains(position) {
            for mode in [FaultySource.Mode.failing, .missing] {
                let source = FaultySource(bytes: stream.bytes, fault: position, mode: mode,
                                          maximumRead: position % 2 == 0 ? .max : 5_000)
                try compare(source, chunk: 100_000, "\(mode) at \(position)")
                // 前半が読める二つの区間をまたぐ読み出しは、区間の境目より先の失敗で全体が throw する。
                let split = UInt64(position / 2 + 1)
                let joined = try ConcatenatedByteSource(segments: [
                    SourceSegment(source: source, offset: 0, length: split),
                    SourceSegment(source: source, offset: split, length: source.length - split)
                ], maximumLength: .max, label: "test")
                try compare(joined, chunk: 100_000, "joined, \(mode) at \(position)")
            }
        }
    }

    /// 壊れた stream でも出力・誤り・失敗した呼出しの buffer が変わらない。
    func testMutatedStreamsMatchTheFrozenDecoder() throws {
        let stream = smallStream()
        for index in stream.indices {
            for value in [stream[index] ^ 0x01, stream[index] ^ 0x80, 0x00, 0xFF] where value != stream[index] {
                var changed = stream
                changed[index] = value
                try compare(changed, chunk: 512, "byte \(index) = \(value)")
            }
        }
        var random = Generator(state: 0x2026_1222_55)
        for turn in 0..<4_000 {
            var changed = stream
            for _ in 0..<(1 + random.int(4)) { changed[random.int(changed.count)] = UInt8(random.int(256)) }
            if turn % 4 == 0 { changed.removeLast(random.int(changed.count)) }
            try compare(changed, chunk: [1, 13, 4_096][turn % 3], "mutation \(turn)")
        }
    }

    /// 一つの block の復号を直接比べる。妥当な block、その改変、でたらめな byte 列。
    func testArbitraryBlocksMatchTheFrozenDecoder() throws {
        var random = Generator(state: 0x2026_1222_56)
        for turn in 0..<20_000 {
            var block = randomBlock(using: &random)
            if turn % 4 == 1 { block[random.int(block.count)] = UInt8(random.int(256)) }
            if turn % 4 == 2 { block.removeLast(random.int(block.count)) }
            if turn % 4 == 3 { block = (0..<random.int(40)).map { _ in UInt8(random.int(256)) } }
            let maximum = [0, 60, 1_000, 65_536][random.int(4)]
            let actual = Result { try SnappyBlockDecoder.decode(block, maximumLength: maximum) }
            let expected = Result { try FrozenSnappyBlockDecoder.decode(block, maximumLength: maximum) }
            switch (actual, expected) {
            case (.success(let actual), .success(let expected)): XCTAssertEqual(actual, expected, "\(turn)")
            case (.failure(let actual), .failure(let expected)):
                XCTAssertEqual(actual as? KaitoError, try XCTUnwrap(expected as? KaitoError), "\(turn)")
            default: XCTFail("turn \(turn): \(actual), expected \(expected)")
            }
        }
    }

    // MARK: - 比較

    private struct Outcome: Equatable {
        var output: [UInt8] = []
        var error: String?
        /// 失敗した `read(into:)` に渡した buffer。誤りの前に書かれた byte も比べる。
        var failedBuffer: [UInt8] = []
        var finished = false
    }

    @discardableResult
    private func compare(_ bytes: [UInt8], chunk: Int, _ label: String,
                         file: StaticString = #filePath, line: UInt = #line) throws -> Outcome {
        try compare(FaultySource(bytes: bytes), chunk: chunk, label, file: file, line: line)
    }

    @discardableResult
    private func compare(_ source: any ByteSource, chunk: Int, _ label: String,
                         file: StaticString = #filePath, line: UInt = #line) throws -> Outcome {
        let reference = try outcome(chunk: chunk) {
            try FrozenSnappyFrameDecompressor(source: source, limits: ReadLimits())
        }
        let actual = try outcome(chunk: chunk) { try SnappyFrameDecompressor(source: source, limits: ReadLimits()) }
        // 長い出力を失敗の文言へ展開しない。
        XCTAssertEqual(actual.error, reference.error, label, file: file, line: line)
        XCTAssertTrue(actual == reference, "\(label): \(actual.output.count) byte, "
            + "expected \(reference.output.count) byte", file: file, line: line)
        return actual
    }

    private func outcome(chunk: Int, _ make: () throws -> any Decompressor) throws -> Outcome {
        var result = Outcome()
        let decoder: any Decompressor
        do { decoder = try make() } catch {
            result.error = "\(error)"
            return result
        }
        var buffer = [UInt8](repeating: 0xA5, count: chunk)
        while true {
            do {
                let count = try buffer.withUnsafeMutableBytes { try decoder.read(into: $0) }
                result.output += buffer[..<count]
                if count == 0 {
                    result.finished = decoder.isFinished
                    return result
                }
            } catch {
                result.error = "\(error)"
                result.failedBuffer = buffer
                result.finished = decoder.isFinished
                return result
            }
        }
    }

    // MARK: - 入力

    /// 全種類の chunk を並べた stream。最後は読み飛ばせない予約済みの chunk。
    private func smallStream() -> [UInt8] {
        StreamBuilder().identifier()
            .stored(noise(count: 20, seed: 9))
            .skippable(0xFE, count: 9)
            .compressed(period: Array("abc".utf8), count: 150)
            .stored([])
            .identifier()
            .skippable(0x80, count: 0)
            .compressed(period: noise(count: 17, seed: 10), count: 40)
            .chunk(0x00, body: [0], uncompressed: [])
            .stored(noise(count: 3, seed: 11))
            .chunk(0x02, body: [1, 2, 3, 4], uncompressed: [])
            .bytes
    }

    private func noise(count: Int, seed: UInt64) -> [UInt8] {
        var random = Generator(state: seed &* 0x9E37_79B9_7F4A_7C15 | 1)
        return (0..<count).map { _ in UInt8(random.int(256)) }
    }

    /// literal と三種の copy を混ぜた block。copy の長さと距離は範囲の端に寄せる。
    private func randomBlock(using random: inout Generator) -> [UInt8] {
        var body: [UInt8] = []
        var produced = 0
        for _ in 0..<(1 + random.int(12)) {
            if produced == 0 || random.int(3) == 0 {
                let count = [1, 15, 16, 17, 60, 61, 300][random.int(7)]
                body += count <= 60 ? [UInt8((count - 1) << 2)] : [0xF4, UInt8((count - 1) & 255), UInt8((count - 1) >> 8)]
                for _ in 0..<count { body.append(UInt8(random.int(256))) }
                produced += count
                continue
            }
            let distance = min(produced, [1, 2, 7, 8, 15, 16, 17, 64, produced][random.int(9)])
            if distance < 2_048, random.int(2) == 0 {
                let count = 4 + random.int(8)
                body += [UInt8((distance >> 8) << 5 | (count - 4) << 2 | 1), UInt8(distance & 255)]
                produced += count
            } else {
                let count = 1 + random.int(64), long = random.int(4) == 0
                body += [UInt8((count - 1) << 2 | (long ? 3 : 2)), UInt8(distance & 255), UInt8(distance >> 8)]
                if long { body += [0, 0] }
                produced += count
            }
        }
        return StreamBuilder.varint(produced) + body
    }

    private struct StreamBuilder {
        static let identifierCount = SnappyFrameDecompressor.streamIdentifier.count
        var bytes: [UInt8] = []
        var payload: [UInt8] = []

        static func varint(_ value: Int) -> [UInt8] {
            var value = value, result: [UInt8] = []
            repeat {
                result.append(UInt8(value & 0x7F) | (value > 0x7F ? 0x80 : 0))
                value >>= 7
            } while value != 0
            return result
        }

        func identifier() -> StreamBuilder {
            var result = self
            result.bytes += SnappyFrameDecompressor.streamIdentifier
            return result
        }

        func skippable(_ type: UInt8, count: Int) -> StreamBuilder {
            appending(type, body: [UInt8](repeating: 0x00, count: count), payload: [])
        }

        func stored(_ data: [UInt8]) -> StreamBuilder { chunk(0x01, body: data, uncompressed: data) }

        /// 一周期の literal と、その周期を距離とする copy の列。
        func compressed(period: [UInt8], count: Int) -> StreamBuilder {
            precondition(count >= period.count && (1...256).contains(period.count))
            var raw = Self.varint(count) + [0xF0, UInt8(period.count - 1)] + period
            var produced = period.count
            while produced < count {
                let length = min(64, count - produced)
                raw += [UInt8((length - 1) << 2 | 2), UInt8(period.count & 255), UInt8(period.count >> 8)]
                produced += length
            }
            return chunk(0x00, body: raw, uncompressed: (0..<count).map { period[$0 % period.count] })
        }

        /// 正しい masked CRC-32C を付けた data chunk。
        func chunk(_ type: UInt8, body: [UInt8], uncompressed: [UInt8]) -> StreamBuilder {
            let crc = SnappyFrameDecompressor.maskedCRC32C(uncompressed)
            return appending(type, body: (0..<4).map { UInt8(truncatingIfNeeded: crc >> ($0 * 8)) } + body,
                             payload: uncompressed)
        }

        private func appending(_ type: UInt8, body: [UInt8], payload: [UInt8]) -> StreamBuilder {
            var result = self
            result.bytes += [type, UInt8(body.count & 255), UInt8(body.count >> 8 & 255), UInt8(body.count >> 16)] + body
            result.payload += payload
            return result
        }
    }

    /// `fault` の byte を含む読み出しが失敗する、またはそこから先の byte が返らない source。
    private struct FaultySource: ByteSource {
        enum Mode { case failing, missing }
        struct Failure: Error {}

        let bytes: [UInt8]
        var fault = Int.max
        var mode = Mode.failing
        var maximumRead = Int.max
        var length: UInt64 { UInt64(bytes.count) }

        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            guard !buffer.isEmpty, offset < length else { return 0 }
            let start = Int(offset)
            var end = start + min(buffer.count, maximumRead, bytes.count - start)
            let failing = (start..<end).contains(fault)
            if failing { end = fault }
            if mode == .missing, start > fault { return 0 }
            // 失敗する読み出しも、手前の byte は buffer へ書いてから throw する。
            buffer.copyBytes(from: bytes[start..<end])
            if failing, mode == .failing { throw Failure() }
            return end - start
        }
    }

    private struct Generator {
        var state: UInt64
        mutating func int(_ upperBound: Int) -> Int {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Int(state % UInt64(upperBound))
        }
    }
}

// MARK: - 変更前の decoder

/// 入力窓を入れる前の `SnappyFrameDecompressor`。chunk の header と本体を一つずつ source から読む。
/// 出力・誤り・source の失敗との前後関係の基準で、試験だけが使う。
private final class FrozenSnappyFrameDecompressor: Decompressor {
    /// 必須の 10 byte stream identifier chunk: `0xFF 0x06 0x00 0x00 "sNaPpY"`。
    static let streamIdentifier: [UInt8] = [0xFF, 0x06, 0x00, 0x00, 0x73, 0x4E, 0x61, 0x50, 0x70, 0x59]
    static let maxUncompressedChunkSize = 65_536
    /// 圧縮 chunk の上限。raw Snappy の要素はどれも 1 byte 以上を出力し、1 出力 byte あたり最も長いのは
    /// 長さを 4 byte で書いた 1 byte の literal（tag 1 + 長さ 4 + data 1 = 6 byte）。65536 byte に展開される
    /// 妥当な block は varint 5 byte + 6 × 65536 byte を超えないので、これに 4 byte の CRC を足した長さより
    /// 長い chunk は必ず不正。
    private static let maxCompressedChunkLength = 4 + 5 + 6 * maxUncompressedChunkSize

    /// 先頭は必ず stream identifier chunk（framing_format.txt 4.1）。署名と違えば unsupportedFormat、
    /// 署名の途中で切れていれば truncated。
    static func validateHeader(source: any ByteSource, offset: UInt64 = 0) throws {
        guard source.length > offset else { throw KaitoError.truncated }
        let remaining = try Checked.sub(source.length, offset)
        let count = Int(min(remaining, UInt64(streamIdentifier.count)))
        let head = try readByteRange(source: source, offset: offset, count: count)
        guard head.elementsEqual(streamIdentifier.prefix(count)) else { throw KaitoError.unsupportedFormat }
        guard count == streamIdentifier.count else { throw KaitoError.truncated }
    }

    private let source: any ByteSource
    private let endOffset: UInt64
    private var cursor: UInt64
    /// 取消し確認の間隔にだけ使う。stream 全体の chunk 数は制限しない（各 chunk は 4 byte 以上を
    /// 消費するので入力長で止まり、出力は EntryStream の entry 上限と展開予算が抑える）。
    private var chunkCount: Int = 0
    private var pending: [UInt8] = []
    private var pendingOffset: Int = 0
    private(set) var isFinished = false

    init(source: any ByteSource, offset: UInt64 = 0, compressedSize: UInt64? = nil, limits: ReadLimits) throws {
        let size = try compressedSize ?? Checked.sub(source.length, offset)
        let end = try Checked.add(offset, size)
        guard end <= source.length else { throw KaitoError.truncated }
        try Self.validateHeader(source: source, offset: offset)
        self.source = source
        self.endOffset = end
        self.cursor = offset
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !isFinished else { return 0 }
        var total = 0
        while total < buffer.count {
            if pendingOffset < pending.count {
                let n = min(buffer.count - total, pending.count - pendingOffset)
                pending.withUnsafeBytes { src in
                    buffer.baseAddress!.advanced(by: total)
                        .copyMemory(from: src.baseAddress!.advanced(by: pendingOffset), byteCount: n)
                }
                pendingOffset += n
                total += n
                if pendingOffset == pending.count {
                    pending.removeAll(keepingCapacity: true)
                    pendingOffset = 0
                }
                continue
            }
            if cursor >= endOffset {
                isFinished = true
                break
            }
            try decodeNextChunk()
        }
        return total
    }

    private func decodeNextChunk() throws {
        while cursor < endOffset {
            try checkCancellation(every: chunkCount)
            chunkCount &+= 1
            guard try Checked.add(cursor, 4) <= endOffset else { throw KaitoError.truncated }
            let header = try readByteRange(source: source, offset: cursor, count: 4)
            let chunkType = header[0]
            let chunkLength = Int(header[1]) | (Int(header[2]) << 8) | (Int(header[3]) << 16)
            cursor = try Checked.add(cursor, 4)
            guard try Checked.add(cursor, UInt64(chunkLength)) <= endOffset else { throw KaitoError.truncated }

            switch chunkType {
            case 0xFF:
                // Stream identifier（先頭および連結 stream の区切り）
                guard chunkLength == 6 else { throw KaitoError.malformed("Snappy stream identifier length is invalid") }
                let id = try readByteRange(source: source, offset: cursor, count: 6)
                guard id == Array(Self.streamIdentifier[4..<10]) else {
                    throw KaitoError.malformed("Snappy stream identifier payload is invalid")
                }
                cursor = try Checked.add(cursor, 6)

            case 0x00:
                // Compressed data chunk
                guard chunkLength >= 4 else { throw KaitoError.malformed("Snappy compressed chunk is too short") }
                guard chunkLength <= Self.maxCompressedChunkLength else {
                    throw KaitoError.malformed("Snappy compressed chunk exceeds framing limit")
                }
                let raw = try readByteRange(source: source, offset: cursor, count: chunkLength)
                cursor = try Checked.add(cursor, UInt64(chunkLength))
                let expectedMaskedCRC = LittleEndian.uint32(raw, at: 0)
                let decoded = try raw.withUnsafeBufferPointer { chunk in
                    try FrozenSnappyBlockDecoder.decode(
                        UnsafeBufferPointer(rebasing: chunk[4...]),
                        maximumLength: Self.maxUncompressedChunkSize
                    )
                }
                let actualMaskedCRC = Self.maskedCRC32C(decoded)
                guard actualMaskedCRC == expectedMaskedCRC else {
                    throw KaitoError.checksumMismatch(entry: 0)
                }
                if !decoded.isEmpty {
                    pending = decoded
                    pendingOffset = 0
                    return
                }

            case 0x01:
                // Uncompressed data chunk
                guard chunkLength >= 4 else { throw KaitoError.malformed("Snappy uncompressed chunk is too short") }
                let payloadLength = chunkLength - 4
                guard payloadLength <= Self.maxUncompressedChunkSize else {
                    throw KaitoError.malformed("Snappy uncompressed chunk exceeds 65536 bytes")
                }
                let raw = try readByteRange(source: source, offset: cursor, count: chunkLength)
                cursor = try Checked.add(cursor, UInt64(chunkLength))
                let expectedMaskedCRC = LittleEndian.uint32(raw, at: 0)
                let actualMaskedCRC = raw.withUnsafeBufferPointer {
                    Self.maskedCRC32C(UnsafeBufferPointer(rebasing: $0[4...]))
                }
                guard actualMaskedCRC == expectedMaskedCRC else {
                    throw KaitoError.checksumMismatch(entry: 0)
                }
                if payloadLength > 0 {
                    pending = raw
                    pendingOffset = 4
                    return
                }

            case 0x80...0xFE:
                // Padding (0xFE) と予約済みの読み飛ばせる chunk (0x80...0xFD)。中身は読まない。
                cursor = try Checked.add(cursor, UInt64(chunkLength))

            default:
                // Reserved unskippable chunks (0x02...0x7F)
                throw KaitoError.unsupportedMethod(String(format: "Snappy chunk 0x%02X", chunkType))
            }
        }
        isFinished = true
    }

    // CRC-32C (Castagnoli) + Snappy framing mask
    static func maskedCRC32C(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBufferPointer { maskedCRC32C($0) }
    }

    static func maskedCRC32C(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        let crc = CRC32C.checksum(bytes)
        return ((crc >> 15) | (crc << 17)) &+ 0xA282_EAD8
    }
}

/// 展開後の長さちょうどの配列へ書く、変更前の `SnappyBlockDecoder`。
private enum FrozenSnappyBlockDecoder {
    static func decode(_ input: [UInt8], maximumLength: Int) throws -> [UInt8] {
        try input.withUnsafeBufferPointer { try decode($0, maximumLength: maximumLength) }
    }

    static func decode(_ input: UnsafeBufferPointer<UInt8>, maximumLength: Int) throws -> [UInt8] {
        // 先頭の varint: 展開後の長さ。仕様の上限は 2^32 - 1 なので 5 byte まで。
        var cursor = 0
        var declared: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard cursor < input.count else { throw KaitoError.truncated }
            let byte = input[cursor]
            cursor += 1
            declared |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { break }
            shift += 7
            guard shift < 35 else { throw KaitoError.malformed("Snappy varint overflow") }
        }
        guard declared <= UInt64(UInt32.max) else { throw KaitoError.malformed("Snappy varint overflow") }
        guard declared <= UInt64(max(0, maximumLength)) else {
            throw KaitoError.malformed("Snappy block exceeds maximum uncompressed length")
        }
        let targetLength = Int(declared)
        guard targetLength > 0 else {
            // 要素はどれも 1 byte 以上を出力するので、長さ 0 の block に要素は置けない。
            guard cursor == input.count else { throw KaitoError.malformed("Snappy literal exceeds declared length") }
            return []
        }
        guard let inputBase = input.baseAddress else { throw KaitoError.truncated }

        return try [UInt8](unsafeUninitializedCapacity: targetLength) { output, initializedCount in
            var produced = 0
            defer { initializedCount = produced }
            guard let out = output.baseAddress else { throw KaitoError.malformed("Snappy output has no storage") }
            while cursor < input.count {
                let tag = inputBase[cursor]
                cursor &+= 1
                let length: Int
                let offset: Int
                switch tag & 0x03 {
                case 0:
                    // Literal: 長さ - 1 が tag の上位 6 bit。60...63 なら後続 1...4 byte の little-endian 値。
                    var lengthMinusOne = Int(tag >> 2)
                    if lengthMinusOne >= 60 {
                        let extraBytes = lengthMinusOne - 59
                        guard input.count &- cursor >= extraBytes else { throw KaitoError.truncated }
                        var value = 0
                        for index in 0..<extraBytes {
                            value |= Int(inputBase[cursor &+ index]) << (8 &* index)
                        }
                        cursor &+= extraBytes
                        lengthMinusOne = value
                    }
                    guard lengthMinusOne < targetLength &- produced else {
                        throw KaitoError.malformed("Snappy literal exceeds declared length")
                    }
                    let literalLength = lengthMinusOne &+ 1
                    guard input.count &- cursor >= literalLength else { throw KaitoError.truncated }
                    if literalLength <= 16, targetLength &- produced >= 16, input.count &- cursor >= 16 {
                        memcpy(out + produced, inputBase + cursor, 16)
                    } else {
                        memcpy(out + produced, inputBase + cursor, literalLength)
                    }
                    cursor &+= literalLength
                    produced &+= literalLength
                    continue

                case 1:
                    // Copy with 1-byte offset: 長さ 4...11、offset は tag の上位 3 bit + 1 byte。
                    guard cursor < input.count else { throw KaitoError.truncated }
                    length = Int((tag >> 2) & 0x07) + 4
                    offset = (Int(tag >> 5) << 8) | Int(inputBase[cursor])
                    cursor &+= 1

                case 2:
                    // Copy with 2-byte offset: 長さ 1...64。
                    guard input.count &- cursor >= 2 else { throw KaitoError.truncated }
                    length = Int(tag >> 2) + 1
                    offset = Int(UInt16(littleEndian: UnsafeRawPointer(inputBase + cursor).loadUnaligned(as: UInt16.self)))
                    cursor &+= 2

                default:
                    // Copy with 4-byte offset: 長さ 1...64。
                    guard input.count &- cursor >= 4 else { throw KaitoError.truncated }
                    length = Int(tag >> 2) + 1
                    offset = Int(UInt32(littleEndian: UnsafeRawPointer(inputBase + cursor).loadUnaligned(as: UInt32.self)))
                    cursor &+= 4
                }
                guard offset > 0, offset <= produced else {
                    throw KaitoError.malformed("Snappy match offset out of bounds")
                }
                guard length <= targetLength &- produced else {
                    throw KaitoError.malformed("Snappy match exceeds declared length")
                }
                let target = out + produced
                let source = UnsafePointer(target - offset)
                if offset >= 16, targetLength &- produced >= 64 {
                    memcpy(target, source, 16)
                    if length > 16 {
                        memcpy(target + 16, source + 16, 16)
                        if length > 32 {
                            memcpy(target + 32, source + 32, 16)
                            memcpy(target + 48, source + 48, 16)
                        }
                    }
                } else if offset == 1 {
                    if length == 64 {
                        memset(target, Int32(source[0]), 64)
                    } else {
                        memset(target, Int32(source[0]), length)
                    }
                } else if offset >= length {
                    copyLZSpan(from: source, to: target, count: length)
                } else {
                    var copied = 0
                    while copied < length {
                        let batch = min(offset &+ copied, length &- copied)
                        copyLZSpan(from: source, to: target.advanced(by: copied), count: batch)
                        copied &+= batch
                    }
                }
                produced &+= length
            }
            guard produced == targetLength else {
                throw KaitoError.malformed("Snappy decoded size does not match declared length")
            }
        }
    }
}
