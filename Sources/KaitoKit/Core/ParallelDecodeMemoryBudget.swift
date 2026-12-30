import Foundation
import Synchronization

/// A process-wide byte budget that can be shared by parallel decoders.
///
/// Each participating decoder reserves independently. A reservation that cannot
/// be satisfied in full receives the remaining bytes, or zero when the budget is
/// exhausted. A parallel decoder then keeps only the bytes that its workers can
/// use and returns the rest at once. Decoders keep their existing serial fallbacks; no decoder waits
/// for memory. This is a budget for allocations covered by `parallelDecodeMemory`,
/// not a process RSS limit or a limit on archive metadata and serial decoding.
public final class ParallelDecodeMemoryBudget: @unchecked Sendable, Equatable {
    /// Set this with `$active.withValue(_:)` around reader creation and use.
    /// Readers and their decoders in the same task tree share this budget while
    /// retaining their own reservations. The default is no shared budget.
    @TaskLocal public static var active: ParallelDecodeMemoryBudget?

    public let capacity: Int
    private let lock = NSLock()
    private var available: Int

    public init(capacity: UInt64) {
        self.capacity = Int(clamping: capacity)
        available = self.capacity
    }

    public static func == (lhs: ParallelDecodeMemoryBudget, rhs: ParallelDecodeMemoryBudget) -> Bool {
        lhs === rhs
    }

    fileprivate func reserve(_ requested: Int, allowPartial: Bool) -> Int {
        lock.withLock {
            guard allowPartial || requested <= available else { return 0 }
            let granted = min(max(0, requested), available)
            available -= granted
            return granted
        }
    }

    fileprivate func release(_ bytes: Int) {
        lock.withLock { available += bytes }
    }

    var availableBytes: Int { lock.withLock { available } }

    /// Bytes that no decoder holds now. Another task can reserve or return bytes before
    /// the caller acts on the value, so use it only to choose how much work to start.
    @_spi(Parallelism) public var unreservedBytes: Int { availableBytes }
}

struct ParallelDecodeMemoryReservation: Sendable {
    /// 予算から借りている byte 数。予約の写しは同じ借りを共有し、最後の写しが無くなった時に残りを返す。
    private final class Lease: Sendable {
        private let held: Mutex<Int>
        private let budget: ParallelDecodeMemoryBudget

        init(amount: Int, budget: ParallelDecodeMemoryBudget) {
            held = Mutex(amount)
            self.budget = budget
        }

        /// 借りを `bound` まで減らし、減らした分を予算へ戻す。戻り値は残った量。
        func shrink(to bound: Int) -> Int {
            let (kept, excess) = held.withLock { held in
                let kept = min(held, bound), excess = held - kept
                held = kept
                return (kept, excess)
            }
            if excess > 0 { budget.release(excess) }
            return kept
        }

        deinit {
            budget.release(held.withLock { $0 })
        }
    }

    /// 確保した時か、`shrunk(to:)` が返した時の量。
    let amount: Int
    private let lease: Lease?

    private init(amount: Int, lease: Lease?) {
        self.amount = amount
        self.lease = lease
    }

    init(upTo requested: Int, budget: ParallelDecodeMemoryBudget?) {
        let granted = budget?.reserve(requested, allowPartial: true) ?? requested
        amount = granted
        lease = granted > 0 ? budget.map { Lease(amount: granted, budget: $0) } : nil
    }

    init?(exactly requested: Int, budget: ParallelDecodeMemoryBudget?) {
        let granted = budget?.reserve(requested, allowPartial: false) ?? requested
        guard granted == requested else { return nil }
        amount = granted
        lease = granted > 0 ? budget.map { Lease(amount: granted, budget: $0) } : nil
    }

    /// `bound` を越える分をすぐ予算へ戻した予約。増やすことはない。
    /// 写しは同じ借りを共有するので、差は一度だけ戻る。写しの `amount` は変わらないので、使う量が決まったら写す前に呼ぶ。
    consuming func shrunk(to bound: Int) -> Self {
        let bound = min(amount, max(0, bound))
        return Self(amount: lease?.shrink(to: bound) ?? bound, lease: lease)
    }
}
