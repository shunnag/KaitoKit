import CryptoKit
import Foundation
@_spi(TarEditLayout) @testable import KaitoKit
import XCTest

/// XZ の枠の走査の結果・読む範囲・エラーの順と、recorder に渡る配置を固定する。
///
/// 比べる相手は、Index を SHA-256 で照合し、recorder を渡すたびに source を読み直していた時の走査の写し（FrozenXZFraming）。
/// KAITOKIT_XZ_FRAMING_PROBE=1 は、最初の出力までの読取の回数と、10,000 block の枠を走査する時間を KAITOKIT-PROBE 行で出す。
final class XZLayoutRecorderReplayTests: XCTestCase {
    private typealias Framing = CompressedTarFramingTestSupport

    /// XZ を読む経路。
    private struct Path {
        let name: String
        /// decoder を作る間に枠を走査する回数。
        let walks: (plain: Int, recorded: Int)
        /// recorder のために、復号した block を source から読み直す。Compression の直列の経路は、復号に読んだ byte をそのまま渡す。
        let rereadsBlocks: Bool
        let make: (any ByteSource, CompressedTarMapRecorder?) throws -> any Decompressor
    }

    private static func parallel(_ source: any ByteSource, _ recorder: CompressedTarMapRecorder?, workers: Int,
                                 native: Bool, expectedSize: UInt64? = nil) throws -> any Decompressor {
        try ParallelXZDecompressor(source: source, limits: ReadLimits(), recorder: recorder, workers: workers,
                                   expectedSize: expectedSize, targetJobOutput: 65_536, useNativeDecoder: native)
    }

    private static func factory(_ source: any ByteSource, _ recorder: CompressedTarMapRecorder?,
                                native: Bool) throws -> any Decompressor {
        try XZDecompressor.makeSerial(source: source, limits: ReadLimits(), expectedSize: nil, recorder: recorder,
                                      testing: .init(allowsNative: native))
    }

    private static let oneWorkerName = "one worker", oneWorkerCompressionName = "one worker, Compression"
    private static let sizeMismatchName = "declared size mismatch"

    private static var paths: [Path] {
        [
            Path(name: "serial", walks: (1, 1), rereadsBlocks: false) { try XZDecompressor(source: $0, limits: ReadLimits(), recorder: $1) },
            Path(name: "factory", walks: (1, 1), rereadsBlocks: true) { try factory($0, $1, native: true) },
            Path(name: "factory, Compression", walks: (1, 1), rereadsBlocks: false) { try factory($0, $1, native: false) },
            Path(name: oneWorkerName, walks: (1, 1), rereadsBlocks: true) { try parallel($0, $1, workers: 1, native: true) },
            Path(name: oneWorkerCompressionName, walks: (2, 2), rereadsBlocks: false) { try parallel($0, $1, workers: 1, native: false) },
            Path(name: "workers", walks: (1, 1), rereadsBlocks: true) { try parallel($0, $1, workers: 8, native: true) },
            Path(name: "workers, Compression", walks: (1, 1), rereadsBlocks: true) { try parallel($0, $1, workers: 8, native: false) },
            Path(name: sizeMismatchName, walks: (2, 2), rereadsBlocks: false) {
                try parallel($0, $1, workers: 8, native: true, expectedSize: .max)
            }
        ]
    }

    private static func dictionaryLimit() -> UInt64 { ReadLimits().maxDictionarySize }

    // MARK: - recorder に渡る配置

    /// checked-in の XZ と、block 数・stream 数・Stream Padding を変えて作った XZ。
    private static func corpus() throws -> [(name: String, bytes: Data)] {
        var result: [(name: String, bytes: Data)] = []
        for name in ["singlefile/riscv.xz", "singlefile/riscv.tar.xz", "singlefile/x86.xz",
                     "zip-modern/small-dictionary.xz", "zip-modern/empty.xz", "tar-edit/xz.txz", "tar-edit/strxz.txz",
                     "tar-edit/third-bsdtar.tar.xz", "tar-edit/third-xz-crc32.tar.xz", "tar-edit/third-xz-crc64.tar.xz"] {
            result.append((name, try TestFixtures.base64(name)))
        }
        let fixtures = result.count
        for input in try TarGoldenCorpus.inputs() {
            let bytes = try TarGoldenCorpus.decoded(input)
            if bytes.starts(with: HandXZ.signature) { result.append(("tar-golden/" + input.id, bytes)) }
        }
        XCTAssertGreaterThan(result.count, fixtures + 20)

        let body = ParallelXZTestSupport.random(300_001)
        let single = try Framing.xz(Data(body.prefix(90_001))).data
        let multi = try Framing.xz(body, chunkSize: 65_536).data
        let empty = try Framing.xz(Data()).data
        let filtered = try TestFixtures.base64("singlefile/x86.xz") + TestFixtures.base64("singlefile/riscv.xz")
        // recorder が圧縮 byte を読む単位（256 KiB）より大きい block。
        let large = try Framing.xz(ParallelXZTestSupport.random(900_001), chunkSize: 300_000).data
        let unchecked = try Framing.xz(body, chunkSize: 65_536, check: 0).data
        func padding(_ count: Int) -> Data { Data(count: count) }
        let generated: [(name: String, parts: [Data])] = [
            ("single", [single]), ("multi", [multi]), ("empty", [empty]), ("large blocks", [large]), ("no check", [unchecked]),
            ("two single", [single, single]), ("two multi", [multi, multi]), ("filters", [filtered]),
            ("empty, multi", [empty, multi]), ("multi, empty", [multi, empty]),
            ("single, padding", [single, padding(12)]), ("multi, padding", [multi, padding(4)]),
            ("empty, padding", [empty, padding(4)]), ("multi, padding, multi", [multi, padding(4), multi]),
            ("two multi, padding", [multi, multi, padding(8)]),
            ("single, padding, multi, padding", [single, padding(12), multi, padding(4)])
        ]
        for (name, parts) in generated { result.append((name, Data(parts.joined()))) }
        return result
    }

    private struct Recording: Equatable {
        /// decoder を作った時点の配置と理由。
        var framing: XZBlockMap?
        var reasonAtOpen: ChunkMapUnavailableReason?
        /// 全体を復号した後の配置と理由。
        var map: CompressedTarChunkMap?
        var reason: ChunkMapUnavailableReason?
    }

    private static func serialOutcome(_ source: any ByteSource) -> (bytes: Data, error: String?) {
        do { return TarEditTestSupport.decodeOutcome(try XZDecompressor(source: source, limits: ReadLimits())) } catch {
            return (Data(), String(describing: error))
        }
    }

    func testEveryPathRecordsTheFramingOfTheFrozenWalk() throws {
        var maps = 0, reasons: [ChunkMapUnavailableReason] = [], failures = 0
        for (name, bytes) in try Self.corpus() {
            let source = DataByteSource(bytes)
            for maximumChunks in [1_048_576, 2, 0] {
                func recorder() -> CompressedTarMapRecorder { .init(format: .xz, maximumChunks: maximumChunks) }
                let frozen = recorder()
                let walk = outcome { try FrozenXZFraming.validate(source: source, dictionaryLimit: Self.dictionaryLimit(), recorder: frozen) }
                var expected = Recording(framing: frozen.xzFraming, reasonAtOpen: frozen.reason)
                let decoded = Self.serialOutcome(source)
                if walk.error == nil, decoded.error == nil {
                    bytes.withUnsafeBytes { frozen.consumeXZ($0, at: 0) }
                    (expected.map, expected.reason) = frozen.finish(imageLength: UInt64(decoded.bytes.count), archiveLength: source.length)
                    if expected.map != nil { maps += 1 }
                    if let reason = expected.reason { reasons.append(reason) }
                } else {
                    failures += 1
                }
                for path in Self.paths {
                    let context = "\(name), \(path.name), maximum \(maximumChunks)"
                    let used = recorder()
                    let decoder: any Decompressor
                    do { decoder = try path.make(source, used) } catch {
                        XCTAssertEqual(String(describing: error), walk.error, context)
                        continue
                    }
                    XCTAssertNil(walk.error, context)
                    var actual = Recording(framing: used.xzFraming, reasonAtOpen: used.reason)
                    let output = TarEditTestSupport.decodeOutcome(decoder)
                    XCTAssertEqual(output.error, decoded.error, context)
                    if output.error == nil {
                        XCTAssertEqual(output.bytes, decoded.bytes, context)
                        (actual.map, actual.reason) = used.finish(imageLength: UInt64(output.bytes.count), archiveLength: source.length)
                    }
                    XCTAssertEqual(actual, expected, context)
                }
            }
        }
        XCTAssertGreaterThan(maps, 30)
        XCTAssertGreaterThan(failures, 3)
        for reason in [ChunkMapUnavailableReason.multipleXZStreams, .xzStreamPadding, .tooManyChunks] {
            XCTAssertTrue(reasons.contains(reason), "\(reason)")
        }
    }

    /// 走査の結果から作り直した通知は、走査しながら渡す通知と同じ配置と理由を残す。
    func testReplayedLayoutMatchesTheFrozenWalk() throws {
        var recorded = 0
        for (name, bytes) in try Self.corpus() {
            let source = DataByteSource(bytes)
            guard let layout = try? XZResourceValidator.validate(source: source, dictionaryLimit: Self.dictionaryLimit()) else { continue }
            var end: UInt64 = 0
            for stream in layout.streams {
                XCTAssertEqual(stream.headerRange.lowerBound, end, name)
                XCTAssertEqual(stream.paddingRange.lowerBound, stream.footerRange.upperBound, name)
                end = stream.paddingRange.upperBound
            }
            XCTAssertEqual(end, source.length, name)
            let imageLength = layout.streams.flatMap(\.blocks).reduce(0) { $0 + $1.outputSize }
            for maximumChunks in [1_048_576, 2, 1, 0] {
                let recorders = (0..<2).map { _ in CompressedTarMapRecorder(format: .xz, maximumChunks: maximumChunks) }
                _ = try FrozenXZFraming.validate(source: source, dictionaryLimit: Self.dictionaryLimit(), recorder: recorders[0])
                layout.replay(into: recorders[1])
                let recordings = recorders.map { recorder in
                    var recording = Recording(framing: recorder.xzFraming, reasonAtOpen: recorder.reason)
                    bytes.withUnsafeBytes { recorder.consumeXZ($0, at: 0) }
                    (recording.map, recording.reason) = recorder.finish(imageLength: imageLength, archiveLength: source.length)
                    return recording
                }
                XCTAssertEqual(recordings[1], recordings[0], "\(name), maximum \(maximumChunks)")
                if recordings[0].map != nil { recorded += 1 }
            }
        }
        XCTAssertGreaterThan(recorded, 30)
    }

    // MARK: - 読取の回数

    /// 圧縮できない 1 MiB を 8 block に分けた XZ。枠の走査は、圧縮された chunk ごとに一回読む。
    private static func countedArchive() throws -> Data {
        try Framing.xz(ParallelXZTestSupport.random(1_048_576), chunkSize: 131_072).data
    }

    func testOpenWalksTheFramingTheStatedNumberOfTimes() throws {
        let bytes = try Self.countedArchive()
        let source = CallCountingByteSource(DataByteSource(bytes))
        _ = try FrozenXZFraming.validate(source: source, dictionaryLimit: Self.dictionaryLimit())
        let walk = source.readRanges
        XCTAssertGreaterThan(walk.count, 16)
        source.reset()
        try XZResourceValidator.validate(source: source, dictionaryLimit: Self.dictionaryLimit())
        XCTAssertEqual(source.readRanges, walk)
        for path in Self.paths {
            for recording in [false, true] {
                source.reset()
                _ = try path.make(source, recording ? CompressedTarMapRecorder(format: .xz) : nil)
                let walks = recording ? path.walks.recorded : path.walks.plain
                let expected = Array(repeating: walk, count: walks).flatMap { $0 }
                XCTAssertEqual(source.readRanges, expected, "\(path.name), recording \(recording)")
            }
        }
    }

    /// 走査の後に読む範囲は、直列の decoder を直接使うときと同じで、recorder が加えるのは圧縮 block の再読だけ。
    func testDecodingAfterOpenAddsNoReads() throws {
        let bytes = try Self.countedArchive()
        let stream = try XCTUnwrap(ParallelXZTestSupport.layout(bytes).streams.first)
        let blockBytes = stream.blocks.reduce(0) { $0 + Int($1.compressedRange.upperBound - $1.compressedRange.lowerBound) }
        func reads(_ recording: Bool, _ make: (any ByteSource, CompressedTarMapRecorder?) throws -> any Decompressor)
            throws -> (first: [Range<UInt64>], all: [Range<UInt64>], bytes: Int) {
            let source = CallCountingByteSource(DataByteSource(bytes))
            let decoder = try make(source, recording ? CompressedTarMapRecorder(format: .xz) : nil)
            source.reset()
            var byte: UInt8 = 0
            XCTAssertEqual(try withUnsafeMutableBytes(of: &byte) { try decoder.read(into: $0) }, 1)
            let first = source.readRanges
            _ = try drain(decoder, bufferSize: 65_536)
            return (first, source.readRanges, source.readBytes)
        }
        for recording in [false, true] {
            let compression = try reads(recording) { try XZDecompressor(source: $0, limits: ReadLimits(), recorder: $1) }
            let native = try reads(recording) { source, recorder in
                let layout = try XZResourceValidator.validate(source: source, dictionaryLimit: Self.dictionaryLimit(), recorder: recorder)
                return XZNativeDecompressor(source: source, layout: layout, limits: ReadLimits(), recorder: recorder)
            }
            for (name, reference) in [(Self.oneWorkerName, native), (Self.oneWorkerCompressionName, compression),
                                      (Self.sizeMismatchName, compression)] {
                let path = try XCTUnwrap(Self.paths.first { $0.name == name })
                let actual = try reads(recording, path.make)
                XCTAssertEqual(actual.first, reference.first, "\(name), recording \(recording)")
                XCTAssertEqual(actual.all, reference.all, "\(name), recording \(recording)")
            }
        }
        for path in Self.paths {
            let plain = try reads(false, path.make).bytes, recorded = try reads(true, path.make).bytes
            XCTAssertEqual(recorded - plain, path.rereadsBlocks ? blockBytes : 0, path.name)
        }
    }

    // MARK: - エラーの順

    private struct WalkOutcome: Equatable {
        var layout: [String] = []
        var error: String?
    }

    private func outcome(_ walk: () throws -> [String]) -> WalkOutcome {
        do { return try WalkOutcome(layout: walk()) } catch { return WalkOutcome(error: String(describing: error)) }
    }

    /// 写しと本体の走査の結果（配置かエラー）が同じことを確かめ、その結果を返す。
    @discardableResult
    private func assertSameWalk(_ source: any ByteSource, dictionaryLimit: UInt64 = ReadLimits().maxDictionarySize, _ context: @autoclosure () -> String,
                                file: StaticString = #filePath, line: UInt = #line) -> WalkOutcome {
        let expected = outcome { try FrozenXZFraming.validate(source: source, dictionaryLimit: dictionaryLimit) }
        let actual = outcome {
            FrozenXZFraming.describe(try XZResourceValidator.validate(source: source, dictionaryLimit: dictionaryLimit))
        }
        XCTAssertEqual(actual, expected, context(), file: file, line: line)
        return expected
    }

    func testIndexErrorsAreReportedInTheOrderOfTheRecords() throws {
        let contents = [5, 300, 70].map { count in [UInt8]((0..<count).map { UInt8(truncatingIfNeeded: $0) }) }
        let blocks = contents.map { HandXZ.block($0) }
        let head = HandXZ.streamHeader + blocks.flatMap { $0.bytes }
        let records = blocks.map { HandXZ.vli($0.unpaddedSize) + HandXZ.vli($0.outputSize) }
        let wrong = HandXZ.vli(blocks[0].unpaddedSize + 1) + HandXZ.vli(blocks[0].outputSize)
        let wrongLast = HandXZ.vli(blocks[2].unpaddedSize) + HandXZ.vli(blocks[2].outputSize + 1)
        let sizes = "XZ Index block sizes mismatch"

        func index(_ count: UInt8, _ parts: [UInt8]...) -> [UInt8] { [0, count] + parts.flatMap { $0 } }
        func sealed(_ index: [UInt8]) -> [UInt8] { head + HandXZ.sealed(index) }
        /// Index の途中で入力を終える。終わりは 4 byte 境界でなければならないので、続く整数の途中の byte で埋める。
        func cut(_ index: [UInt8]) -> [UInt8] {
            var bytes = head + index + [0x81]
            while bytes.count % 4 != 0 { bytes.append(0x81) }
            return bytes
        }
        let valid = index(3, records[0], records[1], records[2])
        XCTAssertEqual(valid.count % 4, 2, "the Index has padding to damage")
        let unsealed = head + valid + [0, 0]
        var footer = sealed(valid)
        footer[footer.count - 1] = 0x5b
        let cases: [(name: String, bytes: [UInt8], error: KaitoError?)] = [
            ("valid", sealed(valid), nil),
            ("first record", sealed(index(3, wrong, records[1], records[2])), .malformed(sizes)),
            ("last record", sealed(index(3, records[0], records[1], wrongLast)), .malformed(sizes)),
            ("swapped records", sealed(index(3, records[1], records[0], records[2])), .malformed(sizes)),
            ("mismatch, then noncanonical integer", sealed(index(3, wrong, [0x80, 0])), .malformed("noncanonical XZ integer")),
            ("mismatch, then long integer", sealed(index(3, wrong, [UInt8](repeating: 0xff, count: 9))),
             .malformed("XZ integer exceeds 63 bits")),
            ("mismatch, then the end", cut(index(3, wrong)), .truncated),
            ("mismatch, then the end in the last record", cut(index(3, wrong, records[1])), .truncated),
            ("too many records, then mismatch", sealed(index(4, wrong, records[1], records[2])),
             .malformed("XZ Index block count mismatch")),
            ("too few records, then mismatch", sealed(index(2, wrong, records[1])), .malformed("XZ Index block count mismatch")),
            ("mismatch, then padding", sealed(index(3, wrong, records[1], records[2], [0, 1])), .malformed(sizes)),
            ("padding", sealed(index(3, records[0], records[1], records[2], [0, 1])), .malformed("invalid XZ padding")),
            ("end before the checksum", unsealed, .truncated),
            ("footer", footer, .malformed("invalid XZ stream footer"))
        ]
        for item in cases {
            let expected = item.error.map { String(describing: $0) }
            let source = DataByteSource(Data(item.bytes))
            XCTAssertEqual(assertSameWalk(source, item.name).error, expected, item.name)
            XCTAssertEqual(assertSameWalk(ShortSource(bytes: item.bytes), item.name).error, expected, item.name)
            for path in Self.paths {
                let context = "\(item.name), \(path.name)"
                do {
                    let output = try drain(path.make(source, nil))
                    XCTAssertEqual(output, Data(contents.joined()), context)
                    XCTAssertNil(expected, context)
                } catch {
                    XCTAssertEqual(String(describing: error), expected, context)
                }
            }
        }
    }

    func testBlockHeadersGiveTheOutcomeOfTheFrozenWalk() throws {
        var random = Random(), errors: [String: Int] = [:], valid = 0
        let content: [UInt8] = [1, 2, 3, 4, 5, 6, 7]
        for round in 0..<12_000 {
            let header = HandXZ.randomHeader(&random, payloadSize: UInt64(content.count) + 4, outputSize: UInt64(content.count))
            let bytes = HandXZ.archive(HandXZ.block(content, header: header))
            let result = assertSameWalk(DataByteSource(Data(bytes)), dictionaryLimit: 1 << 20, "round \(round) \(header)")
            if let error = result.error { errors[error, default: 0] += 1 } else { valid += 1 }
        }
        XCTAssertGreaterThan(valid, 500)
        // 検査の順を比べられるよう、どのエラーも起きていることを確かめる。
        let expected: [KaitoError] = [
            .malformed("XZ block header checksum mismatch"), .malformed("invalid XZ block flags"),
            .malformed("noncanonical XZ integer"), .malformed("XZ integer exceeds 63 bits"), .truncated,
            .unsupportedMethod("XZ final filter 3"), .unsupportedMethod("XZ final filter 33"),
            .malformed("invalid LZMA2 dictionary property"), .limitExceeded("size 4294967295 exceeds limit 1048576"),
            .malformed("XZ RISC-V filter has properties"), .malformed("invalid XZ filter chain"),
            .malformed("invalid XZ padding"), .malformed("XZ compressed block size mismatch"),
            .malformed("XZ uncompressed block size mismatch")
        ]
        for error in expected { XCTAssertGreaterThan(errors[String(describing: error), default: 0], 5, "\(error) in \(errors)") }
    }

    func testDamagedAndShortArchivesGiveTheOutcomeOfTheFrozenWalk() throws {
        let blocks = [[UInt8](repeating: 65, count: 40), [], [7, 8, 9]].map { HandXZ.block($0) }
        let records = blocks.flatMap { HandXZ.vli($0.unpaddedSize) + HandXZ.vli($0.outputSize) }
        let index: [UInt8] = [0, 3] + records
        let stream = HandXZ.streamHeader + blocks.flatMap { $0.bytes } + HandXZ.sealed(index)
        let padding = [UInt8](repeating: 0, count: 4)
        let archive = Array([stream, padding, stream, padding, padding].joined())
        XCTAssertNil(assertSameWalk(DataByteSource(Data(archive)), "valid").error)
        for count in 0..<archive.count {
            assertSameWalk(DataByteSource(Data(archive.prefix(count))), "prefix \(count)")
        }
        for offset in archive.indices {
            for mask: UInt8 in [0x01, 0x40, 0x80, 0xff] {
                var damaged = archive
                damaged[offset] ^= mask
                assertSameWalk(DataByteSource(Data(damaged)), "offset \(offset) mask \(mask)")
                assertSameWalk(ShortSource(bytes: damaged), "short reads, offset \(offset) mask \(mask)")
            }
        }
    }

    /// Index の checksum の誤りは、Compression で復号する経路と並列の経路では Compression のエラー、
    /// 再生できない RISC-V では native decoder のエラーになる。
    func testIndexChecksumFailureKeepsItsMessageOnEveryPath() throws {
        func damagingIndexChecksum(_ archive: Data) throws -> Data {
            let index = try XCTUnwrap(ParallelXZTestSupport.layout(archive).streams.first).indexRange
            var bytes = archive
            bytes[Int(index.upperBound) - 1] ^= 1
            return bytes
        }
        let bytes = try damagingIndexChecksum(Framing.xz(ParallelXZTestSupport.random(300_001), chunkSize: 65_536).data)
        let riscv = try damagingIndexChecksum(TestFixtures.base64("singlefile/riscv.xz"))
        for (bytes, message) in [(bytes, "invalid XZ stream"), (riscv, "XZ Index checksum mismatch")] {
            for path in Self.paths {
                let decoder = try path.make(DataByteSource(bytes), nil)
                XCTAssertEqual(TarEditTestSupport.decodeOutcome(decoder).error, String(describing: KaitoError.malformed(message)), path.name)
            }
        }
    }

    /// native decoder が扱えない RISC-V の chain は、枠を recorder に渡した後、decoder を作る時に拒む。
    func testUnsupportedRISCVChainIsRejectedAfterRecordingTheFraming() throws {
        // Delta（property 1 byte）、RISC-V、LZMA2 の順の三つの filter。
        let header = HandXZ.header([2, 0x03, 1, 0, 0x0B, 0, 0x21, 1, 0])
        let bytes = HandXZ.archive(HandXZ.block([1, 2, 3, 4], header: header))
        let source = DataByteSource(Data(bytes))
        let frozen = CompressedTarMapRecorder(format: .xz)
        _ = try FrozenXZFraming.validate(source: source, dictionaryLimit: Self.dictionaryLimit(), recorder: frozen)
        XCTAssertNotNil(frozen.xzFraming)
        for path in Self.paths {
            let recorder = CompressedTarMapRecorder(format: .xz)
            XCTAssertThrowsError(try path.make(source, recorder), path.name) {
                XCTAssertEqual($0 as? KaitoError, .unsupportedMethod("XZ RISC-V filter chain"), path.name)
            }
            XCTAssertEqual(recorder.xzFraming, frozen.xzFraming, path.name)
        }
    }

    // MARK: - 計測

    func testFramingProbe() throws {
        guard ProcessInfo.processInfo.environment["KAITOKIT_XZ_FRAMING_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_XZ_FRAMING_PROBE=1 to measure the XZ framing walk")
        }
        let archive = try Self.countedArchive()
        for path in Self.paths {
            for recording in [false, true] {
                let source = CallCountingByteSource(DataByteSource(archive))
                let decoder = try path.make(source, recording ? CompressedTarMapRecorder(format: .xz) : nil)
                let open = (reads: source.readCount, bytes: source.readBytes)
                var byte: UInt8 = 0
                _ = try withUnsafeMutableBytes(of: &byte) { try decoder.read(into: $0) }
                // worker は最初の出力の後も先の job を読むので、並列の経路の first の値は回ごとに変わる。
                let first = (reads: source.readCount, bytes: source.readBytes)
                print("KAITOKIT-PROBE xz_framing_reads path=\"\(path.name)\" recorder=\(recording)",
                      "open_reads=\(open.reads) open_bytes=\(open.bytes) first_output_reads=\(first.reads) first_output_bytes=\(first.bytes)")
            }
        }
        let content = [UInt8](repeating: 65, count: 512)
        let block = HandXZ.block(content), blocks = 10_000
        let record = HandXZ.vli(block.unpaddedSize) + HandXZ.vli(block.outputSize)
        var index: [UInt8] = [0] + HandXZ.vli(UInt64(blocks)), archiveOfBlocks = HandXZ.streamHeader
        for _ in 0..<blocks {
            archiveOfBlocks += block.bytes
            index += record
        }
        archiveOfBlocks += HandXZ.sealed(index)
        let source = DataByteSource(Data(archiveOfBlocks))
        XCTAssertEqual(try XZResourceValidator.validate(source: source, dictionaryLimit: Self.dictionaryLimit()).streams[0].blocks.count, blocks)
        func measure(_ name: String, _ body: () throws -> Void) rethrows {
            let clock = ContinuousClock()
            var samples: [Duration] = []
            // 最初の一回は暖機として捨てる。
            for round in 0..<22 {
                let time = try clock.measure(body)
                if round > 0 { samples.append(time) }
            }
            samples.sort()
            let nanoseconds = [samples[0], samples[samples.count / 2]].map { $0 / Duration.nanoseconds(1) }
            print("KAITOKIT-PROBE xz_framing_walk name=\(name) blocks=\(blocks) min_ns=\(Int(nanoseconds[0])) median_ns=\(Int(nanoseconds[1]))")
        }
        try measure("frozen") { _ = try FrozenXZFraming.layout(source: source, dictionaryLimit: Self.dictionaryLimit()) }
        try measure("validate") { try XZResourceValidator.validate(source: source, dictionaryLimit: Self.dictionaryLimit()) }
    }
}

/// 一度に最大 3 byte しか返さない source。
private struct ShortSource: ByteSource {
    let bytes: [UInt8]
    var length: UInt64 { UInt64(bytes.count) }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        guard offset < length else { return 0 }
        let count = min(3, buffer.count, bytes.count - Int(offset))
        for index in 0..<count { buffer[index] = bytes[Int(offset) + index] }
        return count
    }
}

private struct Random {
    private var state: UInt64 = 0x58_5a_20_26
    mutating func next() -> UInt64 {
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return state
    }
    mutating func pick<Element>(_ elements: [Element]) -> Element { elements[Int(next() % UInt64(elements.count))] }
}

/// 無圧縮の LZMA2 chunk だけの XZ を byte 単位で組み立てる。block header と Index を任意の byte 列に置き換えられる。
private enum HandXZ {
    static let signature: [UInt8] = [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0]
    private static let flags: [UInt8] = [0, 1]
    static let streamHeader = signature + flags + crc(flags)

    static func vli(_ value: UInt64) -> [UInt8] { [UInt8](CompressedTarFramingTestSupport.vli(value)) }

    private static func crc(_ bytes: [UInt8]) -> [UInt8] {
        [UInt8](CompressedTarFramingTestSupport.le(CompressedTarFramingTestSupport.crc(Data(bytes))))
    }

    /// 先頭の長さと末尾の CRC を付ける。fields は Block Flags から始まり、0 で 4 byte 境界まで埋める。
    static func header(_ fields: [UInt8], size: Int? = nil) -> [UInt8] {
        var bytes = [0] + fields
        while (bytes.count + 4) % 4 != 0 || bytes.count + 4 < max(8, size ?? 0) { bytes.append(0) }
        bytes[0] = UInt8((bytes.count + 4) / 4 - 1)
        return bytes + crc(bytes)
    }

    static func block(_ content: [UInt8], header: [UInt8] = header([0, 0x21, 1, 0]))
        -> (bytes: [UInt8], unpaddedSize: UInt64, outputSize: UInt64) {
        var payload: [UInt8] = []
        if !content.isEmpty {
            payload = [1, UInt8((content.count - 1) >> 8), UInt8((content.count - 1) & 0xff)] + content
        }
        payload.append(0)
        let padding = [UInt8](repeating: 0, count: (4 - payload.count % 4) % 4)
        let bytes = header + payload + padding + crc(content)
        return (bytes, UInt64(header.count + payload.count + 4), UInt64(content.count))
    }

    /// 一つの block だけの stream。
    static func archive(_ block: (bytes: [UInt8], unpaddedSize: UInt64, outputSize: UInt64)) -> [UInt8] {
        let index: [UInt8] = [0, 1] + vli(block.unpaddedSize) + vli(block.outputSize)
        return streamHeader + block.bytes + sealed(index)
    }

    /// Index を 4 byte 境界まで 0 で埋め、CRC と stream footer を付ける。
    static func sealed(_ index: [UInt8]) -> [UInt8] {
        var bytes = index
        while bytes.count % 4 != 0 { bytes.append(0) }
        bytes += crc(bytes)
        let footer = [UInt8](CompressedTarFramingTestSupport.le(UInt32(bytes.count / 4 - 1))) + flags
        return bytes + crc(footer) + footer + [0x59, 0x5a]
    }

    /// 正しい値に偏らせた無作為の block header。
    static func randomHeader(_ random: inout Random, payloadSize: UInt64, outputSize: UInt64) -> [UInt8] {
        let damaged: [[UInt8]] = [[0x80, 0], [UInt8](repeating: 0xff, count: 9), [0xff, 0xff]]
        let flags = random.pick([0, 0, 0, 1, 1, 2, 3, 0x40, 0x80, 0xc0, 0xc0, 0xc1, 0x04, 0x20] as [UInt8])
        var fields = [flags]
        for (bit, size) in [(UInt8(0x40), payloadSize), (0x80, outputSize)] where flags & bit != 0 {
            fields += random.pick([vli(size), vli(size), vli(size), vli(size), vli(size + 1)] + damaged)
        }
        let last = Int(flags & 3)
        for index in 0...last {
            let ids: [UInt64] = index == last ? [0x21, 0x21, 0x21, 0x21, 0x21, 0x21, 0x03, 0x0B]
                : [0x03, 0x04, 0x05, 0x0B, 0x0B, 0x21, (1 << 62) - 1, 1 << 62]
            let id = random.pick(ids)
            var properties: [UInt8] = []
            if index == last {
                properties = [random.pick([0, 0, 0, 1, 8, 16, 17, 39, 40, 41, 0xff])]
                if random.next() % 16 == 0 { properties = random.pick([[], [0, 0]]) }
            } else if id == 0x03 || random.next() % 8 == 0 {
                properties = [UInt8](repeating: 1, count: Int(random.next() % 5))
            }
            fields += random.next() % 24 == 0 ? random.pick(damaged) : vli(id)
            fields += random.next() % 24 == 0 ? random.pick(damaged + [vli(200), vli(1 << 62)]) : vli(UInt64(properties.count))
            fields += properties
        }
        // 途中で終わる field 列と、余りに 0 でない byte がある header。
        if random.next() % 16 == 0 { fields = Array(fields.prefix(Int(random.next() % UInt64(fields.count)) + 1)) }
        if random.next() % 16 == 0 { fields += [0, UInt8(truncatingIfNeeded: random.next())] }
        var bytes = header(fields, size: random.pick([0, 0, 0, 16, 64, 1_024]))
        if random.next() % 24 == 0 { bytes[bytes.count - 1] ^= 1 }
        return bytes
    }
}

/// 枠の走査を変える前の XZResourceValidator の写し。結果は文字列の列で返し、型の変更に依らない。
/// 参照仕様: https://tukaani.org/xz/xz-file-format.txt と LZMA2 の公開 control byte の配置。
private enum FrozenXZFraming {
    typealias Stream = (header: Range<UInt64>, flags: UInt16, checkSize: UInt64, blocks: [XZStreamLayout.Block],
                        index: Range<UInt64>, footer: Range<UInt64>)

    static func validate(source: any ByteSource, dictionaryLimit: UInt64,
                         recorder: CompressedTarMapRecorder? = nil) throws -> [String] {
        try layout(source: source, dictionaryLimit: dictionaryLimit, recorder: recorder).flatMap {
            ["stream \($0.header) \($0.flags) \($0.checkSize) \($0.index) \($0.footer)"] + $0.blocks.map { "\($0)" }
        }
    }

    static func describe(_ layout: XZStreamLayout) -> [String] {
        layout.streams.flatMap {
            ["stream \($0.headerRange) \($0.flags) \($0.checkSize) \($0.indexRange) \($0.footerRange)"] + $0.blocks.map { "\($0)" }
        }
    }

    static func layout(source: any ByteSource, dictionaryLimit: UInt64,
                       recorder: CompressedTarMapRecorder? = nil) throws -> [Stream] {
        guard source.length >= 24, source.length % 4 == 0 else { throw KaitoError.truncated }
        var reader = try ByteReader(source: source, bufferCapacity: 1_024)
        var streams: [Stream] = []
        repeat {
            let streamStart = reader.offset
            let header = try reader.readBytes(12)
            guard header.prefix(6) == Data([0xfd, 0x37, 0x7a, 0x58, 0x5a, 0]),
                  header[6] == 0, header[7] & 0xf0 == 0,
                  CRC32.checksum(Data(header[6..<8])) == littleEndian(header, at: 8) else {
                throw KaitoError.malformed("invalid XZ stream header")
            }
            let check = header[7] & 0x0f
            let checkSize: UInt64 = check == 0 ? 0 : UInt64(1) << ((Int(check) - 1) / 3 + 2)
            recorder?.beginXZ(at: streamStart, flags: UInt16(header[6]) | UInt16(header[7]) << 8, checkSize: checkSize)
            var blocks: UInt64 = 0
            var layoutBlocks: [XZStreamLayout.Block] = []
            var actualIndex = SHA256()
            var indexStart: UInt64
            while true {
                let blockStart = reader.offset
                let encodedSize = try reader.readUInt8()
                if encodedSize == 0 { indexStart = blockStart; break }
                let headerSize = (Int(encodedSize) + 1) * 4
                var block = Data([encodedSize])
                block.append(try reader.readBytes(headerSize - 1))
                let declared = try validateBlockHeader(block, dictionaryLimit: dictionaryLimit)
                let payloadStart = reader.offset
                let outputSize = try skipLZMA2Payload(&reader)
                let compressedSize = reader.offset - payloadStart
                if let size = declared.compressed, size != compressedSize {
                    throw KaitoError.malformed("XZ compressed block size mismatch")
                }
                if let size = declared.uncompressed, size != outputSize {
                    throw KaitoError.malformed("XZ uncompressed block size mismatch")
                }
                try zeros(&reader, count: (4 - compressedSize % 4) % 4)
                try reader.seek(to: Checked.add(reader.offset, checkSize))
                let unpaddedSize = try Checked.add(Checked.add(UInt64(headerSize), compressedSize), checkSize)
                hashRecord(&actualIndex, unpaddedSize, outputSize)
                blocks = try Checked.add(blocks, 1)
                recorder?.appendXZ(compressedRange: blockStart..<reader.offset, headerSize: UInt64(headerSize),
                                   payloadSize: compressedSize, unpaddedSize: unpaddedSize,
                                   outputSize: outputSize)
                layoutBlocks.append(.init(compressedRange: blockStart..<reader.offset, headerSize: UInt64(headerSize),
                                          payloadSize: compressedSize, unpaddedSize: unpaddedSize,
                                          outputSize: outputSize, dictionarySize: declared.dictionary,
                                          dictionaryProperty: declared.dictionaryProperty,
                                          filterCount: declared.filterCount,
                                          usesRISCVFilter: declared.usesRISCVFilter))
            }
            let records = try variableInteger(&reader)
            guard records == blocks else { throw KaitoError.malformed("XZ Index block count mismatch") }
            var storedIndex = SHA256()
            for _ in 0..<records {
                let unpadded = try variableInteger(&reader)
                let unpacked = try variableInteger(&reader)
                hashRecord(&storedIndex, unpadded, unpacked)
            }
            guard actualIndex.finalize() == storedIndex.finalize() else {
                throw KaitoError.malformed("XZ Index block sizes mismatch")
            }
            try zeros(&reader, count: (4 - (reader.offset - indexStart) % 4) % 4)
            // The native decoder validates Index CRC and payload checksums.
            _ = try reader.readUInt32LE()
            let indexSize = reader.offset - indexStart
            let footerStart = reader.offset
            let footer = try reader.readBytes(12)
            guard footer.suffix(2) == Data([0x59, 0x5a]),
                  footer[8] == header[6], footer[9] == header[7],
                  (UInt64(littleEndian(footer, at: 4)) + 1) * 4 == indexSize,
                  CRC32.checksum(Data(footer[4..<10])) == littleEndian(footer, at: 0) else {
                throw KaitoError.malformed("invalid XZ stream footer")
            }
            recorder?.endXZ(index: indexStart..<footerStart, footer: footerStart..<reader.offset)
            streams.append((streamStart..<(try Checked.add(streamStart, 12)), UInt16(header[6]) | UInt16(header[7]) << 8,
                            checkSize, layoutBlocks, indexStart..<footerStart, footerStart..<reader.offset))
            while reader.remaining > 0 {
                let offset = reader.offset
                if try reader.readUInt32LE() != 0 {
                    try reader.seek(to: offset)
                    break
                }
                recorder?.disable(.xzStreamPadding)
            }
        } while reader.remaining > 0
        return streams
    }

    private static func validateBlockHeader(_ header: Data, dictionaryLimit: UInt64) throws
        -> (compressed: UInt64?, uncompressed: UInt64?, dictionary: UInt64, dictionaryProperty: UInt8,
            filterCount: Int, usesRISCVFilter: Bool) {
        let size = header.count
        guard CRC32.checksum(Data(header.prefix(size - 4))) == littleEndian(header, at: size - 4) else {
            throw KaitoError.malformed("XZ block header checksum mismatch")
        }
        var reader = try ByteReader(source: DataByteSource(data: Data(header.prefix(size - 4))),
                                    offset: 1, bufferCapacity: 1_024)
        let flags = try reader.readUInt8()
        guard flags & 0x3c == 0 else { throw KaitoError.malformed("invalid XZ block flags") }
        let compressed = flags & 0x40 == 0 ? nil : try variableInteger(&reader)
        let uncompressed = flags & 0x80 == 0 ? nil : try variableInteger(&reader)
        let count = Int(flags & 3) + 1
        var dictionary: UInt64 = 0
        var dictionaryProperty: UInt8 = 0
        var usesRISCVFilter = false
        for index in 0..<count {
            let id = try variableInteger(&reader)
            let propertiesSize = try variableInteger(&reader)
            guard propertiesSize <= reader.remaining else { throw KaitoError.truncated }
            if index == count - 1 {
                guard id == 0x21, propertiesSize == 1 else {
                    throw KaitoError.unsupportedMethod("XZ final filter \(id)")
                }
                dictionaryProperty = try reader.readUInt8()
                dictionary = try LZMA2Decoder.dictionarySize(for: dictionaryProperty)
                try Checked.size(dictionary, limit: dictionaryLimit)
            } else {
                if id == 0x0B {
                    guard propertiesSize == 0 else {
                        throw KaitoError.malformed("XZ RISC-V filter has properties")
                    }
                    usesRISCVFilter = true
                }
                // 他の未知 filter の判定は native decoder に任せる。
                guard id != 0x21, id < (UInt64(1) << 62) else {
                    throw KaitoError.malformed("invalid XZ filter chain")
                }
                try reader.seek(to: Checked.add(reader.offset, propertiesSize))
            }
        }
        try zeros(&reader, count: reader.remaining)
        return (compressed, uncompressed, dictionary, dictionaryProperty, count, usesRISCVFilter)
    }

    /// Reads only chunk controls and sizes. No archive-sized allocation is made.
    private static func skipLZMA2Payload(_ reader: inout ByteReader) throws -> UInt64 {
        var output: UInt64 = 0
        while true {
            let control = try reader.readUInt8()
            if control == 0 { return output }
            let packed: UInt64
            let unpacked: UInt64
            if control < 0x80 {
                guard control == 1 || control == 2 else { throw KaitoError.malformed("invalid LZMA2 chunk") }
                packed = UInt64(try reader.readUInt16BE()) + 1
                unpacked = packed
            } else {
                unpacked = (UInt64(control & 0x1f) << 16) + UInt64(try reader.readUInt16BE()) + 1
                packed = UInt64(try reader.readUInt16BE()) + 1
                if control >= 0xc0 { _ = try reader.readUInt8() }
            }
            output = try Checked.add(output, unpacked)
            try reader.seek(to: Checked.add(reader.offset, packed))
        }
    }

    private static func variableInteger(_ reader: inout ByteReader) throws -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<9 {
            let byte = try reader.readUInt8()
            guard index == 0 || byte != 0 else { throw KaitoError.malformed("noncanonical XZ integer") }
            value |= UInt64(byte & 0x7f) << (7 * index)
            if byte & 0x80 == 0 { return value }
        }
        throw KaitoError.malformed("XZ integer exceeds 63 bits")
    }

    private static func zeros(_ reader: inout ByteReader, count: UInt64) throws {
        for _ in 0..<count {
            guard try reader.readUInt8() == 0 else { throw KaitoError.malformed("invalid XZ padding") }
        }
    }

    private static func littleEndian(_ data: Data, at index: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | (UInt32(data[index + $1]) << ($1 * 8)) }
    }

    private static func hashRecord(_ hash: inout SHA256, _ packed: UInt64, _ unpacked: UInt64) {
        var bytes = Data()
        for value in [packed, unpacked] {
            bytes.append(contentsOf: (0..<8).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
        }
        hash.update(data: bytes)
    }
}
