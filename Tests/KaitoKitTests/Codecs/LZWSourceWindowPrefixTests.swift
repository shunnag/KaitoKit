import Foundation
@testable import KaitoKit
import XCTest

/// `.Z` の入力を窓で読んでも、code の一組（幅と同じ byte 数）ずつ読む変更前の decoder と同じ位置まで復号し、
/// 同じ誤りになることを確かめる。包んだ source と分割巻が対象。
final class LZWSourceWindowPrefixTests: XCTestCase {
    private static let window = 64 * 1_024

    /// 9 bit の literal だけの stream では、失敗する byte より前に終わる組の 8 byte ずつが必ず出る。
    func testFailurePositionDecidesTheExactPrefix() throws {
        let payload = noise(count: 4_000, seed: 1)
        let stream = LZWStreamWriter.literals(payload)
        for fault in 3..<(3 + 9 * 24) {
            for mode in [FaultySource.Mode.failing, .missing] {
                let source = FaultySource(bytes: stream, fault: fault, mode: mode)
                let result = try outcome(LZWDecoder(source: source), chunk: 1)
                XCTAssertEqual(result.output, Array(payload[..<((fault - 3) / 9 * 8)]), "\(mode) at \(fault)")
                XCTAssertEqual(result.error, mode == .failing ? "Failure()" : "\(KaitoError.truncated)")
            }
        }
    }

    func testFailingWrappedAndSplitSourcesMatchTheFrozenDecoder() throws {
        let payload = mixedPayload()
        let stream = try LZWStreamWriter.encode(payload, maximumBits: 16, clearAt: [20_000])
        XCTAssertGreaterThan(stream.count, Self.window + 8_192)
        XCTAssertTrue(try outcome(LZWDecoder(source: FaultySource(bytes: stream)), chunk: 65_536).output == payload)

        var random = Generator(state: 0x2026_1222_88)
        var positions = Set(3..<40)
        // header の 3 byte の後ろから窓が始まる。窓の終わりの前後と、末尾の欠けた組の前後。
        for edge in [Self.window, Self.window + 3, stream.count - 1] { positions.formUnion(edge - 3...edge + 3) }
        for _ in 0..<16 { positions.insert(random.int(stream.count)) }
        for fault in positions.sorted() where fault < stream.count {
            for mode in [FaultySource.Mode.failing, .missing] {
                let faulty = FaultySource(bytes: stream, fault: fault, mode: mode,
                                          maximumRead: fault % 3 == 0 ? 1_000 : .max)
                let label = "\(mode) at \(fault)"
                try compare(BoundedByteSource(source: faulty, baseOffset: 0, length: faulty.length), label)
                // 境目より後ろの失敗でも、二つの区間をまたぐ読み出しは全体が throw する。
                try compare(joined(faulty, at: UInt64(max(4, fault - random.int(min(fault, 30) + 1)))), label)
            }
        }
    }

    /// 幅の変更と CLEAR は組の残りを捨てる。窓の終わりにまたがる組も含め、全位置で切っても変わらない。
    func testTruncatedStreamsMatchTheFrozenDecoder() throws {
        let payload = Array(mixedPayload().prefix(3_000))
        for maximumBits in [9, 10, 12, 16] {
            let stream = try LZWStreamWriter.encode(payload, maximumBits: maximumBits, clearAt: [700, 701, 1_500])
            XCTAssertEqual(try outcome(LZWDecoder(source: FaultySource(bytes: stream)), chunk: 999).output, payload)
            for cut in 3...stream.count where cut < 60 || cut % 61 == 0 || cut > stream.count - 40 {
                for maximumRead in [Int.max, 5] {
                    try compare(FaultySource(bytes: Array(stream[..<cut]), maximumRead: maximumRead), "cut \(cut)")
                }
                // 宣言した圧縮長の外は source にあっても読まない。
                let counted = CallCountingByteSource(FaultySource(bytes: [0x55] + stream))
                let decoder = try LZWDecoder(source: counted, offset: 1, compressedSize: UInt64(cut))
                let reference = try FrozenLZWDecoder(source: FaultySource(bytes: [0x55] + stream), offset: 1,
                                                     compressedSize: UInt64(cut))
                XCTAssertEqual(try outcome(decoder, chunk: 512), try outcome(reference, chunk: 512), "size \(cut)")
                XCTAssertTrue(counted.readRanges.allSatisfy { $0.upperBound <= UInt64(cut) + 1 }, "size \(cut)")
            }
        }
    }

    func testMutatedStreamsMatchTheFrozenDecoder() throws {
        let stream = try LZWStreamWriter.encode(Array(mixedPayload().prefix(2_500)), maximumBits: 11, clearAt: [900])
        var random = Generator(state: 0x2026_1222_89)
        for turn in 0..<1_500 {
            var changed = stream
            for _ in 0..<(1 + random.int(3)) { changed[3 + random.int(changed.count - 3)] = UInt8(random.int(256)) }
            try compare(FaultySource(bytes: changed), chunk: [1, 100, 4_096][turn % 3], "mutation \(turn)")
        }
    }

    /// `.Z.001` からの分割巻。巻の境目は組と窓の途中に置く。
    func testSplitVolumeSetDecodesToThePayloadDigest() throws {
        let payload = mixedPayload()
        let stream = try LZWStreamWriter.encode(payload, maximumBits: 16, clearAt: [20_000])
        let directory = try TestFixtures.makeTemporaryDirectory(label: "lzw-split")
        defer { try? FileManager.default.removeItem(at: directory) }
        for (index, boundaries) in [[1_000], [4, 5], [Self.window + 1, Self.window + 9], [30_001, 60_001]].enumerated() {
            let stem = "set\(index).bin.Z"
            var start = 0
            for (number, end) in (boundaries + [stream.count]).enumerated() {
                try Data(stream[start..<end]).write(
                    to: directory.appendingPathComponent(stem + String(format: ".%03d", number + 1)))
                start = end
            }
            let reader = try ArchiveReader.open(url: directory.appendingPathComponent(stem + ".001"))
            XCTAssertEqual(reader.format, .compress)
            XCTAssertEqual(reader.entries.count, 1)
            XCTAssertEqual(try reader.read(reader.entries[0]).sha256Hex, Data(payload).sha256Hex, stem)
        }
    }

    /// 包んだ source も 64 KiB ずつ読み、読んだ byte を読み直さない。変更前は code の一組ずつ読んでいた。
    func testWrappedSourcesAreReadInWindowSizedRequests() throws {
        let payload = mixedPayload()
        let stream = try LZWStreamWriter.encode(payload, maximumBits: 16, clearAt: [20_000])
        let counted = CallCountingByteSource(FaultySource(bytes: stream))
        let wrapped = try BoundedByteSource(source: counted, baseOffset: 0, length: counted.length)
        XCTAssertTrue(try outcome(LZWDecoder(source: wrapped), chunk: 65_536).output == payload)
        // 窓に残って前へ移るのは一組（16 byte）より短い。ほかに header で 1 回読む。
        XCTAssertLessThanOrEqual(counted.readCount, 2 + stream.count / (Self.window - 16))
        XCTAssertEqual(counted.readBytes, stream.count)
    }

    // MARK: - 比較

    private struct Outcome: Equatable {
        var output: [UInt8] = []
        var error: String?
        /// 失敗した `read(into:)` に渡した buffer。誤りの前に書かれた byte も比べる。
        var failedBuffer: [UInt8] = []
        var finished = false
    }

    private func compare(_ source: any ByteSource, chunk: Int = 4_096, _ label: String,
                         file: StaticString = #filePath, line: UInt = #line) throws {
        let reference = try outcome(FrozenLZWDecoder(source: source), chunk: chunk)
        let actual = try outcome(LZWDecoder(source: source), chunk: chunk)
        // 長い出力を失敗の文言へ展開しない。
        XCTAssertEqual(actual.error, reference.error, label, file: file, line: line)
        XCTAssertTrue(actual == reference, "\(label): \(actual.output.count) byte, "
            + "expected \(reference.output.count) byte", file: file, line: line)
    }

    private func outcome(_ decoder: any Decompressor, chunk: Int) throws -> Outcome {
        var result = Outcome()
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

    private func joined(_ source: any ByteSource, at offset: UInt64) throws -> ConcatenatedByteSource {
        try ConcatenatedByteSource(segments: [
            SourceSegment(source: source, offset: 0, length: offset),
            SourceSegment(source: source, offset: offset, length: source.length - offset)
        ], maximumLength: .max, label: "test")
    }

    // MARK: - 入力

    /// 縮む区間と縮まない区間を並べ、幅 9〜16 の全部と長い phrase を使う。
    private func mixedPayload() -> [UInt8] {
        noise(count: 52_000, seed: 2) + [UInt8](repeating: 0x41, count: 9_000)
            + (0..<30_000).map { UInt8(truncatingIfNeeded: $0 &* 73 &+ $0 / 251) }
    }

    private func noise(count: Int, seed: UInt64) -> [UInt8] {
        var random = Generator(state: seed &* 0x9E37_79B9_7F4A_7C15 | 1)
        return (0..<count).map { _ in UInt8(random.int(256)) }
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

/// 公開されている UNIX compress の規則だけで書いた、block mode の試験用 writer。
///
/// code は幅ごとに 8 個で一組（幅と同じ byte 数）とし、幅の変更と CLEAR の後は組の残りを 0 で埋める。
private struct LZWStreamWriter {
    private var bytes: [UInt8]
    private var group: [Int] = []
    private let maximumBits: Int
    private var width = 9
    /// 復号側が次に登録する code。最初の code と CLEAR の直後の code は登録を伴わない。
    private var next = 257
    private var hasPrevious = false

    private init(maximumBits: Int) {
        self.maximumBits = maximumBits
        bytes = [0x1F, 0x9D, 0x80 | UInt8(maximumBits)]
    }

    /// 幅が 9 bit のまま変わらない、literal だけの stream。
    static func literals(_ payload: [UInt8]) -> [UInt8] {
        var writer = LZWStreamWriter(maximumBits: 9)
        for byte in payload { writer.emit(Int(byte)) }
        return writer.finished()
    }

    /// `clearAt` の位置の byte の前で辞書を捨てる。
    static func encode(_ payload: [UInt8], maximumBits: Int, clearAt: Set<Int>) throws -> [UInt8] {
        var writer = LZWStreamWriter(maximumBits: maximumBits)
        var dictionary: [Int: Int] = [:]
        var nextCode = 257
        var prefix: Int?
        for (index, byte) in payload.enumerated() {
            if clearAt.contains(index), let code = prefix {
                writer.emit(code)
                writer.clear()
                dictionary = [:]
                nextCode = 257
                prefix = nil
            }
            guard let current = prefix else {
                prefix = Int(byte)
                continue
            }
            let key = current << 8 | Int(byte)
            if let code = dictionary[key] {
                prefix = code
                continue
            }
            writer.emit(current)
            if nextCode < 1 << maximumBits {
                dictionary[key] = nextCode
                nextCode += 1
            }
            prefix = Int(byte)
        }
        if let prefix { writer.emit(prefix) }
        return writer.finished()
    }

    private mutating func emit(_ code: Int) {
        widenIfNeeded()
        append(code)
        if hasPrevious, next < 1 << maximumBits { next += 1 }
        hasPrevious = true
    }

    private mutating func clear() {
        widenIfNeeded()
        append(256)
        flush(padded: true)
        width = 9
        next = 257
        hasPrevious = false
    }

    private mutating func widenIfNeeded() {
        guard width < maximumBits, next == 1 << width else { return }
        flush(padded: true)
        width += 1
    }

    private mutating func append(_ code: Int) {
        group.append(code)
        if group.count == 8 { flush(padded: true) }
    }

    private mutating func flush(padded: Bool) {
        guard !group.isEmpty else { return }
        var packed = [UInt8](repeating: 0, count: width)
        for (index, code) in group.enumerated() {
            for bit in 0..<width where code >> bit & 1 != 0 {
                packed[(index * width + bit) >> 3] |= 1 << UInt8((index * width + bit) & 7)
            }
        }
        bytes += packed[..<(padded ? width : (group.count * width + 7) / 8)]
        group = []
    }

    private mutating func finished() -> [UInt8] {
        flush(padded: false)
        return bytes
    }
}

// MARK: - 変更前の decoder

/// 入力窓を全 source に使う前の `LZWDecoder`。file と memory は 64 KiB、それ以外は code の一組ずつ読む。
/// 出力・誤り・source の失敗との前後関係の基準で、試験だけが使う。
private final class FrozenLZWDecoder: Decompressor {
    private static let clearCode = 256

    private struct CodeReader {
        let source: any ByteSource
        let endOffset: UInt64
        var sourceOffset: UInt64
        var width: Int = 9
        var block: [UInt8] = []
        var groupEnd = 0
        var bitOffset = 0

        mutating func setWidth(_ newWidth: Int) throws {
            guard (9...16).contains(newWidth) else {
                throw KaitoError.malformed("invalid UNIX compress code width")
            }
            width = newWidth
            bitOffset = groupEnd * 8
        }

        private mutating func advanceGroup() throws -> Bool {
            guard sourceOffset < endOffset else { return false }
            let remaining = try Checked.toInt(try Checked.sub(endOffset, sourceOffset))
            let count = min(width, remaining)
            if block.count - groupEnd < count {
                let capacity = source is FileByteSource || source is DataByteSource ? 64 * 1024 : count
                block = try readByteRange(source: source, offset: sourceOffset, count: min(remaining, capacity))
                groupEnd = 0
            }
            bitOffset = groupEnd * 8
            groupEnd += count
            sourceOffset = try Checked.add(sourceOffset, UInt64(count))
            return count * 8 >= width
        }

        mutating func nextCode() throws -> Int? {
            if bitOffset + width > groupEnd * 8 {
                guard try advanceGroup() else { return nil }
            }
            let index = bitOffset >> 3
            let shift = bitOffset & 7
            var bits = Int(block[index]) | (Int(block[index + 1]) << 8)
            if shift + width > 16 { bits |= Int(block[index + 2]) << 16 }
            bitOffset += width
            return (bits >> shift) & ((1 << width) - 1)
        }
    }

    private struct Phrase {
        let prefix: UInt16
        let length: UInt16
        let first: UInt8
        let last: UInt8
    }

    private let maximumBits: Int
    private let maximumCodeCount: Int
    private let blockMode: Bool
    private let firstDictionaryCode: Int
    private var codeReader: CodeReader
    private var phrases: [Phrase]
    private var nextDictionaryCode: Int
    private var previousCode: Int?
    private var pending: [UInt8] = []
    private var pendingOffset = 0
    private var finished = false

    init(source: any ByteSource, offset: UInt64 = 0, compressedSize: UInt64? = nil) throws {
        let size: UInt64
        if let compressedSize {
            size = compressedSize
        } else {
            size = try Checked.sub(source.length, offset)
        }
        let end = try Checked.add(offset, size)
        guard end <= source.length else { throw KaitoError.truncated }
        guard size >= 3 else { throw KaitoError.truncated }
        let header = try readByteRange(source: source, offset: offset, count: 3)
        guard header[0] == 0x1f, header[1] == 0x9d else {
            throw KaitoError.unsupportedFormat
        }
        let flags = header[2]
        guard flags & 0x60 == 0 else {
            throw KaitoError.malformed("UNIX compress header uses reserved flags")
        }

        // Validate maxbits before using it in a shift or allocation.
        let maximumBits = Int(flags & 0x1f)
        guard (9...16).contains(maximumBits) else {
            throw KaitoError.malformed("UNIX compress maxbits is outside 9...16")
        }
        let maximumCodeCount = 1 << maximumBits
        let blockMode = flags & 0x80 != 0
        let firstDictionaryCode = blockMode ? Self.clearCode + 1 : Self.clearCode

        self.maximumBits = maximumBits
        self.maximumCodeCount = maximumCodeCount
        self.blockMode = blockMode
        self.firstDictionaryCode = firstDictionaryCode
        self.codeReader = CodeReader(
            source: source,
            endOffset: end,
            sourceOffset: try Checked.add(offset, 3)
        )
        self.phrases = Array(repeating: Phrase(prefix: 0, length: 0, first: 0, last: 0), count: maximumCodeCount)
        self.nextDictionaryCode = firstDictionaryCode
    }

    var isFinished: Bool { finished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !finished else { return 0 }
        var produced = 0
        if pendingOffset < pending.count {
            produced = min(buffer.count, pending.count - pendingOffset)
            pending.withUnsafeBytes { bytes in
                buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[pendingOffset..<(pendingOffset + produced)]))
            }
            pendingOffset += produced
            if produced == buffer.count { return produced }
        }

        var reader = codeReader
        var previous = previousCode
        var next = nextDictionaryCode
        defer {
            codeReader = reader
            previousCode = previous
            nextDictionaryCode = next
        }
        try phrases.withUnsafeMutableBufferPointer { table in
            while produced < buffer.count {
                if reader.width < maximumBits, next == 1 << reader.width {
                    try reader.setWidth(reader.width + 1)
                }
                guard let code = try reader.nextCode() else {
                    finished = true
                    break
                }
                if blockMode, code == Self.clearCode {
                    try reader.setWidth(9)
                    next = firstDictionaryCode
                    previous = nil
                    continue
                }
                guard code < 256 || previous != nil else {
                    throw KaitoError.malformed("UNIX compress stream does not start with a literal")
                }
                guard code <= next, code < maximumCodeCount else {
                    throw KaitoError.malformed("UNIX compress dictionary code is not defined")
                }
                let extendsPrevious = code == next
                if let prefix = previous, next < maximumCodeCount {
                    let length = prefix < 256 ? 1 : table[prefix].length
                    let first = prefix < 256 ? UInt8(prefix) : table[prefix].first
                    let last = code == next ? first : (code < 256 ? UInt8(code) : table[code].first)
                    table[next] = Phrase(prefix: UInt16(prefix), length: length + 1, first: first, last: last)
                    next += 1
                }
                previous = code
                if code < 256 {
                    buffer[produced] = UInt8(code)
                    produced += 1
                    continue
                }
                let length = Int(table[code].length)
                if length <= buffer.count - produced {
                    if extendsPrevious, produced >= length - 1 {
                        let start = produced - (length - 1)
                        UnsafeMutableRawBufferPointer(rebasing: buffer[produced...]).copyMemory(
                            from: UnsafeRawBufferPointer(rebasing: buffer[start..<produced]))
                        buffer[produced + length - 1] = table[code].last
                    } else {
                        Self.expand(code, table: table, into: buffer, end: produced + length)
                    }
                    produced += length
                } else {
                    if pending.count < length {
                        pending = [UInt8](repeating: 0, count: max(length, min(pending.count * 2, maximumCodeCount)))
                    }
                    pending.withUnsafeMutableBytes { bytes in
                        Self.expand(code, table: table, into: bytes, end: bytes.count)
                        let start = bytes.count - length
                        pendingOffset = start + (buffer.count - produced)
                        UnsafeMutableRawBufferPointer(rebasing: buffer[produced...]).copyMemory(
                            from: UnsafeRawBufferPointer(rebasing: bytes[start..<pendingOffset]))
                    }
                    produced = buffer.count
                }
            }
        }
        return produced
    }

    private static func expand(_ code: Int, table: UnsafeMutableBufferPointer<Phrase>,
                               into output: UnsafeMutableRawBufferPointer, end: Int) {
        var cursor = code
        var position = end - 1
        while cursor >= 256 {
            let phrase = table[cursor]
            output[position] = phrase.last
            cursor = Int(phrase.prefix)
            position -= 1
        }
        output[position] = UInt8(cursor)
    }
}
