import Foundation

/// 並列 decoder（独立 unit・XZ・bzip2）の観測先。本番の呼出元は渡さない。
/// 葉の数と保持 byte 数は共通で、残りの計数はその経路を持つ decoder だけが進める。
final class LeafDecodeDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var live = 0, peak = 0, held = 0, peakHeld = 0
    private var fallbacks = 0, decodedRuns = 0
    private var native = false, replays = 0, nativeJobFailures = 0

    var liveWorkers: Int { lock.withLock { live } }
    var peakWorkers: Int { lock.withLock { peak } }
    var heldBytes: Int { lock.withLock { held } }
    var peakHeldBytes: Int { lock.withLock { peakHeld } }
    func worker(_ delta: Int) { lock.withLock { live += delta; peak = max(peak, live) } }
    func bytes(_ delta: Int) { lock.withLock { held += delta; peakHeld = max(peakHeld, held) } }
    /// 独立 unit に分けられず、元の直列 decoder が一つで復号する。
    func serialFallback() { lock.withLock { peak = max(peak, 1) } }

    // MARK: XZ・bzip2

    var fallbackCount: Int { lock.withLock { fallbacks } }
    var fellBackToSerial: Bool { fallbackCount > 0 }
    /// 並列経路をやめて直列の decoder に切り替えた。
    func fallBack() { lock.withLock { fallbacks += 1 } }

    // MARK: bzip2

    var decodedRunCount: Int { lock.withLock { decodedRuns } }
    func decodedRun() { lock.withLock { decodedRuns += 1 } }

    // MARK: XZ

    /// KaitoKit 自身の LZMA2 decoder を選んだかどうか（直列・並列のどちらでも）。
    var usedNativeDecoder: Bool { lock.withLock { native } }
    /// 直列の native decoder が失敗して Compression 経路を再生した回数。
    var compressionReplays: Int { lock.withLock { replays } }
    /// 並列 job の native 復号が失敗して Compression 経路でやり直した回数。
    var nativeJobFallbacks: Int { lock.withLock { nativeJobFailures } }
    func useNative() { lock.withLock { native = true } }
    func replayedWithCompression() { lock.withLock { replays += 1 } }
    func nativeJobFailed() { lock.withLock { nativeJobFailures += 1 } }
}

/// 観測値に載せる保持 byte 数。最後の所有者が手放した時に返す。
final class HeldBytesReservation: Sendable {
    private let size: Int
    private let diagnostics: LeafDecodeDiagnostics?

    init(_ size: Int, diagnostics: LeafDecodeDiagnostics?) {
        self.size = size; self.diagnostics = diagnostics; diagnostics?.bytes(size)
    }
    deinit { diagnostics?.bytes(-size) }
}

/// 投入時に取った予約を、queue の保持から結果へ渡す。返却済みの予約を葉の closure に残さない。
/// 可変値に触れるのは実行された葉一つだけ。
final class QueuedReservation: @unchecked Sendable {
    private var reservation: HeldBytesReservation?

    init(_ size: Int, diagnostics: LeafDecodeDiagnostics?) {
        reservation = HeldBytesReservation(size, diagnostics: diagnostics)
    }

    /// 葉の body が一度だけ呼ぶ。
    func take() -> HeldBytesReservation {
        let taken = reservation!
        reservation = nil
        return taken
    }
}

/// 番号を付けて投入した葉の結果を、完了順に関係なく番号で受け取る。
/// 待つのは `take` の consumer だけで、葉同士は待たない。放棄した後は結果を公開しない。
/// 放棄を取消しと直列での再生のどちらとして扱うかは呼出元が決める。放棄せずに手放した時は、ここで放棄する。
final class OrderedLeafResults<Value: Sendable>: @unchecked Sendable {
    /// 葉と consumer が共有する状態。可変値は condition の lock 内だけで触る。
    /// 終わった葉の closure に残るのはこの object だけなので、Dispatch の worker がいつ closure を手放しても、
    /// 予算の返却は変わらない。
    private final class State: @unchecked Sendable {
        let condition = NSCondition()
        var abandoned = false
        var tickets: [Int: LeafDecodePool.Ticket] = [:]
        var results: [Int: Value] = [:]
        /// 投入した葉のうち、まだ終わっていない数。始まる前の葉も入力を持つので、投入した時から数える。
        var outstanding = 0
        /// decoder が確保した予算。放棄後も葉は decoder より長く残り得るので、最後の葉が終わるまで返さない。
        private var reservation: ParallelDecodeMemoryReservation?

        init(reservation: ParallelDecodeMemoryReservation) { self.reservation = reservation }

        /// 入力を手放した葉を数え、放棄した後に葉が残っていなければ予算を返す。
        /// lock 内で呼ぶ。返却が取るのは budget の lock だけで、budget は他の lock を取らない。
        func endLeaves(_ count: Int) {
            outstanding -= count
            if abandoned, outstanding == 0 { reservation = nil }
        }
    }

    /// 実行前の body。葉が一度だけ取り出し、body が持つ入力を実行済みの closure に残さない。
    /// 可変値に触れるのは実行された葉一つだけ。
    private final class PendingBody: @unchecked Sendable {
        private var body: (@Sendable () -> Value)?
        init(_ body: @escaping @Sendable () -> Value) { self.body = body }
        func take() -> (@Sendable () -> Value)? {
            defer { body = nil }
            return body
        }
    }

    private let state: State
    private let pool: LeafDecodePool
    private let group = LeafDecodePool.Group()
    private let diagnostics: LeafDecodeDiagnostics?

    init(pool: LeafDecodePool = .shared, diagnostics: LeafDecodeDiagnostics?,
         reservation: ParallelDecodeMemoryReservation) {
        self.pool = pool
        self.diagnostics = diagnostics
        state = State(reservation: reservation)
    }

    deinit { abandon() }

    /// 長い葉は、この値を進行の区切りごとに見て自分で止まる。
    var isAbandoned: Bool { state.condition.withLock { state.abandoned } }

    /// 未受領の結果と未開始の葉を捨てる。worker が取り出した葉は待たない。そのような葉が無ければ、予算もここで返す。
    func abandon() {
        state.condition.lock()
        state.abandoned = true; state.results.removeAll()
        let unfinished = state.tickets
        state.tickets.removeAll()
        state.condition.broadcast(); state.condition.unlock()
        discard(unfinished.values)
    }

    /// 未開始の葉の入力を、予算より先に手放す。worker が取り出した葉は、自身が終わる時に数える。
    private func discard(_ tickets: some Sequence<LeafDecodePool.Ticket>) {
        var discarded = 0
        for ticket in tickets where pool.discard(ticket) { discarded += 1 }
        state.condition.withLock { state.endLeaves(discarded) }
    }

    /// `body` は葉か、`take` で待つ consumer の thread で高々一度だけ実行する。
    func submit(id: Int, body: @escaping @Sendable () -> Value) {
        let pending = PendingBody(body)
        state.condition.withLock { state.outstanding += 1 }
        let ticket = pool.submit(group: group) { [state, diagnostics] in
            var body = pending.take()
            if state.condition.withLock({ state.abandoned }) {
                // 始めない葉も、入力を手放してから終わりにする。
                body = nil
                state.condition.withLock { state.endLeaves(1) }
                return
            }
            diagnostics?.worker(1)
            defer { diagnostics?.worker(-1) }
            var result: Value? = body!()
            // 入力と、body を通じたこの object への参照を、結果の公開と予算の返却より先に手放す。
            body = nil
            state.condition.lock()
            if !state.abandoned { state.results[id] = result }
            // 結果の所有者を辞書だけにしてから consumer を起こす。
            result = nil
            state.endLeaves(1)
            state.condition.broadcast(); state.condition.unlock()
        }
        let isRegistered = state.condition.withLock {
            if !state.abandoned { state.tickets[id] = ticket }
            return !state.abandoned
        }
        // 先に済んだ放棄は、登録していないこの葉を捨てていない。
        if !isRegistered { discard(CollectionOfOne(ticket)) }
    }

    /// 結果を待って受け取る。放棄済みなら nil。Task の取消しは `CancellationError` で報告する。
    func take(_ id: Int) throws -> Value? {
        var hasWaited = false
        while true {
            try Task.checkCancellation()
            state.condition.lock()
            if let result = state.results.removeValue(forKey: id) {
                state.tickets.removeValue(forKey: id); state.condition.unlock(); return result
            }
            if state.abandoned { state.condition.unlock(); return nil }
            let ticket = state.tickets[id]
            state.condition.unlock()
            pool.waitOrRunInline(ticket, hasWaited: &hasWaited, on: state.condition) {
                state.results[id] != nil || state.abandoned
            }
        }
    }
}
