import Foundation

/// process 全体で共有する葉の実行枠。待機するのは結果を読む consumer だけ。
/// 空き枠がある時だけ Dispatch に投入し、枠を待つ葉は、枠の空いた worker が同じ thread で続けて実行する。
/// consumer は未開始の自分の葉を実行でき、葉同士は待たない。
final class LeafDecodePool: @unchecked Sendable {
    static let shared = LeafDecodePool(capacity: CPUTopology.current.activeLogicalCPUs)
    /// consumer が結果を一度に待つ長さの既定値（秒）。Task の取消を確かめる間隔にもなる。
    static let resultPollInterval: TimeInterval = 0.05
    @TaskLocal static var testingSubmission: (@Sendable () -> Void)?
    /// Test hook: Dispatch の worker が葉の body を終えた後、body（とその capture）を手放す前に呼ぶ。
    /// worker がそこで止まる順序（消費側が先に進む）を再現する。
    @TaskLocal static var testingAfterWorkerJob: (@Sendable () -> Void)?
    /// Test hook: consumer の待ち方と、worker が動き出すまでの時間を数える。
    @TaskLocal static var testingWaits: WaitDiagnostics?

    /// consumer の待ちを、待ち始めた時の葉の状態ごとに数える。
    final class WaitDiagnostics: @unchecked Sendable {
        /// 実行枠の空きを待つ葉、枠を得たがまだ始まっていない葉、実行先の決まった葉。
        enum LeafState: Int, CaseIterable, Sendable { case queued, dispatched, claimed }
        struct Waits: Sendable {
            var count = 0, timeouts = 0
            var nanoseconds: UInt64 = 0
        }
        /// 枠を得てから worker が葉を始めるまで。
        struct Starts: Sendable {
            var count = 0
            var nanoseconds: UInt64 = 0, longest: UInt64 = 0
        }
        private let lock = NSLock()
        private var waited = [Waits](repeating: Waits(), count: LeafState.allCases.count)
        private var started = Starts(), inline = 0

        func waits(_ state: LeafState) -> Waits { lock.withLock { waited[state.rawValue] } }
        var workerStarts: Starts { lock.withLock { started } }
        /// 待つ側の thread が実行した葉の数。
        var inlineLeaves: Int { lock.withLock { inline } }

        fileprivate static var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
        fileprivate func wait(_ state: LeafState, since start: UInt64, timedOut: Bool) {
            let elapsed = Self.now - start
            lock.withLock {
                waited[state.rawValue].count += 1
                waited[state.rawValue].timeouts += timedOut ? 1 : 0
                waited[state.rawValue].nanoseconds += elapsed
            }
        }
        fileprivate func workerStarted(handedOverAt start: UInt64) {
            let elapsed = Self.now - start
            lock.withLock {
                started.count += 1; started.nanoseconds += elapsed; started.longest = max(started.longest, elapsed)
            }
        }
        fileprivate func ranInline() { lock.withLock { inline += 1 } }
    }

    final class Group: Sendable {}
    /// claim と body の所有権は pool の lock が守る。実行先を一度だけ選び、保持領域を渡す。
    final class Ticket: @unchecked Sendable {
        fileprivate enum State { case unclaimed, claimedByWorker, claimedInline, cancelled }
        fileprivate let group: Group
        fileprivate var state = State.unclaimed
        fileprivate var body: (@Sendable () -> Void)?
        /// 実行枠を得た葉。false の間は枠の空きを待っている。
        fileprivate var hasSlot = false
        fileprivate let afterWorkerJob: (@Sendable () -> Void)?
        fileprivate let waits: WaitDiagnostics?
        /// `waits` がある時だけ、枠を得た時に入れる。
        fileprivate var handedOverAt: UInt64 = 0
        fileprivate init(group: Group, afterWorkerJob: (@Sendable () -> Void)?, waits: WaitDiagnostics?,
                         body: @escaping @Sendable () -> Void) {
            self.group = group; self.afterWorkerJob = afterWorkerJob; self.waits = waits; self.body = body
        }
    }

    let capacity: Int
    private let lock = NSLock()
    private let executor: @Sendable (@escaping @Sendable () -> Void) -> Void
    private var pending: [Ticket] = []
    private var running = 0
    private var peak = 0

    // Test hook: policy の異なる reader も同じ hardware 上限を共有する。
    var runningJobs: Int { lock.withLock { running } }
    var peakRunningJobs: Int { lock.withLock { peak } }

    convenience init(capacity: Int) {
        let queue = DispatchQueue(label: "KaitoKit.leafDecode", attributes: .concurrent)
        self.init(capacity: capacity, executor: { queue.async(execute: $0) })
    }

    // Test hook: Dispatch に渡ったまま未開始の job も再現する。
    init(capacity: Int, executor: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) {
        self.capacity = max(1, capacity); self.executor = executor
    }

    @discardableResult
    func submit(group: Group, _ body: @escaping @Sendable () -> Void) -> Ticket {
        Self.testingSubmission?()
        let budget = ParallelDecodeMemoryBudget.active
        let job = Ticket(group: group, afterWorkerJob: Self.testingAfterWorkerJob, waits: Self.testingWaits) {
            // Inline execution may be claimed from a different task's budget scope.
            ParallelDecodeMemoryBudget.$active.withValue(budget, operation: body)
        }
        let start = lock.withLock {
            if running < capacity {
                running += 1; peak = max(peak, running)
                job.hasSlot = true
                return true
            }
            pending.append(job)
            return false
        }
        if start { execute(job) }
        return job
    }

    /// pending / Dispatch 未開始のどちらでも、実行枠を使わず caller が自分の葉を実行する。
    func runInline(_ ticket: Ticket) -> Bool { runInline(ticket, onlyWithoutSlot: false) }

    /// `onlyWithoutSlot` なら、枠を得て worker が始めるのを待つだけの葉には触れない。
    private func runInline(_ ticket: Ticket, onlyWithoutSlot: Bool) -> Bool {
        let body: (@Sendable () -> Void)? = lock.withLock {
            guard !(onlyWithoutSlot && ticket.hasSlot) else { return nil }
            let body = claim(ticket, as: .claimedInline)
            if body != nil { pending.removeAll { $0 === ticket } }
            return body
        }
        guard let body else { return false }
        Self.testingWaits?.ranInline()
        body()
        return true
    }

    /// 結果を待つ consumer の loop の一巡。枠の空きを待つ葉は、すぐに caller の thread で実行する。Dispatch に渡した葉は
    /// 一度待って譲り、それでも未開始なら caller の thread で実行する。待つ caller が thread を使い切って worker が
    /// 動けなくても、処理は進む。
    /// 取消の確認、結果の受取り、放棄の扱いは呼出元の loop が持つ。
    /// - Parameters:
    ///   - ticket: 待っている結果を作る葉。実行先が決まっていれば待つだけになる。
    ///   - hasWaited: 呼出元の loop の間だけ保つ状態。最初は false を渡す。
    ///   - condition: 結果の公開時に broadcast される condition。lock せずに呼ぶ。葉の実行中は持たない。
    ///   - isReady: `condition` の lock 内で呼ぶ。true なら待たずに戻る。
    func waitOrRunInline(_ ticket: Ticket?, hasWaited: inout Bool, on condition: NSCondition,
                         pollInterval: TimeInterval = LeafDecodePool.resultPollInterval, isReady: () -> Bool) {
        if let ticket, runInline(ticket, onlyWithoutSlot: !hasWaited) { return }
        condition.lock()
        defer { condition.unlock() }
        guard !isReady() else { return }
        let observed = Self.testingWaits.map { (waits: $0, leaf: leafState(ticket), start: WaitDiagnostics.now) }
        let signalled = condition.wait(until: Date(timeIntervalSinceNow: pollInterval))
        if let observed { observed.waits.wait(observed.leaf, since: observed.start, timedOut: !signalled) }
        hasWaited = true
    }

    private func leafState(_ ticket: Ticket?) -> WaitDiagnostics.LeafState {
        guard let ticket else { return .claimed }
        return lock.withLock {
            guard ticket.state == .unclaimed else { return .claimed }
            return ticket.hasSlot ? .dispatched : .queued
        }
    }

    /// 未開始の葉を実行せずに捨てる。既に実行先が決まっていれば false。
    @discardableResult
    func discard(_ ticket: Ticket) -> Bool {
        let body = lock.withLock {
            let body = claim(ticket, as: .cancelled)
            if body != nil { pending.removeAll { $0 === ticket } }
            return body
        }
        guard let body else { return false }
        // captured object の deinit は pool の lock の外で行う。
        withExtendedLifetime(body) {}
        return true
    }

    // pool lock 内だけで呼ぶ。body は実行先へ移し、ticket に入力の capture を残さない。
    private func claim(_ ticket: Ticket, as state: Ticket.State) -> (@Sendable () -> Void)? {
        guard ticket.state == .unclaimed else { return nil }
        ticket.state = state
        let body = ticket.body
        ticket.body = nil
        return body
    }

    /// 未投入の job とその保持領域も即座に解放する。実行中の葉は自身で放棄を観測する。
    func cancel(group: Group) {
        let removed = lock.withLock {
            let removed = pending.filter { $0.group === group }.compactMap { claim($0, as: .cancelled) }
            pending.removeAll { $0.group === group }
            return removed
        }
        // captured object の deinit は pool の lock の外で行う。
        withExtendedLifetime(removed) {}
    }

    /// 枠を待つ葉がある間は Dispatch に戻らない。葉ごとに渡し直すと、consumer も Dispatch の worker で動いている時に、
    /// 枠が空いたまま次の worker の起動を待つ。
    private func execute(_ first: Ticket) {
        if first.waits != nil { first.handedOverAt = WaitDiagnostics.now }
        executor { [self] in
            var job = first
            while true {
                // 一つの worker が長く続くので、葉ごとに autorelease された object を手放す。
                autoreleasepool { run(job) }
                // inline 済みでも worker の枠はここで返す。pending 除去では running を変えない。
                let next: Ticket? = lock.withLock {
                    if !pending.isEmpty {
                        let next = pending.removeFirst()
                        next.hasSlot = true
                        return next
                    }
                    running -= 1
                    return nil
                }
                guard let next else { return }
                if next.waits != nil { next.handedOverAt = WaitDiagnostics.now }
                job = next
            }
        }
    }

    /// worker の thread で葉を一つ実行する。body とその capture は、次の葉を選ぶ前に手放す。
    private func run(_ job: Ticket) {
        let body = lock.withLock { claim(job, as: .claimedByWorker) }
        guard let body else { return }
        job.waits?.workerStarted(handedOverAt: job.handedOverAt)
        body()
        if let hook = job.afterWorkerJob { withExtendedLifetime(body) { hook() } }
    }
}
