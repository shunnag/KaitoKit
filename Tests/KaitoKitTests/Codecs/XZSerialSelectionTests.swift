internal import Foundation
@_spi(TarEditLayout) @testable internal import KaitoKit
internal import Synchronization
internal import XCTest
internal import zlib

/// container の中の XZ を直列で読む経路（pbzx・xar・ZIP method 95・UDIF）は、`XZDecompressor.makeSerial` で decoder を選ぶ。
/// どちらを選んだかと、native と Compression で出力・エラー・エラーまでに返す byte 列が同じことを確かめる。
final class XZSerialSelectionTests: XCTestCase {
    /// `makeSerial` の選択を数え、必要なら Compression に固定する。葉の worker からも呼ばれる。
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var native = 0, compression = 0
        private let diagnostics = ParallelXZDecompressor.Diagnostics()
        var nativeCount: Int { lock.withLock { native } }
        var compressionCount: Int { lock.withLock { compression } }
        var replays: Int { diagnostics.compressionReplays }

        func testing(allowsNative: Bool) -> XZDecompressor.SerialTesting {
            XZDecompressor.SerialTesting(allowsNative: allowsNative, diagnostics: diagnostics) { [self] selected in
                lock.withLock { if selected { native += 1 } else { compression += 1 } }
            }
        }
    }

    /// 一つの entry を読んだ結果。開けなかった書庫は、名前の無い一件で表す。
    private struct Outcome: Equatable {
        var name = ""
        var bytes = Data()
        var error: String?
    }

    /// 選択と再生の回数の合計。native を選ぶ前提と、壊れた入力が再生経路を通った前提を確かめる。
    private struct Tally {
        var native = 0, replays = 0
    }

    // MARK: - 補助

    private func xz(_ body: Data, _ arguments: [String]) throws -> Data {
        try ParallelXZTestSupport.requireXZ()
        return try ZipTestSupport.checkedRun(ZipTestSupport.xzPath, arguments: ["-c", "-T1"] + arguments,
                                             standardInput: body).standardOutput
    }

    private static func text(_ count: Int) -> Data {
        var lines = Data(), line = 0
        var state: UInt64 = 0x9e37_79b9_7f4a_7c15
        while lines.count < count {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            lines.append(Data("\(line) 書庫 stream \(String(state >> 20, radix: 36))\n".utf8))
            line += 1
        }
        return lines.prefix(count)
    }

    /// 出力は native の保留分と ring（768 KiB）より、圧縮後は Compression の入力の窓（256 KiB）より長い。
    private static let body: Data = {
        var body = text(500_000)
        body.append(ParallelXZTestSupport.random(400_000))
        body.append(text(400_000))
        return body
    }()

    private static func bigEndian(_ value: Int, _ width: Int = 8) -> Data {
        Data((0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    /// 書庫を開き、全 entry を同じ buffer 幅で 0 byte かエラーになるまで読む。
    private func read(_ archive: Data, allowsNative: Bool, bufferSize: Int,
                      options: ReaderOptions) -> (entries: [Outcome], probe: Probe) {
        let probe = Probe()
        let entries = XZDecompressor.$testingSerialSelection.withValue(probe.testing(allowsNative: allowsNative)) { () -> [Outcome] in
            do {
                let reader = try ArchiveReader.open(data: archive, options: options)
                var buffer = [UInt8](repeating: 0, count: bufferSize)
                return reader.entries.map { entry in
                    var outcome = Outcome(name: entry.name)
                    do {
                        let stream = try reader.stream(entry)
                        while true {
                            let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
                            if count == 0 { break }
                            outcome.bytes.append(contentsOf: buffer.prefix(count))
                        }
                    } catch { outcome.error = String(reflecting: error) }
                    return outcome
                }
            } catch { return [Outcome(error: "open: " + String(reflecting: error))] }
        }
        return (entries, probe)
    }

    /// Compression に固定した結果と、本番の選択の結果が一致することを確かめる。
    @discardableResult
    private func assertSameOutcome(_ archive: Data, bufferSize: Int, options: ReaderOptions, tally: inout Tally,
                                   _ message: String, file: StaticString = #filePath, line: UInt = #line) -> [Outcome] {
        let expected = read(archive, allowsNative: false, bufferSize: bufferSize, options: options)
        let actual = read(archive, allowsNative: true, bufferSize: bufferSize, options: options)
        XCTAssertEqual(expected.probe.nativeCount, 0, message, file: file, line: line)
        XCTAssertEqual(actual.entries.map(\.name), expected.entries.map(\.name), message, file: file, line: line)
        XCTAssertEqual(actual.entries.map(\.error), expected.entries.map(\.error), message, file: file, line: line)
        XCTAssertEqual(actual.entries.map(\.bytes), expected.entries.map(\.bytes), message, file: file, line: line)
        tally.native += actual.probe.nativeCount
        tally.replays += actual.probe.replays
        return actual.entries
    }

    /// `Tests/Measurement/decode-ab/Outcomes.swift` の mutations と同じ、切断と bit 反転。
    private func outcomeMutations(_ original: Data) -> [(name: String, bytes: Data)] {
        var result: [(name: String, bytes: Data)] = []
        for amount in Set([1, 7, max(1, original.count / 2), max(1, original.count - 32)]).sorted() {
            result.append(("truncate-\(amount)", Data(original.dropLast(amount))))
        }
        for offset in Set([0, 32, 33, 38, original.count / 4, original.count / 2, original.count - 1]).sorted()
        where offset < original.count {
            for bit: UInt8 in [1, 128] {
                var bytes = original
                bytes[offset] ^= bit
                result.append(("flip-\(offset)-\(bit)", bytes))
            }
        }
        return result
    }

    /// 枠の検証を通り、復号中か block check か Index CRC で失敗する XZ。
    private func payloadMutations(_ packed: Data) throws -> [(name: String, bytes: Data)] {
        let stream = try XCTUnwrap(ParallelXZTestSupport.layout(packed).streams.first)
        let first = try XCTUnwrap(stream.blocks.first), last = try XCTUnwrap(stream.blocks.last)
        let middle = stream.blocks[stream.blocks.count / 2]
        let offsets = [
            first.payloadOffset + 40,
            middle.payloadOffset + middle.payloadSize / 2,
            last.payloadOffset + last.payloadSize * 9 / 10,
            last.payloadOffset + last.payloadSize - 3,
            first.compressedRange.upperBound - 1,
            last.compressedRange.upperBound - 1,
            stream.indexRange.upperBound - 1
        ]
        return Set(offsets).sorted().map { offset -> (name: String, bytes: Data) in
            var bytes = packed
            bytes[Int(offset)] ^= 0x10
            return ("payload-\(offset)", bytes)
        }
    }

    /// 本文の異なる枠組みの XZ を `wrap` で container に入れ、正常な入力と壊れた入力の両方を比べる。
    private func compareContainer(threads: [Int?], wrap: (_ packed: Data) throws -> Data,
                                  expected: (Data) -> Data) throws -> Tally {
        let body = Self.body
        let single = try xz(body, ["-6", "--check=crc64"])
        let blocks = try xz(body, ["-1", "--check=sha256", "--block-size=300000"])
        let half = body.count / 2
        var joined = try xz(body.prefix(half), ["-1", "--check=crc32"])
        joined.append(Data(count: 8))
        joined.append(try xz(body.dropFirst(half), ["-0", "--check=none"]))
        joined.append(Data(count: 4))
        XCTAssertGreaterThan(single.count, 2 * XZDecompressor.chunkSize)
        var tally = Tally()
        for (name, packed) in [("single", single), ("blocks", blocks), ("joined", joined)] {
            let archive = try wrap(packed)
            for count in threads {
                for bufferSize in [4_099, 65_536, 1 << 20] {
                    var valid = Tally()
                    let entries = assertSameOutcome(archive, bufferSize: bufferSize, options: ReaderOptions(decodeThreads: count),
                                                    tally: &valid, "\(name) threads=\(String(describing: count)) buffer=\(bufferSize)")
                    XCTAssertEqual(entries.map(\.error), [nil], name)
                    XCTAssertEqual(entries.first?.bytes, expected(body), name)
                    XCTAssertEqual(valid.replays, 0, name)
                    tally.native += valid.native
                }
            }
        }
        // 四つの幅を順に使い、thread 数は列の両端だけを比べて、debug build の実行時間を抑える。
        let widths = [4_099, 65_536, 1 << 20, 300_000]
        var mutants = try outcomeMutations(wrap(single))
        for mutant in try payloadMutations(single) + payloadMutations(blocks) {
            mutants.append((mutant.name, try wrap(mutant.bytes)))
        }
        for (index, mutant) in mutants.enumerated() {
            let bufferSize = widths[index % widths.count]
            var reference: [Outcome]?
            for count in threads.count > 1 ? [threads[0], threads[threads.count - 1]] : threads {
                let entries = assertSameOutcome(mutant.bytes, bufferSize: bufferSize, options: ReaderOptions(decodeThreads: count),
                                                tally: &tally, "\(mutant.name) threads=\(String(describing: count)) buffer=\(bufferSize)")
                if let reference { XCTAssertEqual(entries, reference, "\(mutant.name) threads") }
                reference = entries
            }
        }
        return tally
    }

    /// task の間で reader を渡す入れ物。reader は一度に一つの task だけが使う。
    private struct Transfer: @unchecked Sendable { let reader: ArchiveReader }

    /// 取消済みの task の中で最初の entry の stream を作り、0 byte かエラーになるまで読む。
    private static func readInCancelledTask(_ reader: ArchiveReader, allowsNative: Bool) async -> Outcome {
        let shared = Transfer(reader: reader), testing = Probe().testing(allowsNative: allowsNative)
        return await Task.detached { () -> Outcome in
            withUnsafeCurrentTask { $0?.cancel() }
            // detached task は task-local を引き継がないので、ここで設定する。
            return XZDecompressor.$testingSerialSelection.withValue(testing) { () -> Outcome in
                var outcome = Outcome(), buffer = [UInt8](repeating: 0, count: 4_099)
                do {
                    let stream = try shared.reader.stream(shared.reader.entries[0])
                    while true {
                        let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
                        if count == 0 { return outcome }
                        outcome.bytes.append(contentsOf: buffer.prefix(count))
                    }
                } catch { outcome.error = String(reflecting: error) }
                return outcome
            }
        }.value
    }

    /// 取消済みの task での一本の thread の読取。native は byte を返さず `CancellationError` を投げ、Compression は全体を返す。
    /// エラーが残るのはその stream だけで、同じ reader の新しい stream は取消されていない task で全体を返す。
    private func assertCancelledTaskReadsNothing(_ fixture: String, password: String? = nil,
                                                 file: StaticString = #filePath, line: UInt = #line) async throws {
        let reader = try ArchiveReader.open(data: TestFixtures.base64(fixture),
                                            options: ReaderOptions(password: password, decodeThreads: 1))
        let body = try reader.read(reader.entries[0])
        XCTAssertFalse(body.isEmpty, file: file, line: line)
        let native = await Self.readInCancelledTask(reader, allowsNative: true)
        XCTAssertEqual(native, Outcome(error: String(reflecting: CancellationError())), file: file, line: line)
        XCTAssertEqual(try reader.stream(reader.entries[0]).readAll(), body, file: file, line: line)
        let compression = await Self.readInCancelledTask(reader, allowsNative: false)
        XCTAssertEqual(compression, Outcome(bytes: body), file: file, line: line)
    }

    // MARK: - factory

    func testFactorySelectsNativeForEligibleLayoutsAndCompressionOtherwise() throws {
        let body = Self.body
        let size = UInt64(body.count)
        let plain = try xz(body, ["-1"])
        let cases: [(name: String, bytes: Data, expectedSize: UInt64?, limits: ReadLimits, native: Bool)] = try [
            ("no check", xz(body, ["-1", "--check=none"]), size, ReadLimits(), true),
            ("sha256", xz(body, ["-1", "--check=sha256"]), size, ReadLimits(), true),
            ("blocks", xz(body, ["-1", "--block-size=300000"]), size, ReadLimits(), true),
            ("streams", plain + Data(count: 4) + plain, 2 * size, ReadLimits(), true),
            ("undeclared size", plain, nil, ReadLimits(), true),
            ("exact entry limit", plain, size, ReadLimits(maxEntrySize: size), true),
            ("declared shorter", plain, size - 1, ReadLimits(), false),
            ("declared longer", plain, size + 1, ReadLimits(), false),
            ("over the entry limit", plain, nil, ReadLimits(maxEntrySize: size - 1), false),
            ("x86 filter", xz(body, ["--x86", "--lzma2=preset=1"]), size, ReadLimits(), false),
            ("delta filter", xz(body, ["--delta=dist=4", "--lzma2=preset=1"]), size, ReadLimits(), false)
        ]
        for item in cases {
            for allowsNative in [true, false] {
                let probe = Probe()
                let decoder = try XZDecompressor.makeSerial(source: DataByteSource(item.bytes), limits: item.limits,
                                                            expectedSize: item.expectedSize,
                                                            testing: probe.testing(allowsNative: allowsNative))
                let native = item.native && allowsNative
                XCTAssertEqual(probe.nativeCount, native ? 1 : 0, item.name)
                XCTAssertEqual(probe.compressionCount, native ? 0 : 1, item.name)
                XCTAssertEqual(decoder is XZDecompressor, !native, item.name)
                XCTAssertFalse(decoder.isFinished, item.name)
                let output = try drain(decoder, bufferSize: 65_536)
                XCTAssertEqual(output, item.name == "streams" ? body + body : body, item.name)
                XCTAssertEqual(probe.replays, 0, item.name)
            }
        }
        // RISC-V は Compression が扱えないので、どちらの選択でも KaitoKit の decoder が復号する。
        let riscv = try TestFixtures.base64("singlefile/riscv.xz")
        let expected = try drain(XZDecompressor(source: DataByteSource(riscv), limits: ReadLimits()))
        for allowsNative in [true, false] {
            let decoder = try XZDecompressor.makeSerial(source: DataByteSource(riscv), limits: ReadLimits(), expectedSize: nil,
                                                        testing: Probe().testing(allowsNative: allowsNative))
            XCTAssertEqual(try drain(decoder), expected)
        }
    }

    func testFactoryValidatesOnceAndReadsOnlyItsRange() throws {
        let body = Self.body
        let packed = try xz(body, ["-1", "--block-size=300000"])
        let filtered = try xz(body, ["--x86", "--lzma2=preset=1"])
        let garbage = Data(repeating: 0xa5, count: 13)
        for (bytes, native) in [(packed, true), (filtered, false)] {
            let source = CountingByteSource(DataByteSource(garbage + bytes + garbage))
            let window = try BoundedByteSource(source: source, baseOffset: 13, length: UInt64(bytes.count))
            try XZResourceValidator.validate(source: window, dictionaryLimit: ReadLimits().maxDictionarySize)
            let validation = source.bytesRead
            source.reset()
            let decoder = try XZDecompressor.makeSerial(source: source, offset: 13, compressedSize: UInt64(bytes.count),
                                                        limits: ReadLimits(), expectedSize: UInt64(body.count))
            XCTAssertEqual(decoder is XZDecompressor, !native)
            XCTAssertEqual(source.bytesRead, validation, "the frame walk runs once")
            XCTAssertEqual(try drain(decoder, bufferSize: 65_536), body)
        }
    }

    #if os(macOS)
    /// memory map した書庫の先読みは、選んだ経路によらず、圧縮範囲に一度だけ通知される。
    func testFactoryAnnouncesTheCompressedRangeOnBothPaths() throws {
        final class Advice: Sendable { let ranges = Mutex<[Range<UInt>]>([]) }
        let packed = try xz(Self.body, ["-1"])
        let padding = Data(repeating: 0xa5, count: 100_000)
        let directory = try TestFixtures.makeTemporaryDirectory(label: "xz-serial-read-ahead")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("archive.bin")
        try (padding + packed + padding).write(to: url)
        let mapped = try Data(contentsOf: url, options: .alwaysMapped)
        for allowsNative in [true, false] {
            let advice = Advice(), probe = Probe()
            let source = DataByteSource.$testingDidAdvise.withValue({ range in advice.ranges.withLock { $0.append(range) } }) {
                DataByteSource(mapped)
            }
            let decoder = try XZDecompressor.makeSerial(source: source, offset: UInt64(padding.count),
                                                        compressedSize: UInt64(packed.count), limits: ReadLimits(),
                                                        expectedSize: UInt64(Self.body.count),
                                                        testing: probe.testing(allowsNative: allowsNative))
            XCTAssertEqual(probe.nativeCount, allowsNative ? 1 : 0)
            let page = UInt(getpagesize())
            let lower = source.data.withUnsafeBytes { UInt(bitPattern: $0.baseAddress!) } + UInt(padding.count)
            let upper = lower + UInt(packed.count)
            let expected = [(lower - lower % page)..<(((upper - 1) / page + 1) * page)]
            XCTAssertEqual(advice.ranges.withLock { $0 }, expected, "native=\(allowsNative)")
            XCTAssertEqual(try drain(decoder, bufferSize: 65_536), Self.body)
            XCTAssertEqual(advice.ranges.withLock { $0 }, expected, "native=\(allowsNative)")
        }
    }
    #endif

    func testFactoryReportsInvalidInputLikeTheCompressionDecoder() throws {
        let packed = try xz(Self.text(40_000), ["-1"])
        var cases: [(name: String, bytes: Data, offset: UInt64, size: UInt64?, limits: ReadLimits)] = [
            ("range past the end", packed, 4, UInt64(packed.count), ReadLimits()),
            ("range overflow", packed, .max, 8, ReadLimits()),
            ("offset past the end", packed, UInt64(packed.count) + 1, nil, ReadLimits()),
            ("dictionary limit", packed, 0, nil, ReadLimits(maxDictionarySize: 4_096)),
            ("empty", Data(), 0, nil, ReadLimits()),
            ("trailing bytes", packed + Data("abcd".utf8), 0, nil, ReadLimits())
        ]
        for end in [11, 24, packed.count / 2, packed.count - 12, packed.count - 4] {
            cases.append(("prefix \(end)", Data(packed.prefix(end)), 0, nil, ReadLimits()))
        }
        for item in cases {
            let source = DataByteSource(item.bytes)
            var expected: String?
            XCTAssertThrowsError(try XZDecompressor(source: source, offset: item.offset, compressedSize: item.size,
                                                    limits: item.limits), item.name) { expected = String(reflecting: $0) }
            XCTAssertThrowsError(try XZDecompressor.makeSerial(source: source, offset: item.offset, compressedSize: item.size,
                                                               limits: item.limits, expectedSize: 40_000), item.name) {
                XCTAssertEqual(String(reflecting: $0), expected, item.name)
            }
        }
    }

    func testFactoryRecordsTheSameChunkMapOnBothPaths() throws {
        let packed = try xz(Self.body, ["-1", "--block-size=300000"])
        let source = DataByteSource(packed)
        let maps = try [true, false].map { allowsNative in
            let recorder = CompressedTarMapRecorder(format: .xz)
            let decoder = try XZDecompressor.makeSerial(source: source, limits: ReadLimits(), expectedSize: nil, recorder: recorder,
                                                        testing: Probe().testing(allowsNative: allowsNative))
            let output = try drain(decoder, bufferSize: 65_536)
            return try XCTUnwrap(recorder.finish(imageLength: UInt64(output.count), archiveLength: source.length).map)
        }
        XCTAssertEqual(maps[0], maps[1])
    }

    /// `EntryStream.readAll` と同じく残り全体の buffer を渡しても、途中の失敗が Compression と同じ位置・同じエラーになる。
    func testEntrySizedBuffersKeepTheOutcomeOfDamagedStreams() throws {
        let body = Self.body
        for mutant in try payloadMutations(xz(body, ["-1", "--block-size=300000"])) {
            var results: [Outcome] = []
            for allowsNative in [false, true] {
                let decoder = try XZDecompressor.makeSerial(source: DataByteSource(mutant.bytes), limits: ReadLimits(),
                                                            expectedSize: UInt64(body.count),
                                                            testing: Probe().testing(allowsNative: allowsNative))
                var storage = [UInt8](repeating: 0, count: body.count + 1), outcome = Outcome(), total = 0
                do {
                    while !decoder.isFinished {
                        let count = try storage.withUnsafeMutableBytes {
                            try decoder.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[total...]))
                        }
                        XCTAssertLessThanOrEqual(count, XZDecompressor.chunkSize)
                        total += count
                    }
                } catch { outcome.error = String(reflecting: error) }
                outcome.bytes = Data(storage.prefix(total))
                results.append(outcome)
            }
            XCTAssertNotNil(results[0].error, mutant.name)
            XCTAssertEqual(results[1], results[0], mutant.name)
        }
    }

    // MARK: - checked-in fixture

    /// checked-in の書庫と、その切断・bit 反転を両経路で読み比べる。
    /// `serialNative` は一本の thread で元の書庫を読んで native を選んだ回数、`replays` は変異を Compression で再生した回数。
    @discardableResult
    private func compareFixture(_ name: String, password: String? = nil) throws -> (serialNative: Int, replays: Int) {
        let widths = [1, 37, 4_099, 65_536]
        let original = try TestFixtures.base64(name)
        var mutants = outcomeMutations(original)
        for offset in stride(from: 5, to: original.count, by: max(1, original.count / 40)) {
            var bytes = original
            bytes[offset] ^= UInt8(1 << (offset % 8))
            mutants.append(("flip-\(offset)", bytes))
        }
        var serialNative = 0, damaged = Tally()
        for threads in [1, nil] as [Int?] {
            let options = ReaderOptions(password: password, decodeThreads: threads)
            var valid = Tally()
            for bufferSize in widths {
                let entries = assertSameOutcome(original, bufferSize: bufferSize, options: options, tally: &valid,
                                                "\(name) original buffer=\(bufferSize)")
                XCTAssertTrue(entries.allSatisfy { $0.error == nil }, name)
            }
            XCTAssertEqual(valid.replays, 0, name)
            if threads == 1 { serialNative = valid.native }
            for (index, mutant) in mutants.enumerated() {
                let bufferSize = widths[(index + 1) % widths.count]
                assertSameOutcome(mutant.bytes, bufferSize: bufferSize, options: options, tally: &damaged,
                                  "\(name) \(mutant.name) buffer=\(bufferSize)")
            }
        }
        return (serialNative, damaged.replays)
    }

    func testPbzxFixtureMutationsGiveTheSameOutcomeOnBothPaths() throws {
        for name in ["pbzx/payload-xz.pbzx", "pbzx/payload-raw-xz.pbzx", "pbzx/text.pbzx"] {
            let counts = try compareFixture(name)
            XCTAssertGreaterThan(counts.serialNative, 0, name)
            XCTAssertGreaterThan(counts.replays, 0, name)
        }
    }

    func testXarFixtureMutationsGiveTheSameOutcomeOnBothPaths() throws {
        let counts = try compareFixture("container/xar-xz.xar")
        XCTAssertGreaterThan(counts.serialNative, 0)
        XCTAssertGreaterThan(counts.replays, 0)
    }

    func testZipFixtureMutationsGiveTheSameOutcomeOnBothPaths() throws {
        for name in ["zip-modern/xz.zip", "zip-modern/xz-aes.zip", "zip-modern/xz-zipcrypto.zip"] {
            let encrypted = name != "zip-modern/xz.zip"
            let counts = try compareFixture(name, password: encrypted ? ZipModernFixtures.password : nil)
            XCTAssertGreaterThan(counts.serialNative, 0, name)
            // 暗号化 entry の変異は HMAC か XZ の枠の検証で拒まれ、decoder まで届かない。
            // 暗号化 entry での再生は testReplayOverZipCryptoInputMatchesCompression が確かめる。
            if !encrypted { XCTAssertGreaterThan(counts.replays, 0, name) }
        }
    }

    // MARK: - pbzx

    /// 生の chunk、XZ の chunk、空の chunk、短い生の chunk。並列の葉と直列の読取が同じ列を通る。
    private func pbzx(_ packed: Data, unpacked: Int) -> Data {
        let raw = Data(repeating: 0x72, count: 70_001)
        var archive = Data(PbzxHeader.magic)
        archive.append(Self.bigEndian(1 << 24))
        for (size, chunk) in [(raw.count, raw), (unpacked, packed), (0, Data()), (3, Data("end".utf8))] {
            archive.append(Self.bigEndian(size))
            archive.append(Self.bigEndian(chunk.count))
            archive.append(chunk)
        }
        return archive
    }

    /// 公開 API は pbzx を open の中で最後まで展開するので、壊れた入力は open のエラーになり、途中までの byte 列は見えない。
    /// decoder を直接読み、エラーまでに返す byte 列も両経路と worker 数で変わらないことを確かめる。
    func testDamagedPbzxDecodersReturnTheSamePrefixOnBothPaths() throws {
        let size = Self.body.count, rawSize = 70_001
        let single = try xz(Self.body, ["-6"]), blocks = try xz(Self.body, ["-1", "--block-size=300000"])
        var cases: [(name: String, bytes: Data)] = []
        for (name, packed) in [("single", single), ("blocks", blocks)] {
            for mutant in try payloadMutations(packed) {
                cases.append(("\(name) \(mutant.name)", pbzx(mutant.bytes, unpacked: size)))
            }
            for unpacked in [size - 100_000, size - 1, size + 1] {
                cases.append(("\(name) unpacked=\(unpacked)", pbzx(packed, unpacked: unpacked)))
            }
            let whole = pbzx(packed, unpacked: size)
            for amount in [1, 20, 60, whole.count / 2] {
                cases.append(("\(name) truncate-\(amount)", Data(whole.dropLast(amount))))
            }
        }
        let widths = [4_099, 65_536, 1 << 20, 300_000]
        var insideXZ = 0
        for (index, item) in cases.enumerated() {
            var results: [Outcome] = []
            for workers in [1, 3] {
                for allowsNative in [false, true] {
                    var outcome = Outcome(), buffer = [UInt8](repeating: 0, count: widths[index % widths.count])
                    do {
                        let decoder = try XZDecompressor.$testingSerialSelection.withValue(Probe().testing(allowsNative: allowsNative)) {
                            try PbzxDecompressor.parallel(source: DataByteSource(item.bytes), limits: ReadLimits(), workers: workers)
                        }
                        while !decoder.isFinished {
                            let count = try buffer.withUnsafeMutableBytes { try decoder.read(into: $0) }
                            outcome.bytes.append(contentsOf: buffer.prefix(count))
                        }
                    } catch { outcome.error = String(reflecting: error) }
                    results.append(outcome)
                }
            }
            XCTAssertNotNil(results[0].error, item.name)
            for result in results.dropFirst() {
                XCTAssertEqual(result.error, results[0].error, item.name)
                XCTAssertEqual(result.bytes, results[0].bytes, item.name)
            }
            if results[0].bytes.count > rawSize { insideXZ += 1 }
        }
        // XZ の chunk の途中で失敗する入力が含まれ、空の byte 列どうしの比較で終わっていない。
        XCTAssertGreaterThan(insideXZ, cases.count / 3)
    }

    func testPbzxMatchesCompressionAtEveryThreadCount() throws {
        let size = Self.body.count
        let tally = try compareContainer(threads: [1, 3, nil], wrap: { pbzx($0, unpacked: size) }, expected: {
            Data(repeating: 0x72, count: 70_001) + $0 + Data("end".utf8)
        })
        XCTAssertGreaterThan(tally.native, 0)
        XCTAssertGreaterThan(tally.replays, 0)
        // 宣言と違う長さは Compression に残し、外側の層がエラーを返すまでの byte 数も変えない。
        let packed = try xz(Self.body, ["-1"])
        for unpacked in [size - 100_000, size - 1, size + 1] {
            for threads in [1, 3] {
                var mismatch = Tally()
                let entries = assertSameOutcome(pbzx(packed, unpacked: unpacked), bufferSize: 65_536,
                                                options: ReaderOptions(decodeThreads: threads), tally: &mismatch, "unpacked=\(unpacked)")
                XCTAssertNotNil(entries.first?.error)
                XCTAssertEqual(mismatch.native, 0)
            }
        }
    }

    /// 葉の予約のうち宣言長を除いた分が、native decoder の確保する領域を下回らない。
    func testPbzxUnitsReserveWhatTheNativeDecoderAllocates() throws {
        let body = Data(repeating: 0x41, count: 1 << 20), kib = 1_024
        for arguments in [["--lzma2=preset=1,dict=4KiB"], ["--riscv", "--lzma2=preset=1,dict=4KiB"]] {
            let packed = try xz(body, arguments)
            let block = try XCTUnwrap(ParallelXZTestSupport.layout(packed).streams.first?.blocks.first)
            let units = try PbzxDecompressor.parallelUnits(source: DataByteSource(pbzx(packed, unpacked: body.count)),
                                                           limits: ReadLimits())
            let unit = try XCTUnwrap(units.first { $0.outputSize == body.count })
            let payload = Int(block.payloadSize)
            // 保留分の ring、辞書、確率表、LZMA の入力、LZMA2 の先読み、非圧縮 chunk、RISC-V の filter。
            let allocated = 3 * XZDecompressor.chunkSize + Int(block.dictionarySize) + 32 * kib
                + min(64 * kib, payload) + 64 + min(ByteReader.bufferSize, payload) + 64 * kib
                + (block.usesRISCVFilter ? 256 * kib + 16 : 0)
            XCTAssertGreaterThanOrEqual(unit.heldBytes - unit.outputSize - 1, allocated, arguments.joined(separator: " "))
        }
    }

    func testSerialPbzxReadInACancelledTaskThrowsCancellation() async throws {
        try await assertCancelledTaskReadsNothing("pbzx/text.pbzx")
    }

    // MARK: - xar

    /// entry 一つの xar。TOC の checksum は宣言せず、展開後の SHA-256 だけを書く。
    private func xar(_ packed: Data, size: Int, digest: String, encoding: String = "application/x-xz") throws -> Data {
        let toc = Data("""
        <xar><toc><file id='1'><name>body.bin</name><type>file</type><data><length>\(packed.count)</length>\
        <offset>0</offset><size>\(size)</size><encoding style='\(encoding)'/>\
        <extracted-checksum style='sha256'>\(digest)</extracted-checksum></data></file></toc></xar>
        """.utf8)
        var length = compressBound(uLong(toc.count))
        var deflated = Data(count: Int(length))
        let status = deflated.withUnsafeMutableBytes { output in
            toc.withUnsafeBytes { input in
                compress2(output.bindMemory(to: Bytef.self).baseAddress!, &length,
                          input.bindMemory(to: Bytef.self).baseAddress!, uLong(input.count), 9)
            }
        }
        XCTAssertEqual(status, Z_OK)
        deflated = deflated.prefix(Int(length))
        var archive = Data("xar!".utf8)
        for (value, width) in [(28, 2), (1, 2), (deflated.count, 8), (toc.count, 8), (0, 4)] {
            archive.append(Self.bigEndian(value, width))
        }
        archive.append(deflated)
        archive.append(packed)
        return archive
    }

    func testXarMatchesCompressionForBothDeclaredEncodings() throws {
        let size = Self.body.count, digest = Self.body.sha256Hex
        for encoding in ["application/x-xz", "application/x-lzma"] {
            let tally = try compareContainer(threads: [1], wrap: {
                try xar($0, size: size, digest: digest, encoding: encoding)
            }, expected: { $0 })
            XCTAssertGreaterThan(tally.native, 0)
            XCTAssertGreaterThan(tally.replays, 0)
        }
        let packed = try xz(Self.body, ["-1"])
        for declared in [size - 100_000, size - 1, size + 1] {
            var mismatch = Tally()
            let entries = try assertSameOutcome(xar(packed, size: declared, digest: digest), bufferSize: 65_536,
                                                options: ReaderOptions(), tally: &mismatch, "size=\(declared)")
            XCTAssertNotNil(entries.first?.error)
            XCTAssertEqual(mismatch.native, 0)
        }
    }

    func testXarReadInACancelledTaskThrowsCancellation() async throws {
        try await assertCancelledTaskReadsNothing("container/xar-xz.xar")
    }

    // MARK: - ZIP method 95

    private func zip(_ packed: Data, body: Data = XZSerialSelectionTests.body, crc: UInt32? = nil) throws -> Data {
        try ZipTestSupport.makeArchive(entries: [HandZipEntry(name: "body.bin", uncompressedData: body, compressedData: packed,
                                                              method: 95, centralCRC32: crc)])
    }

    func testSerialZipMethod95MatchesCompression() throws {
        // 平文を複数 thread で読む経路は ParallelXZDecompressor が選ぶので、ここでは一本の thread で読む。
        let tally = try compareContainer(threads: [1], wrap: { try zip($0) }, expected: { $0 })
        XCTAssertGreaterThan(tally.native, 0)
        XCTAssertGreaterThan(tally.replays, 0)
        let packed = try xz(Self.body, ["-1"])
        for declared in [Self.body.count - 100_000, Self.body.count + 1] {
            var mismatch = Tally()
            let archive = try zip(packed, body: Self.body.prefix(declared) + Data(count: max(0, declared - Self.body.count)))
            let entries = assertSameOutcome(archive, bufferSize: 65_536, options: ReaderOptions(decodeThreads: 1),
                                            tally: &mismatch, "size=\(declared)")
            XCTAssertNotNil(entries.first?.error)
            XCTAssertEqual(mismatch.native, 0)
        }
    }

    func testZipMethod95OnHighLatencyInputAndEncryptedEntries() throws {
        var tally = Tally()
        var options = ReaderOptions(decodeThreads: 8)
        options.inputLatency = .high
        let packed = try xz(Self.body, ["-1", "--block-size=300000"])
        let entries = try assertSameOutcome(zip(packed), bufferSize: 65_536, options: options, tally: &tally, "high latency")
        XCTAssertEqual(entries.first?.bytes, Self.body)
        for name in ["zip-modern/xz-aes.zip", "zip-modern/xz-zipcrypto.zip"] {
            let entries = try assertSameOutcome(TestFixtures.base64(name), bufferSize: 4_099,
                                                options: ReaderOptions(password: ZipModernFixtures.password), tally: &tally, name)
            XCTAssertEqual(entries.first?.bytes, ZipModernFixtures.payload, name)
        }
        XCTAssertEqual(tally.native, 3)
        XCTAssertEqual(tally.replays, 0)
    }

    /// ZipCrypto で暗号化する。`ZipCryptoKeys` は復号だけを持つので、鍵の写しで鍵列の次の byte を求め、
    /// できた暗号文を復号させて鍵を平文で進める。
    private static func zipCrypto(_ packed: Data, crc32: UInt32, password: String) -> Data {
        var plain = Data(repeating: 0x5a, count: ZipCrypto.headerSize - 1)
        plain.append(UInt8(crc32 >> 24))
        plain.append(packed)
        var keys = ZipCryptoKeys(password: password)
        plain.withUnsafeMutableBytes { bytes in
            for index in bytes.indices {
                var copy = keys, key: UInt8 = 0
                withUnsafeMutableBytes(of: &key) { copy.decryptInPlace($0) }
                let encrypted = bytes[index] ^ key
                bytes[index] = encrypted
                keys.decryptInPlace(UnsafeMutableRawBufferPointer(rebasing: bytes[index..<(index + 1)]))
                bytes[index] = encrypted
            }
        }
        return plain
    }

    /// ZipCrypto の entry は復号しながら読む source を先頭から読み直して再生する。壊れた XZ を暗号化して、
    /// 復号の途中の失敗でも、エラーとそれまでに返す byte 列が Compression と同じことを確かめる。
    func testReplayOverZipCryptoInputMatchesCompression() throws {
        let body = Self.text(600_000)
        let mutants = try payloadMutations(xz(body, ["-1", "--block-size=200000"]))
        var tally = Tally(), prefixes = 0
        for mutant in mutants {
            let encrypted = Self.zipCrypto(mutant.bytes, crc32: CRC32.checksum(body), password: "secret")
            let archive = try ZipTestSupport.makeArchive(entries: [HandZipEntry(name: "body.bin", uncompressedData: body,
                                                                               compressedData: encrypted, method: 95, flags: 0x0801)])
            for bufferSize in [4_099, 1 << 20] {
                let entries = assertSameOutcome(archive, bufferSize: bufferSize, options: ReaderOptions(password: "secret"),
                                                tally: &tally, "\(mutant.name) buffer=\(bufferSize)")
                XCTAssertNotNil(entries.first?.error, mutant.name)
                if entries.first?.bytes.isEmpty == false { prefixes += 1 }
            }
        }
        XCTAssertEqual(tally.replays, 2 * mutants.count)
        XCTAssertGreaterThan(prefixes, mutants.count)
    }

    func testSerialZipMethod95ReadInACancelledTaskThrowsCancellation() async throws {
        try await assertCancelledTaskReadsNothing("zip-modern/xz.zip")
        // ZipCrypto の entry は thread 数によらずこの経路を通る。
        try await assertCancelledTaskReadsNothing("zip-modern/xz-zipcrypto.zip", password: ZipModernFixtures.password)
    }

    // MARK: - UDIF

    func testUDIFMatchesCompression() throws {
        let original = try TestFixtures.gzipBase64("dmg/hfs-lzma.dmg")
        let source = DataByteSource(original)
        let disk = try UDIFDiskByteSource(file: source, trailer: XCTUnwrap(UDIFTrailer.read(source: source)), limits: ReadLimits())
        let chunks = disk.chunks.filter { if case .xz = $0.kind { return true }; return false }
        XCTAssertFalse(chunks.isEmpty)
        var mutants = [original]
        for chunk in chunks {
            for offset in [chunk.dataLength / 2, chunk.dataLength - 16] {
                var bytes = original
                bytes[Int(chunk.dataOffset + offset)] ^= 1
                mutants.append(bytes)
            }
        }
        var tally = Tally()
        for (index, bytes) in mutants.enumerated() {
            // 一本の thread では葉を呼出元で復号するので、task-local の設定が届く。
            assertSameOutcome(bytes, bufferSize: 65_536, options: ReaderOptions(decodeThreads: 1), tally: &tally, "mutant \(index)")
        }
        XCTAssertGreaterThan(tally.native, 0)
        XCTAssertGreaterThan(tally.replays, 0)
    }

    // MARK: - XZ の外側の checksum

    /// 最後の read の byte は checksum の照合に失敗すると返らない。Compression は入力の窓（256 KiB）の境目で短く返すので、
    /// 窓を越える入力では最後の read の長さが経路で変わる。エラーは同じで、返した byte 列はどちらも本文の先頭になる。
    func testOuterChecksumMismatchKeepsTheErrorAndReturnsAPrefixOfTheBody() throws {
        let short = Self.text(300_000)
        let digest = String(repeating: "0", count: 64)
        for (body, fitsOneWindow) in [(short, true), (Self.body, false)] {
            let packed = try xz(body, ["-6"])
            XCTAssertEqual(packed.count <= XZDecompressor.chunkSize, fitsOneWindow)
            let archives = try [("zip", zip(packed, body: body, crc: 1)),
                                ("xar", xar(packed, size: body.count, digest: digest))]
            for (name, archive) in archives {
                for bufferSize in [4_099, 65_536, 1 << 20] {
                    let options = ReaderOptions(decodeThreads: 1)
                    let compression = read(archive, allowsNative: false, bufferSize: bufferSize, options: options).entries[0]
                    let selected = read(archive, allowsNative: true, bufferSize: bufferSize, options: options).entries[0]
                    XCTAssertNotNil(compression.error)
                    XCTAssertEqual(selected.error, compression.error, name)
                    for result in [compression, selected] {
                        XCTAssertTrue(body.starts(with: result.bytes), name)
                        XCTAssertLessThan(result.bytes.count, body.count, name)
                        XCTAssertGreaterThanOrEqual(result.bytes.count, body.count - min(bufferSize, XZDecompressor.chunkSize), name)
                    }
                    if fitsOneWindow { XCTAssertEqual(selected.bytes, compression.bytes, name) }
                }
            }
        }
    }
}
