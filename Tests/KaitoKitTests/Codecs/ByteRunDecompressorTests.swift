import Foundation
@testable import KaitoKit
import Synchronization
import XCTest

/// 連続しない範囲の並びを順に返す decoder。
///
/// KAITOKIT_BYTE_RUN_PROBE=1 で、10,000 個の 512 byte の範囲を読む時間を `KAITOKIT-PROBE` 行で出す（無ければ skip）。
final class ByteRunDecompressorTests: XCTestCase {
    private typealias Run = (offset: UInt64, length: UInt64)

    /// `failure` を `failingOffset` から先の読み出しで投げる（nil なら 0 byte を返す）source。一回に `maximumRead` byte まで返す。
    private struct FaultSource: ByteSource {
        let data: Data
        var failingOffset: UInt64 = .max
        var failure: KaitoError?
        var maximumRead = Int.max
        var length: UInt64 { UInt64(data.count) }

        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            guard offset < length, !buffer.isEmpty else { return 0 }
            guard offset < failingOffset else {
                if let failure { throw failure }
                return 0
            }
            let count = Int(min(UInt64(min(buffer.count, maximumRead)), length - offset, failingOffset - offset))
            data.copyBytes(to: buffer, from: Int(offset)..<(Int(offset) + count))
            return count
        }
    }

    /// 読めた byte と、読み終えたか投げた error。
    private struct Reading: Equatable {
        var bytes = Data()
        var error: KaitoError?
    }

    private func reading(_ decoder: any Decompressor, bufferSize: Int) throws -> Reading {
        var result = Reading()
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        try buffer.withUnsafeMutableBytes { storage in
            while !decoder.isFinished {
                do {
                    let count = try decoder.read(into: storage)
                    guard count > 0 else { return XCTFail("no progress") }
                    result.bytes.append(contentsOf: storage[..<count])
                } catch let error as KaitoError {
                    result.error = error
                    return
                }
            }
        }
        return result
    }

    /// 512 byte の区画を 7 倍ずつ離れた順（10,000 と互いに素）に並べた 10,000 個の範囲。どの二つも隣り合わない。
    private static func scattered() -> (data: Data, runs: [Run], expected: Data) {
        let count = 10_000, size = 512
        var bytes = [UInt8](repeating: 0, count: count * size)
        var state: UInt32 = 1
        for position in bytes.indices {
            state = state &* 1_664_525 &+ 1_013_904_223
            bytes[position] = UInt8(truncatingIfNeeded: state >> 24)
        }
        var runs: [Run] = []
        var expected = Data(capacity: bytes.count)
        for index in 0..<count {
            let start = index * 7 % count * size
            runs.append((offset: UInt64(start), length: UInt64(size)))
            expected.append(contentsOf: bytes[start..<(start + size)])
        }
        return (Data(bytes), runs, expected)
    }

    func testTenThousandRunsReadTheSameWithEveryBufferSize() throws {
        let fixture = Self.scattered()
        for bufferSize in [1, 511, 513, 4_099, 65_536, 8_388_608] {
            let decoder = ByteRunDecompressor(source: DataByteSource(fixture.data), runs: fixture.runs)
            let result = try reading(decoder, bufferSize: bufferSize)
            XCTAssertNil(result.error)
            XCTAssertTrue(result.bytes == fixture.expected, "buffer \(bufferSize)")
        }
        let stream = try EntryStream(decompressor: ByteRunDecompressor(source: DataByteSource(fixture.data), runs: fixture.runs),
                                     length: UInt64(fixture.expected.count), expectedCRC32: CRC32.checksum(Array(fixture.expected)),
                                     entryIndex: 0, limits: ReadLimits())
        XCTAssertTrue(try stream.readAll() == fixture.expected)
    }

    /// 隣り合う byte が 13 ずつ違う本文。
    private static func ramp(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: index &* 13) }
        return Data(bytes)
    }

    func testBytesBeforeAFailingRunAreReturnedFirst() throws {
        let data = Self.ramp(4_000)
        let runs: [Run] = [(100, 700), (0, 50), (1_000, 1_500), (3_000, 300)]
        var expected = Data()
        for run in runs { expected.append(data[Int(run.offset)..<Int(run.offset + run.length)]) }
        let failures: [(failure: KaitoError?, error: KaitoError)] = [(nil, .truncated), (.io(5), .io(5))]
        let outsideRuns: [(run: Run, error: KaitoError)] = [
            ((offset: 3_990, length: 11), .truncated), ((offset: 4_001, length: 1), .truncated),
            ((offset: .max, length: 2), .malformed("unsigned integer addition overflow")),
        ]
        for bufferSize in [1, 3, 64, 750, 751, 8_192] {
            for maximumRead in [Int.max, 97, 1] {
                // 健全な source は、短く返しても同じ本文になる。
                let healthy = ByteRunDecompressor(source: FaultSource(data: data, maximumRead: maximumRead), runs: runs)
                XCTAssertEqual(try reading(healthy, bufferSize: bufferSize), Reading(bytes: expected), "\(bufferSize) \(maximumRead)")
                // 三つ目の範囲の途中で source が尽きるか誤りを返す。
                for (failure, error) in failures {
                    let source = FaultSource(data: data, failingOffset: 1_234, failure: failure, maximumRead: maximumRead)
                    XCTAssertEqual(try reading(ByteRunDecompressor(source: source, runs: runs), bufferSize: bufferSize),
                                   Reading(bytes: Data(expected.prefix(984)), error: error), "\(bufferSize) \(maximumRead)")
                }
                // 範囲が source の終わりを越えるなら、その範囲の byte は一つも返さない。
                for (run, error) in outsideRuns {
                    let source = FaultSource(data: data, maximumRead: maximumRead)
                    let outside = ByteRunDecompressor(source: source, runs: [runs[0], runs[1], run, runs[3]])
                    XCTAssertEqual(try reading(outside, bufferSize: bufferSize), Reading(bytes: Data(expected.prefix(750)), error: error), "\(run)")
                }
            }
        }
    }

    /// 範囲・#00・inline と、先頭・途中・末尾の長さ 0 の区間。長さ 0 の範囲は位置を見ない。
    func testSegmentsOfEveryKindReadInOrderAndEmptyOnesAreSkipped() throws {
        let data = Self.ramp(300)
        let segments: [ByteRunDecompressor.Segment] = [
            .zero(0), .range(ByteRange(offset: 400, length: 0)), .range(ByteRange(offset: 5, length: 20)), .zero(33), .inline([]),
            .inline([1, 2, 3]), .inline([4]), .range(ByteRange(offset: 200, length: 100)), .zero(1),
            .range(ByteRange(offset: .max, length: 0)), .range(ByteRange(offset: 0, length: 7)), .inline([9]), .zero(0),
        ]
        var expected = Data(data[5..<25])
        expected.append(Data(count: 33))
        expected.append(contentsOf: [1, 2, 3, 4])
        expected.append(data[200..<300])
        expected.append(0)
        expected.append(data[0..<7])
        expected.append(9)
        for bufferSize in [1, 3, 20, 57, 4_096] {
            for maximumRead in [Int.max, 6] {
                let decoder = ByteRunDecompressor(source: FaultSource(data: data, maximumRead: maximumRead), segments: segments)
                // `reading` は `isFinished` で止まるので、末尾の空の区間のための余分な呼出しは無い。
                XCTAssertEqual(try reading(decoder, bufferSize: bufferSize), Reading(bytes: expected), "\(bufferSize) \(maximumRead)")
                let stream = try EntryStream(decompressor: ByteRunDecompressor(source: DataByteSource(data), segments: segments),
                                             length: UInt64(expected.count), expectedCRC32: nil, entryIndex: 0, limits: ReadLimits())
                XCTAssertEqual(try drain(stream, bufferSize: bufferSize), expected)
            }
        }
        let empty = ByteRunDecompressor(source: DataByteSource(data), segments: [.zero(0), .inline([]), .range(ByteRange(offset: 1, length: 0))])
        XCTAssertTrue(empty.isFinished)
        XCTAssertEqual(try reading(ByteRunDecompressor(source: DataByteSource(data), runs: [(0, 0), (3, 2), (900, 0)]), bufferSize: 8),
                       Reading(bytes: Data(data[3..<5])))
    }

    func testAFailingRangeAfterOtherSegmentsKeepsTheirBytes() throws {
        let segments: [ByteRunDecompressor.Segment] = [.inline([1, 2]), .zero(3), .range(ByteRange(offset: 8, length: 3)), .zero(5)]
        for bufferSize in [1, 4, 64] {
            XCTAssertEqual(try reading(ByteRunDecompressor(source: DataByteSource(Data(count: 10)), segments: segments), bufferSize: bufferSize),
                           Reading(bytes: Data([1, 2, 0, 0, 0]), error: .truncated))
        }
    }

    func testInvalidByteCountsFromTheSourceAreMalformed() throws {
        struct LyingSource: ByteSource {
            let extra: Int
            let length: UInt64 = 100
            func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
                buffer.initializeMemory(as: UInt8.self, repeating: 9)
                if offset < 50 { return buffer.count }
                return extra < 0 ? -1 : buffer.count + extra
            }
        }
        let expected = Reading(bytes: Data(repeating: 9, count: 10), error: .malformed("ByteSource returned an invalid byte count"))
        for extra in [-1, 1] {
            let decoder = ByteRunDecompressor(source: LyingSource(extra: extra), runs: [(0, 10), (60, 10)])
            XCTAssertEqual(try reading(decoder, bufferSize: 64), expected)
        }
    }

    func testOneReadFillsTheBufferAcrossSegments() throws {
        let fixture = Self.scattered()
        let decoder = ByteRunDecompressor(source: DataByteSource(fixture.data), runs: fixture.runs)
        var counts: [Int] = []
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while !decoder.isFinished { counts.append(try buffer.withUnsafeMutableBytes { try decoder.read(into: $0) }) }
        // 5,120,000 byte = 78 × 65,536 + 8,192。
        var expected = [Int](repeating: 65_536, count: 78)
        expected.append(8_192)
        XCTAssertEqual(counts, expected)
    }

    func testAFailureInALaterRunIsRaisedByTheNextRead() throws {
        let data = Self.ramp(4_000)
        var prefix = Data(data[100..<800])
        prefix.append(data[0..<50])
        prefix.append(data[1_000..<1_234])
        let failures: [(failure: KaitoError?, error: KaitoError)] = [(nil, .truncated), (.io(5), .io(5))]
        for (failure, error) in failures {
            let source = CallCountingByteSource(FaultSource(data: data, failingOffset: 1_234, failure: failure))
            let decoder = ByteRunDecompressor(source: source, runs: [(100, 700), (0, 50), (1_000, 1_500)])
            var buffer = [UInt8](repeating: 0, count: 8_192)
            XCTAssertEqual(try buffer.withUnsafeMutableBytes { try decoder.read(into: $0) }, 984)
            XCTAssertEqual(Data(buffer[..<984]), prefix)
            XCTAssertFalse(decoder.isFinished)
            let calls = source.readCount
            XCTAssertThrowsError(try buffer.withUnsafeMutableBytes { try decoder.read(into: $0) }) { XCTAssertEqual($0 as? KaitoError, error) }
            XCTAssertEqual(source.readCount, calls, "the recorded failure must not read the source again")
        }
    }

    func testHintsTheFirstRangeOnce() throws {
        final class HintSource: ByteSourceReadAhead {
            let length: UInt64 = 64 << 20
            let hints = Mutex<[Range<UInt64>]>([])
            func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
                buffer.initializeMemory(as: UInt8.self, repeating: 1)
                return buffer.count
            }
            func hintReadAhead(offset: UInt64, count: UInt64) { hints.withLock { $0.append(offset..<(offset + count)) } }
        }
        let source = HintSource()
        let megabyte: UInt64 = 1 << 20
        let segments: [ByteRunDecompressor.Segment] = [
            .zero(5), .range(ByteRange(offset: megabyte, length: 20 * megabyte)), .range(ByteRange(offset: 40 * megabyte, length: 3 * megabyte)),
        ]
        let decoder = ByteRunDecompressor(source: source, segments: segments)
        let hinted: Range<UInt64> = megabyte..<(17 * megabyte)
        XCTAssertEqual(source.hints.withLock { $0 }, [hinted])
        XCTAssertEqual(try reading(decoder, bufferSize: 1 << 20).bytes.count, 5 + Int(23 * megabyte))
        XCTAssertEqual(source.hints.withLock { $0.count }, 1)
        // source を越える範囲は読み出しで truncated になるので、通知しない。
        _ = ByteRunDecompressor(source: source, runs: [(offset: 63 * megabyte, length: 2 * megabyte)])
        XCTAssertEqual(source.hints.withLock { $0.count }, 1)
    }

    func testFinishesWithTheLastByteOfTheLastRun() throws {
        let source = DataByteSource(Data([1, 2, 3, 4, 5]))
        let decoder = ByteRunDecompressor(source: source, runs: [(3, 2), (0, 1)])
        var buffer = [UInt8](repeating: 0, count: 2)
        try buffer.withUnsafeMutableBytes { storage in
            XCTAssertFalse(decoder.isFinished)
            XCTAssertEqual(try decoder.read(into: UnsafeMutableRawBufferPointer(rebasing: storage[..<0])), 0)
            XCTAssertEqual(try decoder.read(into: storage), 2)
            XCTAssertFalse(decoder.isFinished)
            XCTAssertEqual(try decoder.read(into: UnsafeMutableRawBufferPointer(rebasing: storage[..<1])), 1)
            XCTAssertTrue(decoder.isFinished)
            XCTAssertEqual(try decoder.read(into: storage), 0)
            XCTAssertTrue(decoder.isFinished)
        }
        XCTAssertEqual(buffer, [1, 5])
        XCTAssertTrue(ByteRunDecompressor(source: source, runs: []).isFinished)
    }

    // MARK: - 計測

    func testScaleProbe() throws {
        guard ProcessInfo.processInfo.environment["KAITOKIT_BYTE_RUN_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_BYTE_RUN_PROBE=1 to measure reading 10,000 runs")
        }
        let fixture = Self.scattered()
        let source = DataByteSource(fixture.data)
        for bufferSize in [4_096, 65_536, 1_048_576] {
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            var samples: [Double] = []
            // 一つの標本は 20 回の読み通し。最初の標本は暖機として捨てる。
            for round in 0..<16 {
                var total = 0
                let start = ContinuousClock.now
                for _ in 0..<20 {
                    let stream = try EntryStream(decompressor: ByteRunDecompressor(source: source, runs: fixture.runs),
                                                 length: UInt64(fixture.expected.count), expectedCRC32: nil, entryIndex: 0, limits: ReadLimits())
                    try buffer.withUnsafeMutableBytes { while stream.remaining > 0 { total += try stream.read(into: $0) } }
                }
                let elapsed = start.duration(to: .now).components
                XCTAssertEqual(total, 20 * fixture.expected.count)
                let milliseconds = Double(elapsed.seconds) * 1e3 + Double(elapsed.attoseconds) / 1e15
                if round > 0 { samples.append(milliseconds / 20) }
            }
            samples.sort()
            let result = String(format: "%.4f\tmin\t%.4f", samples[samples.count / 2], samples[0])
            print("KAITOKIT-PROBE\tbyte-run\tbuffer\t\(bufferSize)\tms_per_pass\t\(result)")
        }
    }
}
