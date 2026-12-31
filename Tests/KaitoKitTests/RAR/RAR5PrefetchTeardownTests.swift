import Foundation
@testable import KaitoKit
import XCTest

// Provenance:
// - The gated source and the abandonment assertions follow KaitoKit's own
//   RAR4PrefetchTests; compressed members come from RAR5DecoderTests and
//   RAR5TestSupport.
// No unrar, 7-Zip, XADMaster, or The Unarchiver source was used.

/// Dropping a RAR5Reader while a prefetch batch is still decoding: the running
/// job retains the scheduler, so only an explicit abandon ends the batch early.
final class RAR5PrefetchTeardownTests: XCTestCase {
    /// A batch polls its stop flag before every eighth member.
    private static let pollInterval = 8

    private func makeArchive(count: Int) -> Data {
        RAR5TestSupport.archive(blocks: (0..<count).map { index in
            let payload = Data(repeating: UInt8(truncatingIfNeeded: index), count: 64)
            return RAR5TestSupport.storedFile(
                name: "entry-\(index).bin",
                contents: RAR5DecoderTests.literalBlock(byte: payload[0], count: payload.count),
                unpackedSize: UInt64(payload.count), dataCRC32: CRC32.checksum(payload),
                compressionInfo: (3 << 7) | (5 << 10) // method 3, 4 MiB
            )
        })
    }

    private func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: 5)
        while !condition() {
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.002)
        }
        return true
    }

    func testReaderDeinitStopsAnInFlightBatchAndReleasesHeldBytes() throws {
        try XCTSkipIf(LeafDecodePool.shared.capacity < 2, "needs two workers")
        let count = 40
        let source = GatedPackedSource(makeArchive(count: count))
        defer { source.release.signal() }
        var reader: RAR5Reader? = try RAR5Reader(source: source, options: ReaderOptions(decodeThreads: 2))
        weak let weakReader = reader
        let offsets = try XCTUnwrap(reader?.recordsForTesting).map { $0.packedSegments[0].offset }
        // Entry 0 is read by the consumer; 1..<40 form one batch, held on its first member.
        source.arm(at: offsets[1])
        let first = try XCTUnwrap(reader?.entries.first)
        _ = try reader?.stream(for: first, limits: ReadLimits()).readAll()
        XCTAssertEqual(source.entered.wait(timeout: .now() + 5), .success)
        let prefetcher = try XCTUnwrap(reader?.prefetcherForTesting)
        XCTAssertEqual(prefetcher.runningBatchCount, 1)
        XCTAssertGreaterThan(prefetcher.heldByteCount, 0)

        reader = nil
        XCTAssertNil(weakReader, "workers must not retain the reader")
        XCTAssertEqual(prefetcher.runningBatchCount, 0)
        XCTAssertEqual(prefetcher.liveBatchCount, 0)
        XCTAssertNil(try prefetcher.take(1)?.data)

        source.release.signal()
        XCTAssertTrue(waitUntil { prefetcher.heldByteCount == 0 }, "held \(prefetcher.heldByteCount) bytes")
        XCTAssertEqual(((1 + Self.pollInterval)..<count).filter { source.requested(offsets[$0]) }, [],
                       "shouldStop ends the batch at its next poll")
    }

    /// Nothing but the running job keeps the scheduler here, as in an ordinary
    /// caller. A finished, untaken batch is freed at once; the held one follows.
    func testReaderDeinitReturnsTheSharedBudgetWithoutDecodingTheRest() throws {
        try XCTSkipIf(LeafDecodePool.shared.capacity < 2, "needs two workers")
        let batch = IndependentEntryPrefetcher.batchMemberLimit
        let count = 1 + 2 * batch
        let source = GatedPackedSource(makeArchive(count: count))
        defer { source.release.signal() }
        let budget = ParallelDecodeMemoryBudget(capacity: 64 * 1_024 * 1_024)
        let (offsets, reserved) = try ParallelDecodeMemoryBudget.$active.withValue(budget) { () -> ([UInt64], Int) in
            let reader = try RAR5Reader(source: source, options: ReaderOptions(decodeThreads: 2))
            let offsets = reader.recordsForTesting.map { $0.packedSegments[0].offset }
            source.arm(at: offsets[1])
            _ = try reader.stream(for: reader.entries[0], limits: ReadLimits()).readAll()
            XCTAssertEqual(source.entered.wait(timeout: .now() + 5), .success)
            XCTAssertTrue(waitUntil {
                reader.prefetcherForTesting?.runningBatchCount == 1
            }, "the second batch finishes while the first is held")
            XCTAssertEqual(reader.prefetcherForTesting?.liveBatchCount, 2)
            XCTAssertTrue(source.requested(offsets[count - 1]))
            return (offsets, budget.capacity - budget.availableBytes)
        }
        XCTAssertTrue(waitUntil { budget.capacity - budget.availableBytes < reserved },
                      "the finished batch is freed while the held one is still decoding")
        XCTAssertLessThan(budget.availableBytes, budget.capacity, "the held batch still owns its reservation")
        source.release.signal()
        XCTAssertTrue(waitUntil { budget.availableBytes == budget.capacity },
                      "\(budget.capacity - budget.availableBytes) bytes are still reserved")
        XCTAssertEqual(((1 + Self.pollInterval)...batch).filter { source.requested(offsets[$0]) }, [],
                       "shouldStop ends the batch at its next poll")
    }
}

/// Records every packed read and blocks the one at the armed offset.
private final class GatedPackedSource: ByteSource, @unchecked Sendable {
    private let base: DataByteSource
    private let lock = NSLock()
    private var target: UInt64?
    private var requests: Set<UInt64> = []
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    var length: UInt64 { base.length }

    init(_ data: Data) { base = DataByteSource(data) }
    func arm(at offset: UInt64) { lock.withLock { target = offset; requests.removeAll() } }
    func requested(_ offset: UInt64) -> Bool { lock.withLock { requests.contains(offset) } }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        let gated = lock.withLock {
            requests.insert(offset)
            return target == offset
        }
        if gated {
            entered.signal()
            guard release.wait(timeout: .now() + 10) == .success else { throw KaitoError.truncated }
        }
        return try base.read(into: buffer, at: offset)
    }
}
