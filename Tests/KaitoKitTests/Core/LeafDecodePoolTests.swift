import Foundation
import Synchronization
@testable import KaitoKit
import XCTest

final class LeafDecodePoolTests: XCTestCase {
    func testInlinePendingJobDoesNotUseTheOccupiedSlot() {
        let executions = Mutex(0), queue = DispatchQueue(label: "KaitoKitTests.leafDecode")
        let pool = LeafDecodePool(capacity: 1, executor: { block in
            executions.withLock { $0 += 1 }; queue.async(execute: block)
        })
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        pool.submit(group: LeafDecodePool.Group()) {
            started.signal()
            _ = release.wait(timeout: .now() + 5)
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        defer { release.signal() }
        let calls = Mutex(0), thread = Mutex<ObjectIdentifier?>(nil)
        let caller = ObjectIdentifier(Thread.current)
        let ticket = pool.submit(group: LeafDecodePool.Group()) {
            calls.withLock { $0 += 1 }; thread.withLock { $0 = ObjectIdentifier(Thread.current) }
        }
        XCTAssertTrue(pool.runInline(ticket))
        XCTAssertEqual(thread.withLock { $0 }, caller)
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertFalse(pool.runInline(ticket))
        XCTAssertEqual(pool.runningJobs, 1)
        XCTAssertEqual(pool.peakRunningJobs, 1)
        release.signal()
        let deadline = Date(timeIntervalSinceNow: 2)
        while pool.runningJobs > 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
        XCTAssertEqual(pool.runningJobs, 0)
        XCTAssertEqual(executions.withLock { $0 }, 1, "the inline job must be removed from pending")
        XCTAssertEqual(calls.withLock { $0 }, 1, "the gated worker must not pop the inline job again")
    }

    func testInlineDispatchedJobReleasesCapturesAndWorkerReturnsItsSlot() throws {
        let blocks = Mutex<[@Sendable () -> Void]>([])
        let pool = LeafDecodePool(capacity: 1, executor: { block in blocks.withLock { $0.append(block) } })
        let calls = Mutex(0), thread = Mutex<ObjectIdentifier?>(nil)
        let caller = ObjectIdentifier(Thread.current)
        var capture: CapturedInput? = CapturedInput()
        weak let queuedCapture = capture
        let ticket = pool.submit(group: LeafDecodePool.Group()) { [capture] in
            withExtendedLifetime(capture) {}
            calls.withLock { $0 += 1 }; thread.withLock { $0 = ObjectIdentifier(Thread.current) }
        }
        capture = nil
        XCTAssertNotNil(queuedCapture)
        XCTAssertEqual(blocks.withLock { $0.count }, 1)
        XCTAssertEqual(pool.runningJobs, 1)
        XCTAssertTrue(pool.runInline(ticket))
        XCTAssertNil(queuedCapture, "a retained ticket and Dispatch block must release executed input")
        XCTAssertEqual(thread.withLock { $0 }, caller)
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertEqual(pool.runningJobs, 1, "only the Dispatch block returns its reserved slot")
        let block = try XCTUnwrap(blocks.withLock { $0.popLast() })
        block()
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertFalse(pool.runInline(ticket))
        XCTAssertEqual(pool.runningJobs, 0)
        XCTAssertEqual(pool.peakRunningJobs, 1)
        XCTAssertTrue(blocks.withLock { $0.isEmpty })
    }

    func testWorkerClaimPreventsInlineExecutionAndReleasesCaptures() throws {
        let blocks = Mutex<[@Sendable () -> Void]>([])
        let pool = LeafDecodePool(capacity: 1, executor: { block in blocks.withLock { $0.append(block) } })
        let calls = Mutex(0)
        var capture: CapturedInput? = CapturedInput()
        weak let queuedCapture = capture
        let ticket = pool.submit(group: LeafDecodePool.Group()) { [capture] in
            withExtendedLifetime(capture) {}; calls.withLock { $0 += 1 }
        }
        capture = nil
        let block = try XCTUnwrap(blocks.withLock { $0.popLast() })
        block()
        XCTAssertNil(queuedCapture)
        XCTAssertFalse(pool.runInline(ticket))
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertEqual(pool.runningJobs, 0)
    }

    /// 枠を待つ葉は、枠の空いた worker が Dispatch に戻らずに順に実行する。終えた葉の capture は、次の葉より先に手放す。
    func testWorkerRunsQueuedLeavesWithoutReturningToDispatch() throws {
        let blocks = Mutex<[@Sendable () -> Void]>([]), executions = Mutex(0), order = Mutex<[Int]>([])
        let pool = LeafDecodePool(capacity: 1, executor: { block in
            executions.withLock { $0 += 1 }; blocks.withLock { $0.append(block) }
        })
        var inputs = (0..<6).map { _ in CapturedInput() }
        let released = inputs.map { WeakInput($0) }
        let tickets = inputs.enumerated().map { id, input in
            pool.submit(group: LeafDecodePool.Group()) {
                withExtendedLifetime(input) {}
                // 1 は worker が 0 を始める前に caller が実行する。
                if id != 1 { XCTAssertTrue(released[..<id].allSatisfy { $0.input == nil }, "leaf \(id) started while an earlier leaf held its input") }
                order.withLock { $0.append(id) }
            }
        }
        inputs = []
        XCTAssertTrue(pool.runInline(tickets[1]))
        XCTAssertTrue(pool.discard(tickets[3]))
        try XCTUnwrap(blocks.withLock { $0.popLast() })()
        XCTAssertEqual(order.withLock { $0 }, [1, 0, 2, 4, 5])
        XCTAssertEqual(executions.withLock { $0 }, 1, "a free slot goes to the next leaf on the same thread")
        XCTAssertTrue(released.allSatisfy { $0.input == nil })
        XCTAssertEqual(pool.runningJobs, 0)
        XCTAssertEqual(pool.peakRunningJobs, 1)
    }

    private final class CapturedInput: Sendable {}
    private final class WeakInput: Sendable {
        weak let input: CapturedInput?
        init(_ input: CapturedInput) { self.input = input }
    }
}
