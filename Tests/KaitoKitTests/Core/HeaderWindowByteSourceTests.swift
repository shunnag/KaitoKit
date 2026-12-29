import Foundation
import XCTest
@testable import KaitoKit

final class HeaderWindowByteSourceTests: XCTestCase {
    func testRandomReadsMatchBaseBytes() throws {
        let data = Data((0..<(2 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 71) })
        let base = DataByteSource(data: data)
        let window = HeaderWindowByteSource(base: base, planner: HeaderReadPlanner(.adaptive))
        var seed: UInt64 = 943
        for _ in 0..<10_000 {
            seed = seed &* 6364136223846793005 &+ 1
            let offset = Int(seed % UInt64(data.count + 1024))
            seed = seed &* 6364136223846793005 &+ 1
            let requested = Int(seed % 4096)
            let count = min(requested, max(0, data.count - offset))
            var bytes = [UInt8](repeating: 0, count: requested)
            let actual = try bytes.withUnsafeMutableBytes { try window.read(into: $0, at: UInt64(offset)) }
            XCTAssertLessThanOrEqual(actual, count)
            XCTAssertEqual(Array(bytes.prefix(actual)), Array(data.dropFirst(offset).prefix(actual)))
            if actual < count {
                XCTAssertEqual(try readByteRange(source: window, offset: UInt64(offset + actual), count: count - actual), Array(data[(offset + actual)..<(offset + count)]))
            }
        }
    }

    func testShortBaseReadsAndEOFMatchBase() throws {
        let base = ShortSource()
        let window = HeaderWindowByteSource(base: base, planner: HeaderReadPlanner(.adaptive))
        XCTAssertEqual(try readByteRange(source: window, offset: 0, count: 27), Array(0..<27))
        var bytes = [UInt8](repeating: 0, count: 50)
        XCTAssertEqual(try bytes.withUnsafeMutableBytes { try window.read(into: $0, at: 25) }, 2)
        XCTAssertEqual(try bytes.withUnsafeMutableBytes { try window.read(into: $0, at: 27) }, 0)
        let truncated = HeaderWindowByteSource(base: ShortSource(length: 40), planner: HeaderReadPlanner(.adaptive))
        XCTAssertThrowsError(try readByteRange(source: truncated, offset: 0, count: 28)) {
            XCTAssertEqual($0 as? KaitoError, .truncated)
        }
    }

    func testBaseErrorsPropagateUnchanged() {
        let window = HeaderWindowByteSource(base: ShortSource(fails: true), planner: HeaderReadPlanner(.adaptive))
        XCTAssertThrowsError(try readByteRange(source: window, offset: 0, count: 1)) { XCTAssertEqual($0 as? KaitoError, .io(5)) }
    }

    /// 窓より大きくない先読みの無い要求は一度だけ読み、その誤りをそのまま返す。
    func testRequestWithoutSpeculationKeepsOneReadAndItsError() {
        for request in [16 << 10, 20_000] {
            let base = ReadFaultByteSource(count: 64 << 10, fault: 10_000)
            let window = HeaderWindowByteSource(base: base, planner: HeaderReadPlanner(.fixed(16 << 10)))
            XCTAssertThrowsError(try readByteRange(source: window, offset: 0, count: request)) {
                XCTAssertEqual($0 as? ReadFaultByteSource.Fault, ReadFaultByteSource.Fault(offset: 0, count: request))
            }
            XCTAssertEqual(base.takeAttempts(), [0..<request])
        }
    }

    /// 取消しは読み直さずに伝える。次の読み出しはまた窓で読む。
    func testCancellationIsReportedAfterOneRead() throws {
        let base = ReadFaultByteSource(count: 64 << 10, fault: 10_000, error: CancellationError())
        let window = HeaderWindowByteSource(base: base, planner: HeaderReadPlanner(.fixed(16 << 10)))
        XCTAssertThrowsError(try readByteRange(source: window, offset: 0, count: 100)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(base.takeAttempts(), [0..<(16 << 10)])
        base.fail(at: nil)
        XCTAssertEqual(try readByteRange(source: window, offset: 0, count: 100), base.bytes(0..<100))
        XCTAssertEqual(base.takeAttempts(), [0..<(16 << 10)])
    }

    /// 読める入力への要求の位置と大きさ。
    func testHealthyReadsFollowThePlanner() throws {
        let base = ReadFaultByteSource(count: 4 << 20)
        let fixed = HeaderWindowByteSource(base: base, planner: HeaderReadPlanner(.fixed(16 << 10)))
        for offset in [0, 9_000, 16_380, 40_000, 41_000] {
            XCTAssertEqual(try readByteRange(source: fixed, offset: UInt64(offset), count: 100), base.bytes(offset..<offset + 100))
        }
        XCTAssertEqual(base.takeAttempts(), [0..<16_384, 16_384..<32_768, 40_000..<56_384])

        let bounded = HeaderWindowByteSource(base: base, planner: HeaderReadPlanner(.fixed(16 << 10)), maximumReadSize: 1_000)
        XCTAssertEqual(try readByteRange(source: bounded, offset: 10, count: 100), base.bytes(10..<110))
        XCTAssertEqual(try readByteRange(source: bounded, offset: 5_000, count: 2_500), base.bytes(5_000..<7_500))
        XCTAssertEqual(base.takeAttempts(), [10..<1_010, 5_000..<6_000, 6_000..<7_000, 7_000..<7_500])

        let adaptive = HeaderWindowByteSource(base: base, planner: HeaderReadPlanner(.adaptive))
        XCTAssertEqual(try readByteRange(source: adaptive, offset: 0, count: 100), base.bytes(0..<100))
        adaptive.noteBlock(offset: 0, nextOffset: 4_096)
        XCTAssertEqual(try readByteRange(source: adaptive, offset: 1 << 20, count: 100), base.bytes((1 << 20)..<(1 << 20) + 100))
        XCTAssertEqual(base.takeAttempts(), [0..<16_384, (1 << 20)..<(1 << 20) + (256 << 10)])
    }

    func testSeededRegionsServeWithoutBaseReads() throws {
        let base = CallCountingByteSource(DataByteSource(data: Data(0..<100)))
        let window = HeaderWindowByteSource(base: base, planner: HeaderReadPlanner(.fixed(16 << 10)))
        window.seed(offset: 10, bytes: Array(10..<20))
        window.seed(offset: 70, bytes: Array(70..<80))
        XCTAssertEqual(try readByteRange(source: window, offset: 12, count: 8), Array(12..<20))
        XCTAssertEqual(try readByteRange(source: window, offset: 70, count: 10), Array(70..<80))
        XCTAssertEqual(base.readCount, 0)
    }

    func testWindowNeverExceedsOneMebibyte() throws {
        let base = CallCountingByteSource(DataByteSource(data: Data(repeating: 9, count: 4 << 20)))
        let window = HeaderWindowByteSource(base: base, planner: HeaderReadPlanner(.adaptive))
        _ = try readByteRange(source: window, offset: 0, count: 1)
        window.noteBlock(offset: 0, nextOffset: 32 << 10)
        base.reset()
        _ = try readByteRange(source: window, offset: 1 << 20, count: 1)
        XCTAssertEqual(base.readBytes, 1 << 20)
    }
}

private struct ShortSource: ByteSource {
    let fails: Bool
    let length: UInt64
    init(fails: Bool = false, length: UInt64 = 27) { self.fails = fails; self.length = length }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        if fails { throw KaitoError.io(5) }
        guard offset < min(length, 27) else { return 0 }
        let count = min(3, buffer.count, Int(min(length, 27) - offset))
        for index in 0..<count { buffer[index] = UInt8(offset) + UInt8(index) }
        return count
    }
}

/// 読めない byte を一つ持ち、失敗した分も含めて受けた要求を記録する source。
final class ReadFaultByteSource: ByteSource, @unchecked Sendable {
    /// 失敗した要求そのもの。どの大きさの読み出しの誤りが表に出たかを見分ける。
    struct Fault: Error, Equatable {
        let offset, count: Int
    }

    private let data: [UInt8]
    private let error: (any Error)?
    /// 読めない byte に触れる要求には手前までを短く返し、そこから始まる要求で失敗する。
    private let returnsReadablePrefix: Bool
    private let lock = NSLock()
    private var fault: Int?
    private var attempts: [Range<Int>] = []
    var length: UInt64 { UInt64(data.count) }

    init(_ data: [UInt8], fault: Int? = nil, returnsReadablePrefix: Bool = false, error: (any Error)? = nil) {
        self.data = data
        self.fault = fault
        self.returnsReadablePrefix = returnsReadablePrefix
        self.error = error
    }

    convenience init(count: Int, fault: Int? = nil, returnsReadablePrefix: Bool = false, error: (any Error)? = nil) {
        self.init((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 71 &+ $0 >> 8) }, fault: fault,
                  returnsReadablePrefix: returnsReadablePrefix, error: error)
    }

    func bytes(_ range: Range<Int>) -> [UInt8] { Array(data[range]) }
    func fail(at offset: Int?) { lock.withLock { fault = offset } }
    func takeAttempts() -> [Range<Int>] {
        lock.withLock {
            defer { attempts = [] }
            return attempts
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        guard !buffer.isEmpty, offset < length else { return 0 }
        let start = Int(offset)
        var end = min(data.count, start + buffer.count)
        let fault = lock.withLock {
            attempts.append(start..<end)
            return self.fault
        }
        if let fault, (start..<end).contains(fault) {
            guard returnsReadablePrefix, fault > start else { throw error ?? Fault(offset: start, count: end - start) }
            end = fault
        }
        buffer.copyBytes(from: data[start..<end])
        return end - start
    }
}
