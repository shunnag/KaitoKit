import Foundation

/// Shares a bounded in-memory key cache and cumulative work limits between the
/// readers of one book. Create a fresh scope for each independent book.
public final class ArchiveKeyDerivationScope: Sendable {
    let sevenZip: ScopedKeyCache<SevenZipAESKeyCacheKey, Data>
    let rar5: ScopedKeyCache<RAR5KeyCacheKey, RAR5DerivedKeys>

    public init(limits: ReadLimits = ReadLimits()) {
        sevenZip = ScopedKeyCache(capacity: SevenZipAESKeyCache.capacity, limit: limits.maxSevenZipEntryKDFWork,
                                  subject: "7z book KDF work")
        rar5 = ScopedKeyCache(capacity: 16, limit: limits.maxRAR5EntryKDFWork, subject: "RAR5 book KDF work")
    }
}

/// Coalesces concurrent requests for the same key. Distinct derivations run outside
/// the condition lock. Reader-local limits and cancellation still apply.
final class ScopedKeyCache<Key: Hashable & Sendable, Value: Sendable>: @unchecked Sendable {
    private let condition = NSCondition()
    private var values: [Key: Value] = [:]
    private var order: [Key] = []
    private var running: Set<Key> = []
    private var remaining: UInt64
    private let capacity: Int
    private let subject: String

    init(capacity: Int, limit: UInt64, subject: String) {
        self.capacity = capacity
        remaining = limit
        self.subject = subject
    }

    func value(for key: Key, work: UInt64, derive: () throws -> Value) throws -> Value {
        condition.lock()
        while running.contains(key) {
            if Task.isCancelled {
                condition.unlock()
                throw CancellationError()
            }
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.1))
        }
        if let cached = values[key] {
            condition.unlock()
            return cached
        }
        guard work <= remaining else {
            condition.unlock()
            throw KaitoError.limitExceeded(subject)
        }
        remaining -= work
        running.insert(key)
        condition.unlock()

        let result = Result { try derive() }
        condition.lock()
        running.remove(key)
        switch result {
        case let .success(value):
            if order.count == capacity { values.removeValue(forKey: order.removeFirst()) }
            values[key] = value
            order.append(key)
        case .failure:
            // The reader-local budget can decline before starting, or the KDF can
            // be cancelled. Only a completed derivation consumes the shared budget.
            remaining += work
        }
        condition.broadcast()
        condition.unlock()
        return try result.get()
    }
}
