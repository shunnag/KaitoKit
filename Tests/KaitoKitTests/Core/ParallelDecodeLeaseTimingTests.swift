import Foundation
import Synchronization
@testable import KaitoKit
import XCTest

/// 並列復号の予算が、Dispatch の worker が葉の closure を手放す時刻に左右されずに戻ることの試験。
/// worker を body の直後で止め、consumer が先に進む順序を固定する。
final class ParallelDecodeLeaseTimingTests: XCTestCase {
    // MARK: - decoder から見える予算

    func testIndependentUnitsReturnTheirBudgetWhileAWorkerIsParked() throws {
        let payloads = (0..<4).map { Data(repeating: UInt8($0 + 1), count: 1_000 + $0) }
        try assertBudgetReturns(capacity: 1 << 20, expected: payloads.reduce(Data(), +)) {
            try XCTUnwrap(ParallelIndependentDecompressor(
                units: payloads.map(Self.unit), limits: ReadLimits(), workers: 2))
        }
    }

    func testXZReturnsItsBudgetWhileAWorkerIsParked() throws {
        let body = ParallelXZTestSupport.random(300_001), diagnostics = ParallelXZDecompressor.Diagnostics()
        let packed = try CompressedTarFramingTestSupport.xz(body, chunkSize: ParallelXZTestSupport.blockSize).data
        try assertBudgetReturns(capacity: 64 << 20, expected: body) {
            try ParallelXZDecompressor(source: DataByteSource(packed), limits: ReadLimits(), workers: 2,
                                       targetJobOutput: ParallelXZTestSupport.blockSize, diagnostics: diagnostics)
        }
        XCTAssertFalse(diagnostics.fellBackToSerial)
    }

    /// bzip2 の decoder は、読み終えた時に放棄せずに葉の結果を手放す。
    func testBzip2ReturnsItsBudgetWhileAWorkerIsParked() throws {
        let body = ParallelXZTestSupport.random(600_003), diagnostics = ParallelBzip2Decompressor.Diagnostics()
        let packed = try CompressedTarFramingTestSupport.bzip2(body, level: 1, chunkSize: body.count).data
        try assertBudgetReturns(capacity: 256 << 20, expected: body) {
            try ParallelBzip2Decompressor(source: DataByteSource(packed), workers: 2, diagnostics: diagnostics)
        }
        XCTAssertFalse(diagnostics.fellBackToSerial)
        XCTAssertGreaterThan(diagnostics.decodedRunCount, 2)
    }

    /// 直列での再実行と、失敗した decoder が持つ単位の入力も予算に数える。葉を放棄しても decoder が残る間は返さない。
    func testReplayingAndFailedUnitDecoderKeepsItsBudget() throws {
        let budget = ParallelDecodeMemoryBudget(capacity: 1 << 20), first = Data(repeating: 1, count: 1_000)
        let partial = Data("partial".utf8)
        try ParallelDecodeMemoryBudget.$active.withValue(budget) {
            let damaged = try ParallelIndependentDecompressor.Unit(outputSize: 1_000, scratchBytes: 0) {
                DamagedDecompressor(partial)
            }
            let diagnostics = ParallelIndependentDecompressor.Diagnostics()
            var decoder = try ParallelIndependentDecompressor(
                units: [Self.unit(first), damaged, Self.unit(first)], limits: ReadLimits(), workers: 2, diagnostics: diagnostics)
            let available = budget.availableBytes
            XCTAssertLessThan(available, budget.capacity)
            var output = Data(), buffer = [UInt8](repeating: 0, count: 1_000)
            while output.count < first.count + partial.count {
                let count = try buffer.withUnsafeMutableBytes { try XCTUnwrap(decoder).read(into: $0) }
                output.append(contentsOf: buffer.prefix(count))
            }
            XCTAssertEqual(output, first + partial)
            Self.wait { diagnostics.liveWorkers == 0 }
            XCTAssertEqual(budget.availableBytes, available, "the serial replay is covered by the decoder's grant")
            XCTAssertThrowsError(try buffer.withUnsafeMutableBytes { try XCTUnwrap(decoder).read(into: $0) })
            XCTAssertEqual(budget.availableBytes, available, "the failed decoder still holds its units")
            decoder = nil
            Self.wait { budget.availableBytes == budget.capacity }
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
    }

    // MARK: - OrderedLeafResults

    func testAbandonReturnsTheBudgetAtOnceWhenNoLeafRuns() {
        withParkedWorkers(capacity: 64) { budget, parking in
            let leaves = Self.leaves(budget)
            for id in 0..<2 { leaves.submit(id: id) { id } }
            XCTAssertTrue(parking.waitForParkedWorkers(2))
            XCTAssertEqual(budget.availableBytes, 0, "unread results keep the budget")
            leaves.abandon()
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
    }

    func testLettingGoOfTheResultsReturnsTheBudgetWithoutAbandoning() throws {
        try withParkedWorkers(capacity: 64) { budget, parking in
            var leaves: OrderedLeafResults<Int>? = Self.leaves(budget)
            leaves!.submit(id: 0) { [leaves] in leaves!.isAbandoned ? 1 : 0 }
            XCTAssertTrue(parking.waitForParkedWorkers(1))
            XCTAssertEqual(try leaves!.take(0), 0)
            XCTAssertEqual(budget.availableBytes, 0)
            leaves = nil
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
    }

    /// 放棄した時に実行中の葉は、body を終えて入力を手放すまで予算を持つ。その後は worker を待たない。
    func testRunningLeafKeepsTheBudgetUntilItsBodyEnds() {
        withParkedWorkers(capacity: 64) { budget, parking in
            let leaves = Self.leaves(budget), seen = Mutex<[Int]>([])
            let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            leaves.submit(id: 0) { [input = Input { seen.withLock { $0.append(budget.availableBytes) } }] in
                started.signal()
                XCTAssertEqual(resume.wait(timeout: .now() + 10), .success)
                return withExtendedLifetime(input) { 0 }
            }
            XCTAssertEqual(started.wait(timeout: .now() + 10), .success)
            leaves.abandon()
            XCTAssertEqual(budget.availableBytes, 0, "a running leaf keeps the budget after abandon")
            XCTAssertEqual(seen.withLock { $0 }, [])
            resume.signal()
            XCTAssertTrue(parking.waitForParkedWorkers(1))
            XCTAssertEqual(seen.withLock { $0 }, [0], "the leaf's input is freed before its bytes are returned")
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
    }

    /// Dispatch に渡ったまま始まらない葉の入力も、予算より先に手放す。
    func testAbandonFreesAnUnstartedLeafBeforeReturningTheBudget() throws {
        let budget = ParallelDecodeMemoryBudget(capacity: 64), seen = Mutex<[Int]>([])
        let blocks = Mutex<[@Sendable () -> Void]>([])
        let pool = LeafDecodePool(capacity: 1, executor: { block in blocks.withLock { $0.append(block) } })
        let leaves = Self.leaves(budget, pool: pool)
        for id in 0..<2 {
            leaves.submit(id: id) { [input = Input { seen.withLock { $0.append(budget.availableBytes) } }] in
                XCTFail("an abandoned leaf must not run")
                return withExtendedLifetime(input) { id }
            }
        }
        XCTAssertEqual(blocks.withLock { $0.count }, 1, "one leaf is dispatched, the other waits for a slot")
        leaves.abandon()
        XCTAssertEqual(seen.withLock { $0 }, [0, 0])
        XCTAssertEqual(budget.availableBytes, budget.capacity)
        while let block = blocks.withLock({ $0.popLast() }) { block() }
        XCTAssertEqual(pool.runningJobs, 0)
    }

    // MARK: - support

    /// worker を止めたまま decoder を読み終えて手放し、その時点で予算が全部戻ることを確かめる。
    private func assertBudgetReturns(capacity: UInt64, expected: Data, _ make: () throws -> any Decompressor) throws {
        try withParkedWorkers(capacity: capacity) { budget, parking in
            var decoder: (any Decompressor)? = try make()
            XCTAssertLessThan(budget.availableBytes, budget.capacity)
            XCTAssertEqual(try drain(XCTUnwrap(decoder), bufferSize: 65_536), expected)
            XCTAssertTrue(parking.waitForParkedWorkers(1))
            decoder = nil
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
    }

    private func withParkedWorkers(
        capacity: UInt64, _ body: (ParallelDecodeMemoryBudget, WorkerParking) throws -> Void
    ) rethrows {
        let budget = ParallelDecodeMemoryBudget(capacity: capacity), parking = WorkerParking()
        defer { parking.open() }
        try LeafDecodePool.$testingAfterWorkerJob.withValue({ parking.park() }) {
            try ParallelDecodeMemoryBudget.$active.withValue(budget) { try body(budget, parking) }
        }
    }

    private static func leaves(_ budget: ParallelDecodeMemoryBudget,
                               pool: LeafDecodePool = LeafDecodePool(capacity: 2)) -> OrderedLeafResults<Int> {
        OrderedLeafResults(pool: pool, diagnostics: nil,
                           reservation: ParallelDecodeMemoryReservation(upTo: budget.capacity, budget: budget))
    }

    private static func unit(_ payload: Data) throws -> ParallelIndependentDecompressor.Unit {
        try .init(outputSize: UInt64(payload.count), scratchBytes: 0) {
            try CopyDecompressor(source: DataByteSource(payload), offset: 0, compressedSize: UInt64(payload.count))
        }
    }

    private static func wait(until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 5)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
    }

    /// 葉が capture する入力の代わり。解放された時に通知する。
    private final class Input: Sendable {
        private let onFree: @Sendable () -> Void
        init(onFree: @escaping @Sendable () -> Void) { self.onFree = onFree }
        deinit { onFree() }
    }

    /// 部分出力の後で失敗する単位。
    private final class DamagedDecompressor: Decompressor {
        private let partial: Data
        private var served = false
        init(_ partial: Data) { self.partial = partial }
        var isFinished: Bool { false }
        func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            guard !served else { throw KaitoError.malformed("damaged unit") }
            served = true
            return partial.copyBytes(to: buffer)
        }
    }

    /// 葉の body を終えた worker を、closure を持たせたまま `open` まで止める。
    private final class WorkerParking: @unchecked Sendable {
        private let condition = NSCondition()
        private var parked = 0, opened = false

        func park() {
            condition.lock()
            defer { condition.unlock() }
            parked += 1
            condition.broadcast()
            let deadline = Date(timeIntervalSinceNow: 30)
            while !opened, condition.wait(until: deadline) {}
        }
        func waitForParkedWorkers(_ count: Int) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            let deadline = Date(timeIntervalSinceNow: 10)
            while parked < count, condition.wait(until: deadline) {}
            return parked >= count
        }
        func open() { condition.lock(); opened = true; condition.broadcast(); condition.unlock() }
    }
}
