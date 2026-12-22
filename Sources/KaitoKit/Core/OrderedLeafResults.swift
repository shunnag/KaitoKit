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
/// 放棄を取消しと直列での再生のどちらとして扱うかは呼出元が決める。
final class OrderedLeafResults<Value: Sendable>: @unchecked Sendable {
    private let condition = NSCondition()
    private let pool: LeafDecodePool
    private let group = LeafDecodePool.Group()
    private let diagnostics: LeafDecodeDiagnostics?
    /// decoder が確保した予算。放棄後も実行中の葉は decoder より長く残り得るので、
    /// 葉の closure もこの object を保持し、最後の葉が終わるまで返さない。
    private let reservation: ParallelDecodeMemoryReservation
    private var abandoned = false
    private var tickets: [Int: LeafDecodePool.Ticket] = [:]
    private var results: [Int: Value] = [:]

    init(pool: LeafDecodePool = .shared, diagnostics: LeafDecodeDiagnostics?,
         reservation: ParallelDecodeMemoryReservation) {
        self.pool = pool
        self.diagnostics = diagnostics
        self.reservation = reservation
    }

    /// 長い葉は、この値を進行の区切りごとに見て自分で止まる。
    var isAbandoned: Bool { condition.withLock { abandoned } }

    /// 未受領の結果と未開始の葉を捨てる。実行中の葉は待たない。
    func abandon() {
        condition.lock(); abandoned = true; results.removeAll(); tickets.removeAll(); condition.broadcast(); condition.unlock()
        pool.cancel(group: group)
    }

    /// `body` は葉か、`take` で待つ consumer の thread で高々一度だけ実行する。
    func submit(id: Int, body: @escaping @Sendable () -> Value) {
        let ticket = pool.submit(group: group) { [self] in
            guard !isAbandoned else { return }
            diagnostics?.worker(1)
            defer { diagnostics?.worker(-1) }
            var result: Value? = body()
            condition.lock()
            if !abandoned { results[id] = result }
            // 結果の所有者を辞書だけにしてから consumer を起こす。
            result = nil
            condition.broadcast(); condition.unlock()
        }
        condition.withLock { if !abandoned { tickets[id] = ticket } }
    }

    /// 結果を待って受け取る。放棄済みなら nil。Task の取消しは `CancellationError` で報告する。
    func take(_ id: Int) throws -> Value? {
        var hasWaited = false
        while true {
            try Task.checkCancellation()
            condition.lock()
            if let result = results.removeValue(forKey: id) { tickets.removeValue(forKey: id); condition.unlock(); return result }
            if abandoned { condition.unlock(); return nil }
            let ticket = tickets[id]
            condition.unlock()
            pool.waitOrRunInline(ticket, hasWaited: &hasWaited, on: condition) { results[id] != nil || abandoned }
        }
    }
}
