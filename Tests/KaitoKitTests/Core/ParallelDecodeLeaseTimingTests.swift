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

    /// 放棄と同時に worker が取り出した葉は、始めずに終わる。その葉が入力を手放すまで予算を返さない。
    func testAbandonKeepsTheBudgetForALeafAWorkerHasJustClaimed() {
        let budget = ParallelDecodeMemoryBudget(capacity: 64), seen = Mutex<[Int]>([])
        let blocks = Mutex<[@Sendable () -> Void]>([]), freed = Mutex(0)
        let claimed = DispatchSemaphore(value: 0), abandoned = DispatchSemaphore(value: 0)
        let ended = DispatchSemaphore(value: 0)
        let pool = LeafDecodePool(capacity: 2, executor: { block in blocks.withLock { $0.append(block) } })
        let leaves = Self.leaves(budget, pool: pool)
        for id in 0..<2 {
            let input = Input {
                if freed.withLock({ $0 += 1; return $0 }) == 1 {
                    // 放棄がこの葉を捨てている間に、もう一つの葉を worker が取り出す。
                    let other = blocks.withLock { $0.remove(at: 1 - id) }
                    DispatchQueue.global().async { other(); ended.signal() }
                    XCTAssertEqual(claimed.wait(timeout: .now() + 10), .success)
                } else {
                    claimed.signal()
                    XCTAssertEqual(abandoned.wait(timeout: .now() + 10), .success)
                    seen.withLock { $0.append(budget.availableBytes) }
                }
            }
            leaves.submit(id: id) {
                XCTFail("an abandoned leaf must not run")
                return withExtendedLifetime(input) { id }
            }
        }
        leaves.abandon()
        XCTAssertEqual(budget.availableBytes, 0, "a claimed leaf keeps the budget until its input is freed")
        abandoned.signal()
        XCTAssertEqual(ended.wait(timeout: .now() + 10), .success)
        XCTAssertEqual(seen.withLock { $0 }, [0])
        XCTAssertEqual(budget.availableBytes, budget.capacity)
        while let block = blocks.withLock({ $0.popLast() }) { block() }
        XCTAssertEqual(pool.runningJobs, 0)
    }

    // MARK: - RAR の先行復号

    func testPrefetchedOutputReturnsItsBudgetWhileTheWorkerIsParked() throws {
        try XCTSkipIf(LeafDecodePool.shared.capacity < 2, "needs two workers")
        try withParkedWorkers(capacity: 1 << 20) { budget, parking in
            let prefetcher = try Self.prefetcher(memberCount: 2)
            defer { prefetcher.abandon() }
            prefetcher.schedule(after: 0)
            XCTAssertTrue(parking.waitForParkedWorkers(1))
            var output = try prefetcher.take(1)
            XCTAssertEqual(output?.data, Data(repeating: 1, count: 64))
            XCTAssertEqual(prefetcher.liveBatchCount, 0)
            XCTAssertGreaterThanOrEqual(prefetcher.heldByteCount, 64, "the consumer still holds the output")
            XCTAssertEqual(budget.availableBytes, budget.capacity - prefetcher.heldByteCount)
            output = nil
            XCTAssertEqual(prefetcher.heldByteCount, 0)
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
    }

    /// 通り過ぎた batch の未受領の出力は、worker が closure を持ったままでも解放し、その後で予算を返す。
    func testPassedBatchFreesItsOutputsBeforeReturningTheirBudget() throws {
        try XCTSkipIf(LeafDecodePool.shared.capacity < 2, "needs two workers")
        let members = IndependentEntryPrefetcher.batchMemberLimit
        try withParkedWorkers(capacity: 1 << 20) { budget, parking in
            let seen = Mutex<[Int]>([])
            let prefetcher = try Self.prefetcher(memberCount: 2 * members + 1) { members, _ in
                members.map { member in
                    Self.trackedOutput(member) { seen.withLock { $0.append(budget.availableBytes) } }
                }
            }
            defer { prefetcher.abandon() }
            prefetcher.schedule(after: 0)
            XCTAssertTrue(parking.waitForParkedWorkers(2))
            let held = prefetcher.heldByteCount
            var output = try prefetcher.take(members + 1)
            XCTAssertEqual(output?.data, Data(repeating: UInt8(truncatingIfNeeded: members + 1), count: 64))
            XCTAssertEqual(prefetcher.liveBatchCount, 1)
            XCTAssertEqual(prefetcher.heldByteCount, held / 2)
            XCTAssertEqual(budget.availableBytes, budget.capacity - held / 2)
            XCTAssertEqual(seen.withLock { $0 }, Array(repeating: budget.capacity - held, count: members))
            output = nil
            XCTAssertEqual(seen.withLock { $0.count }, members + 1)
            prefetcher.abandon()
            XCTAssertEqual(seen.withLock { $0.count }, 2 * members)
            XCTAssertEqual(prefetcher.heldByteCount, 0)
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
    }

    func testAbandonedBatchKeepsItsBudgetUntilItsJobEnds() throws {
        try XCTSkipIf(LeafDecodePool.shared.capacity < 2, "needs two workers")
        try withParkedWorkers(capacity: 1 << 20) { budget, parking in
            let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0), seen = Mutex<[Int]>([])
            let prefetcher = try Self.prefetcher(memberCount: 2) { members, _ in
                started.signal()
                XCTAssertEqual(resume.wait(timeout: .now() + 10), .success)
                return members.map { member in
                    Self.trackedOutput(member) { seen.withLock { $0.append(budget.availableBytes) } }
                }
            }
            prefetcher.schedule(after: 0)
            XCTAssertEqual(started.wait(timeout: .now() + 10), .success)
            let held = prefetcher.heldByteCount
            XCTAssertEqual(held, 64 + 1 + 128)
            prefetcher.abandon()
            XCTAssertEqual(prefetcher.heldByteCount, held, "a running job keeps its batch's budget after abandon")
            XCTAssertEqual(budget.availableBytes, budget.capacity - held)
            resume.signal()
            XCTAssertTrue(parking.waitForParkedWorkers(1))
            XCTAssertEqual(seen.withLock { $0.count }, 1, "nobody takes the late output")
            XCTAssertLessThan(try XCTUnwrap(seen.withLock { $0.first }), budget.capacity,
                              "the output is freed before its bytes are returned")
            XCTAssertEqual(prefetcher.heldByteCount, 0)
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
    }

    /// 放棄が前の batch を片付けている間に終わる job も、出力を解放し終えるまで予算を返さない。
    func testJobEndingDuringAbandonFreesItsOutputsBeforeReturningTheirBudget() throws {
        try XCTSkipIf(LeafDecodePool.shared.capacity < 2, "needs two workers")
        let members = IndependentEntryPrefetcher.batchMemberLimit
        try withParkedWorkers(capacity: 1 << 20) { budget, parking in
            let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            let freeing = DispatchSemaphore(value: 0), abandoned = DispatchSemaphore(value: 0)
            let seen = Mutex<[Int]>([])
            let prefetcher = try Self.prefetcher(memberCount: 2 * members + 1) { batch, _ in
                if batch[0].index > members {
                    started.signal()
                    XCTAssertEqual(resume.wait(timeout: .now() + 10), .success)
                }
                return batch.map { member in
                    Self.trackedOutput(member) {
                        if member.index == 1 {
                            // consumer が最初の batch の出力を解放している。ここで二つ目の job を終わらせる。
                            resume.signal()
                            XCTAssertEqual(freeing.wait(timeout: .now() + 10), .success)
                        } else if member.index == members + 1 {
                            freeing.signal()
                            XCTAssertEqual(abandoned.wait(timeout: .now() + 10), .success)
                            seen.withLock { $0.append(budget.availableBytes) }
                        }
                    }
                }
            }
            prefetcher.schedule(after: 0)
            XCTAssertEqual(started.wait(timeout: .now() + 10), .success)
            XCTAssertTrue(parking.waitForParkedWorkers(1))
            let held = members * (64 + 1) + 128
            prefetcher.abandon()
            XCTAssertEqual(prefetcher.heldByteCount, held, "the ending job still holds its outputs")
            abandoned.signal()
            XCTAssertTrue(parking.waitForParkedWorkers(2))
            XCTAssertEqual(seen.withLock { $0 }, [budget.capacity - held])
            XCTAssertEqual(prefetcher.heldByteCount, 0)
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
    }

    /// 個数の合わない出力は公開しない。解放し終えるまで batch を終わりにせず、consumer に予算を返させない。
    func testUnpublishedOutputsAreFreedBeforeTheirBatchEnds() throws {
        try XCTSkipIf(LeafDecodePool.shared.capacity < 2, "needs two workers")
        try withParkedWorkers(capacity: 1 << 20) { budget, parking in
            let started = DispatchSemaphore(value: 0), taken = DispatchSemaphore(value: 0), seen = Mutex<[Int]>([])
            let prefetcher = try Self.prefetcher(memberCount: 3) { members, _ in
                started.signal()
                return [Self.trackedOutput(members[0]) {
                    // batch が先に終わっていれば、この間に `take` が予算を返す。
                    _ = taken.wait(timeout: .now() + 0.2)
                    seen.withLock { $0.append(budget.availableBytes) }
                }]
            }
            defer { prefetcher.abandon() }
            prefetcher.schedule(after: 0)
            XCTAssertEqual(started.wait(timeout: .now() + 10), .success)
            XCTAssertNil(try prefetcher.take(1))
            taken.signal()
            XCTAssertTrue(parking.waitForParkedWorkers(1))
            XCTAssertEqual(seen.withLock { $0 }, [budget.capacity - (2 * (64 + 1) + 128)])
            XCTAssertEqual(prefetcher.heldByteCount, 0)
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
    }

    /// 実行枠を待っている batch は始まらないので、放棄した時点で予算を返す。
    func testAbandonReturnsAnUnstartedBatchAtOnce() throws {
        let pool = LeafDecodePool.shared
        try XCTSkipIf(pool.capacity < 2, "needs two workers")
        Self.wait { pool.runningJobs == 0 }
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        for _ in 0..<pool.capacity {
            pool.submit(group: LeafDecodePool.Group()) { started.signal(); _ = resume.wait(timeout: .now() + 10) }
        }
        defer { for _ in 0..<pool.capacity { resume.signal() } }
        for _ in 0..<pool.capacity { XCTAssertEqual(started.wait(timeout: .now() + 10), .success) }
        let budget = ParallelDecodeMemoryBudget(capacity: 1 << 20)
        try ParallelDecodeMemoryBudget.$active.withValue(budget) {
            let prefetcher = try Self.prefetcher(memberCount: 2) { _, _ in
                XCTFail("an abandoned batch must not run")
                return []
            }
            prefetcher.schedule(after: 0)
            XCTAssertEqual(prefetcher.heldByteCount, 64 + 1 + 128)
            prefetcher.abandon()
            XCTAssertEqual(prefetcher.heldByteCount, 0)
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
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

    /// 出力 64 byte・作業領域 128 byte の entry を先行復号する。
    private static func prefetcher(
        memberCount: Int,
        decodeBatch: @escaping IndependentEntryPrefetcher.BatchDecoder = { members, _ in
            members.map { Data(repeating: UInt8(truncatingIfNeeded: $0.index), count: $0.outputSize) }
        }
    ) throws -> IndependentEntryPrefetcher {
        try XCTUnwrap(IndependentEntryPrefetcher(
            workers: 2, memoryBudget: 1 << 20, memberCount: memberCount,
            candidate: { IndependentEntryPrefetcher.Candidate(index: $0, outputSize: 64, scratchBytes: 128) },
            decodeBatch: decodeBatch))
    }

    /// 解放された時に通知する出力。
    private static func trackedOutput(_ member: IndependentEntryPrefetcher.Candidate,
                                      onFree: @escaping @Sendable () -> Void) -> Data {
        let bytes = UnsafeMutableRawPointer.allocate(byteCount: member.outputSize, alignment: 1)
        bytes.initializeMemory(as: UInt8.self, repeating: UInt8(truncatingIfNeeded: member.index), count: member.outputSize)
        return Data(bytesNoCopy: bytes, count: member.outputSize, deallocator: .custom { pointer, _ in
            onFree()
            pointer.deallocate()
        })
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
