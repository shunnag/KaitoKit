import Foundation
import Synchronization
@testable import KaitoKit
import XCTest

/// 三つの並列 decoder（独立 unit・XZ・bzip2）が共有する、葉の結果の受渡しの試験。
final class OrderedLeafResultsTests: XCTestCase {
    // MARK: - decoder から見える動き

    /// 後の単位が先に終わっても、返す byte 列・失敗までの部分出力・誤りは直列と同じになる。
    func testIndependentUnitsKeepOrderAndFailurePositionForEveryWorkerCount() async throws {
        let payloads = (0..<9).map { Data(repeating: UInt8($0 + 1), count: 1_000 + $0) }
        let damaged = 6, partial = Data("partial".utf8)
        let expected = payloads[..<damaged].reduce(Data(), +) + partial
        let callers = 2 * ProcessInfo.processInfo.activeProcessorCount
        for workers in [2, max(2, ReaderOptions.automaticDecodeThreads()), callers] {
            let outcomes = try await withThrowingTaskGroup(of: UnitOutcome.self) { group in
                for _ in 0..<callers {
                    group.addTask {
                        try Self.decodeUnits(payloads, damaged: damaged, partial: partial, workers: workers)
                    }
                }
                return try await group.reduce(into: [UnitOutcome]()) { $0.append($1) }
            }
            XCTAssertEqual(outcomes.count, callers)
            for outcome in outcomes {
                XCTAssertEqual(outcome.bytes, expected, "workers \(workers)")
                XCTAssertEqual(outcome.error, String(describing: KaitoError.malformed("damaged unit")))
                Self.wait { outcome.diagnostics.liveWorkers == 0 && outcome.diagnostics.heldBytes == 0 }
                XCTAssertEqual(outcome.diagnostics.liveWorkers, 0)
                XCTAssertEqual(outcome.diagnostics.heldBytes, 0)
                XCTAssertLessThanOrEqual(outcome.diagnostics.peakWorkers, workers)
                XCTAssertLessThanOrEqual(outcome.diagnostics.peakHeldBytes, (workers + 1) * outcome.largestUnit)
            }
        }
    }

    /// 復号中の葉がある XZ decoder を手放しても、予算はその葉が終わるまで戻らない。
    func testAbandonedXZDecoderKeepsItsBudgetWhileALeafRuns() throws {
        let body = ParallelXZTestSupport.random(300_001)
        let packed = try CompressedTarFramingTestSupport.xz(body, chunkSize: ParallelXZTestSupport.blockSize).data
        let second = try XCTUnwrap(ParallelXZTestSupport.layout(packed).streams.first?.blocks[1])
        let source = GatedSource(packed, from: second.compressedRange.lowerBound)
        defer { source.open() }
        let budget = ParallelDecodeMemoryBudget(capacity: 64 << 20)
        try ParallelDecodeMemoryBudget.$active.withValue(budget) {
            let diagnostics = ParallelXZDecompressor.Diagnostics()
            var decoder: ParallelXZDecompressor? = try ParallelXZDecompressor(
                source: source, limits: ReadLimits(), workers: 2,
                targetJobOutput: ParallelXZTestSupport.blockSize, diagnostics: diagnostics)
            XCTAssertFalse(diagnostics.fellBackToSerial)
            let available = budget.availableBytes
            XCTAssertLessThan(available, budget.capacity)
            source.close()
            var byte = [UInt8](repeating: 0, count: 1)
            XCTAssertEqual(try byte.withUnsafeMutableBytes { try decoder!.read(into: $0) }, 1)
            XCTAssertEqual(byte[0], body[0])
            XCTAssertEqual(source.entered.wait(timeout: .now() + 5), .success)
            decoder = nil
            XCTAssertEqual(budget.availableBytes, available, "a running leaf still owns the decoder's grant")
            source.open()
            Self.wait { budget.availableBytes == budget.capacity && diagnostics.liveWorkers == 0 }
            XCTAssertEqual(budget.availableBytes, budget.capacity)
            XCTAssertEqual(diagnostics.liveWorkers, 0)
        }
    }

    /// 投入した後の取消しは、どの decoder でも直列への切替ではなく取消しとして届く。
    func testCancellationAfterSubmissionIsReportedByEveryDecoder() async throws {
        let body = ParallelXZTestSupport.random(600_003)
        let xz = try CompressedTarFramingTestSupport.xz(body, chunkSize: ParallelXZTestSupport.blockSize).data
        let bzip2 = try CompressedTarFramingTestSupport.bzip2(body, level: 1, chunkSize: body.count).data
        let units = ParallelIndependentDecompressor.Diagnostics()
        let xzDiagnostics = ParallelXZDecompressor.Diagnostics()
        let bzip2Diagnostics = ParallelBzip2Decompressor.Diagnostics()
        let makers: [@Sendable () throws -> any Decompressor] = [
            { try Self.unitDecoder((0..<4).map { Data([UInt8($0)]) }, workers: 2, diagnostics: units) },
            { try ParallelXZDecompressor(source: DataByteSource(xz), limits: ReadLimits(), workers: 2,
                                         targetJobOutput: ParallelXZTestSupport.blockSize, diagnostics: xzDiagnostics) },
            { try ParallelBzip2Decompressor(source: DataByteSource(bzip2), workers: 2, diagnostics: bzip2Diagnostics) },
        ]
        for make in makers {
            // worker 数の二つ目を投入した時点で取り消す。続く結果待ちが取消しを報告する。
            let submissions = Mutex(0)
            let failure = await Task.detached {
                LeafDecodePool.$testingSubmission.withValue({
                    let count = submissions.withLock { $0 += 1; return $0 }
                    if count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
                }) { Self.firstReadFailure(make) }
            }.value
            XCTAssertEqual(submissions.withLock { $0 }, 2)
            XCTAssertTrue(failure is CancellationError, "\(String(describing: failure))")
        }
        XCTAssertFalse(xzDiagnostics.fellBackToSerial)
        XCTAssertEqual(bzip2Diagnostics.fallbackCount, 0)
        Self.wait {
            units.liveWorkers == 0 && units.heldBytes == 0 && xzDiagnostics.liveWorkers == 0 && bzip2Diagnostics.liveWorkers == 0
        }
        XCTAssertEqual(units.liveWorkers, 0)
        XCTAssertEqual(units.heldBytes, 0)
        XCTAssertEqual(xzDiagnostics.liveWorkers, 0)
        XCTAssertEqual(bzip2Diagnostics.liveWorkers, 0)
    }

    // MARK: - LeafDecodePool.waitOrRunInline

    /// 最初の一巡は Dispatch に譲って待つだけで、未開始のままなら次の一巡で caller が実行する。
    func testWaitStepYieldsOnceBeforeRunningAnUnstartedLeafInline() {
        // 受け取った block を実行しない executor で、投入済みのまま動かない葉を作る。
        let pool = LeafDecodePool(capacity: 1, executor: { _ in })
        let condition = NSCondition(), threads = Mutex<[ObjectIdentifier]>([])
        let ticket = pool.submit(group: LeafDecodePool.Group()) {
            // 葉は公開のために condition を lock する。呼出元が持ったままなら、ここで止まる。
            condition.withLock { threads.withLock { $0.append(ObjectIdentifier(Thread.current)) } }
        }
        var hasWaited = false
        pool.waitOrRunInline(ticket, hasWaited: &hasWaited, on: condition, pollInterval: 0.001) { false }
        XCTAssertTrue(hasWaited)
        XCTAssertEqual(threads.withLock { $0 }, [], "the first pass only yields to Dispatch")
        pool.waitOrRunInline(ticket, hasWaited: &hasWaited, on: condition, pollInterval: 60) {
            XCTFail("a pass that ran the leaf must not wait"); return true
        }
        XCTAssertEqual(threads.withLock { $0 }, [ObjectIdentifier(Thread.current)])
        pool.waitOrRunInline(ticket, hasWaited: &hasWaited, on: condition, pollInterval: 0.001) { false }
        XCTAssertEqual(threads.withLock { $0.count }, 1, "a claimed leaf runs once")
    }

    /// 実行枠の空きを待つ葉は、枠が空くのを待たず、最初の一巡で caller が実行する。
    func testWaitStepRunsALeafWithoutASlotAtOnce() {
        let pool = LeafDecodePool(capacity: 1, executor: { _ in })
        let condition = NSCondition(), threads = Mutex<[ObjectIdentifier]>([])
        pool.submit(group: LeafDecodePool.Group()) { XCTFail("the leaf that holds the slot never starts") }
        let ticket = pool.submit(group: LeafDecodePool.Group()) {
            condition.withLock { threads.withLock { $0.append(ObjectIdentifier(Thread.current)) } }
        }
        var hasWaited = false
        pool.waitOrRunInline(ticket, hasWaited: &hasWaited, on: condition, pollInterval: 1) { false }
        XCTAssertFalse(hasWaited, "no worker is about to start this leaf")
        XCTAssertEqual(threads.withLock { $0 }, [ObjectIdentifier(Thread.current)])
        XCTAssertEqual(pool.runningJobs, 1)
    }

    func testWaitStepReturnsWhenTheResultIsReadyOrPublished() {
        let pool = LeafDecodePool(capacity: 1, executor: { _ in })
        let condition = NSCondition(), start = Date()
        var hasWaited = false
        pool.waitOrRunInline(nil, hasWaited: &hasWaited, on: condition, pollInterval: 60) { true }
        XCTAssertFalse(hasWaited, "a ready result needs no wait")
        pool.waitOrRunInline(nil, hasWaited: &hasWaited, on: condition, pollInterval: 60) {
            // lock 内で頼むので、broadcast は必ず待機を始めた後になる。
            DispatchQueue.global().async { condition.lock(); condition.broadcast(); condition.unlock() }
            return false
        }
        XCTAssertTrue(hasWaited)
        XCTAssertLessThan(Date().timeIntervalSince(start), 30)
    }

    // MARK: - OrderedLeafResults

    func testTakesResultsInOrderWhenLeavesFinishInReverse() throws {
        let count = 4, diagnostics = LeafDecodeDiagnostics()
        let leaves = OrderedLeafResults<Int>(pool: LeafDecodePool(capacity: count), diagnostics: diagnostics,
                                             reservation: Self.unlimited)
        let finished = (0...count).map { _ in DispatchSemaphore(value: 0) }, order = Mutex<[Int]>([])
        finished[count].signal()
        for id in 0..<count {
            leaves.submit(id: id) {
                XCTAssertEqual(finished[id + 1].wait(timeout: .now() + 5), .success)
                order.withLock { $0.append(id) }
                finished[id].signal()
                return id * 10
            }
        }
        for id in 0..<count { XCTAssertEqual(try leaves.take(id), id * 10) }
        XCTAssertEqual(order.withLock { $0 }, [3, 2, 1, 0])
        Self.wait { diagnostics.liveWorkers == 0 }
        XCTAssertEqual(diagnostics.liveWorkers, 0)
        XCTAssertLessThanOrEqual(diagnostics.peakWorkers, count)
    }

    /// 実行枠が塞がり worker が一つも動かなくても、CPU 数の 2 倍の同期 caller は自分の葉を実行して終わる。
    func testSaturatedPoolRunsEachSynchronousCallersLeavesInline() async throws {
        let cpus = ProcessInfo.processInfo.activeProcessorCount, callers = 2 * cpus, perCaller = 2
        // 受け取った block を溜める executor。投入済みで未開始の葉と、枠待ちの葉の両方ができる。
        let blocks = Mutex<[@Sendable () -> Void]>([]), executions = Mutex(0)
        let pool = LeafDecodePool(capacity: cpus, executor: { block in blocks.withLock { $0.append(block) } })
        let inline = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<callers {
                group.addTask {
                    try Self.takeOwnLeaves(perCaller, pool: pool) { executions.withLock { $0 += 1 } }
                }
            }
            return try await group.reduce(into: [Int]()) { $0.append($1) }
        }
        XCTAssertEqual(inline, Array(repeating: perCaller, count: callers), "every leaf runs on its caller's thread")
        XCTAssertEqual(executions.withLock { $0 }, callers * perCaller)
        XCTAssertEqual(pool.runningJobs, cpus)
        // 後から動いた worker は、実行済みの葉を繰り返さずに枠だけを返す。
        while let block = blocks.withLock({ $0.popLast() }) { block() }
        XCTAssertEqual(executions.withLock { $0 }, callers * perCaller)
        XCTAssertEqual(pool.runningJobs, 0)
    }

    func testAbandonDuringARunningLeafPublishesNothing() throws {
        let diagnostics = LeafDecodeDiagnostics()
        let leaves = OrderedLeafResults<HeldBytesReservation>(pool: LeafDecodePool(capacity: 1), diagnostics: diagnostics,
                                                              reservation: Self.unlimited)
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let sawAbandonment = Mutex(false)
        for id in 0..<2 {
            let queued = QueuedReservation(100, diagnostics: diagnostics)
            leaves.submit(id: id) {
                XCTAssertEqual(id, 0, "an unstarted leaf must not run after abandon")
                started.signal()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
                sawAbandonment.withLock { $0 = leaves.isAbandoned }
                return queued.take()
            }
        }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(diagnostics.heldBytes, 200)
        XCTAssertFalse(leaves.isAbandoned)
        leaves.abandon()
        XCTAssertEqual(diagnostics.heldBytes, 100, "abandon releases an unstarted leaf at once")
        XCTAssertNil(try leaves.take(0), "abandon does not wait for the running leaf")
        XCTAssertEqual(diagnostics.liveWorkers, 1)
        resume.signal()
        Self.wait { diagnostics.liveWorkers == 0 && diagnostics.heldBytes == 0 }
        XCTAssertEqual(diagnostics.liveWorkers, 0)
        XCTAssertEqual(diagnostics.heldBytes, 0, "the late result is dropped, not published")
        XCTAssertEqual(diagnostics.peakHeldBytes, 200)
        XCTAssertEqual(diagnostics.peakWorkers, 1)
        XCTAssertTrue(sawAbandonment.withLock { $0 })
        for id in 0..<2 { XCTAssertNil(try leaves.take(id)) }
    }

    /// 放棄は誤りにせず nil で知らせ、取消しと直列での再生の選択を呼出元に残す。取消しは放棄より先に報告する。
    func testAbandonPolicyIsLeftToTheCaller() async throws {
        let diagnostics = LeafDecodeDiagnostics()
        let leaves = OrderedLeafResults<HeldBytesReservation>(pool: LeafDecodePool(capacity: 1), diagnostics: diagnostics,
                                                              reservation: Self.unlimited)
        leaves.submit(id: 0) { HeldBytesReservation(1, diagnostics: diagnostics) }
        Self.wait { diagnostics.peakWorkers == 1 && diagnostics.liveWorkers == 0 }
        XCTAssertEqual(diagnostics.heldBytes, 1)
        leaves.abandon()
        XCTAssertEqual(diagnostics.heldBytes, 0, "abandon drops a finished result that nobody took")
        XCTAssertNil(try leaves.take(0))
        leaves.submit(id: 1) { XCTFail("an abandoned set must not run new leaves"); return HeldBytesReservation(1, diagnostics: nil) }
        XCTAssertNil(try leaves.take(1))
        let failure = await Task.detached { () -> (any Error)? in
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try leaves.take(0); return nil } catch { return error }
        }.value
        XCTAssertTrue(failure is CancellationError, "\(String(describing: failure))")
    }

    func testBudgetIsHeldUntilTheLastRunningLeafEnds() throws {
        let budget = ParallelDecodeMemoryBudget(capacity: 64), pool = LeafDecodePool(capacity: 2)
        var leaves: OrderedLeafResults<Int>? = OrderedLeafResults(
            pool: pool, diagnostics: nil, reservation: ParallelDecodeMemoryReservation(upTo: 64, budget: budget))
        let started = DispatchSemaphore(value: 0), resume = (0..<2).map { _ in DispatchSemaphore(value: 0) }
        for id in 0..<2 {
            leaves!.submit(id: id) {
                started.signal()
                XCTAssertEqual(resume[id].wait(timeout: .now() + 5), .success)
                return id
            }
        }
        for _ in 0..<2 { XCTAssertEqual(started.wait(timeout: .now() + 5), .success) }
        leaves!.abandon()
        leaves = nil
        XCTAssertEqual(budget.availableBytes, 0)
        resume[0].signal()
        Self.wait { pool.runningJobs == 1 }
        XCTAssertEqual(pool.runningJobs, 1)
        XCTAssertEqual(budget.availableBytes, 0)
        resume[1].signal()
        Self.wait { budget.availableBytes == budget.capacity }
        XCTAssertEqual(budget.availableBytes, budget.capacity)
    }

    // MARK: - support

    private static let unlimited = ParallelDecodeMemoryReservation(upTo: 0, budget: nil)

    /// 投入した葉のうち、caller 自身の thread が実行した数。
    private static func takeOwnLeaves(_ count: Int, pool: LeafDecodePool, onRun: @escaping @Sendable () -> Void) throws -> Int {
        let leaves = OrderedLeafResults<ObjectIdentifier>(pool: pool, diagnostics: nil, reservation: unlimited)
        for id in 0..<count { leaves.submit(id: id) { onRun(); return ObjectIdentifier(Thread.current) } }
        let caller = ObjectIdentifier(Thread.current)
        return try (0..<count).filter { try leaves.take($0) == caller }.count
    }

    private struct UnitOutcome: Sendable {
        let bytes: Data
        let error: String?
        let largestUnit: Int
        let diagnostics: ParallelIndependentDecompressor.Diagnostics
    }

    private static func decodeUnits(_ payloads: [Data], damaged: Int, partial: Data, workers: Int) throws -> UnitOutcome {
        let units = try payloads.enumerated().map { index, payload in
            try ParallelIndependentDecompressor.Unit(outputSize: UInt64(payload.count), scratchBytes: 0) {
                // 偶数番の葉を遅らせ、隣の後続を先に終わらせる。
                if index.isMultiple(of: 2) { Thread.sleep(forTimeInterval: 0.002) }
                if index == damaged { return DamagedDecompressor(partial) }
                return try CopyDecompressor(source: DataByteSource(payload), offset: 0, compressedSize: UInt64(payload.count))
            }
        }
        let diagnostics = ParallelIndependentDecompressor.Diagnostics()
        let decoder = try XCTUnwrap(ParallelIndependentDecompressor(
            units: units, limits: ReadLimits(), workers: workers, diagnostics: diagnostics))
        let outcome = TarEditTestSupport.decodeOutcome(decoder)
        return UnitOutcome(bytes: outcome.bytes, error: outcome.error,
                           largestUnit: units.map(\.heldBytes).max()!, diagnostics: diagnostics)
    }

    private static func unitDecoder(_ payloads: [Data], workers: Int,
                                    diagnostics: ParallelIndependentDecompressor.Diagnostics) throws -> any Decompressor {
        let units = try payloads.map { payload in
            try ParallelIndependentDecompressor.Unit(outputSize: UInt64(payload.count), scratchBytes: 0) {
                try CopyDecompressor(source: DataByteSource(payload), offset: 0, compressedSize: UInt64(payload.count))
            }
        }
        return try XCTUnwrap(ParallelIndependentDecompressor(
            units: units, limits: ReadLimits(), workers: workers, diagnostics: diagnostics))
    }

    private static func firstReadFailure(_ make: () throws -> any Decompressor) -> (any Error)? {
        do {
            let decoder = try make()
            var buffer = [UInt8](repeating: 0, count: 1)
            _ = try buffer.withUnsafeMutableBytes { try decoder.read(into: $0) }
            return nil
        } catch { return error }
    }

    private static func wait(until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 5)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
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

    /// 閉じている間、`offset` 以後から始まる読み取りを止める。
    private final class GatedSource: ByteSource, @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        private let source: DataByteSource
        private let offset: UInt64
        private let condition = NSCondition()
        private var closed = false
        init(_ bytes: Data, from offset: UInt64) { source = DataByteSource(bytes); self.offset = offset }
        var length: UInt64 { source.length }
        func close() { condition.withLock { closed = true } }
        func open() { condition.lock(); closed = false; condition.broadcast(); condition.unlock() }
        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            if offset >= self.offset {
                condition.lock()
                if closed { entered.signal() }
                while closed { condition.wait() }
                condition.unlock()
            }
            return try source.read(into: buffer, at: offset)
        }
    }
}
