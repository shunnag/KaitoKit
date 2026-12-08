import Darwin

/// A rolling window of decoded bytes. The reader and its streams are serial; only the
/// reservation is shared between readers. mmap releases resident pages on teardown.
final class SolidOutputHistory {
    static let maximumPerGroup = 4 << 20
    private static let processBudget = ParallelDecodeMemoryBudget(capacity: 16 << 20)
    private let processReservation: ParallelDecodeMemoryReservation
    private let reservation: ParallelDecodeMemoryReservation
    let allocation: UnsafeMutableRawPointer
    private let bytes: UnsafeMutableRawPointer
    let capacity: Int
    private(set) var range: Range<UInt64> = 0..<0

    init?(budget: ParallelDecodeMemoryBudget?, maximumSize: UInt64, usefulBytes: UInt64 = .max, reservedPrefix: Int = 0) {
        guard let budget else { return nil }
        let page = Int(getpagesize())
        let maximum = min(Self.maximumPerGroup, budget.capacity, Int(clamping: maximumSize))
        let useful = min(Int(clamping: usefulBytes), maximum) + reservedPrefix
        let capacity = min(maximum / page, (useful + page - 1) / page) * page
        guard capacity > reservedPrefix,
              let processReservation = ParallelDecodeMemoryReservation(exactly: capacity, budget: Self.processBudget),
              let reservation = ParallelDecodeMemoryReservation(exactly: capacity, budget: budget),
              let bytes = mmap(nil, capacity, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
              bytes != MAP_FAILED else { return nil }
        self.processReservation = processReservation
        self.capacity = capacity - reservedPrefix
        self.reservation = reservation
        self.allocation = bytes
        self.bytes = bytes + reservedPrefix
    }

    deinit { munmap(allocation, reservation.amount) }

    func reset() { range = 0..<0 }

    func append(_ input: UnsafeRawBufferPointer, at offset: UInt64) {
        guard !input.isEmpty, let source = input.baseAddress else { return }
        let end = offset + UInt64(input.count) // extent was checked by the folder/entry decoder
        let n = min(input.count, capacity)
        let slot = Int((end - UInt64(n)) % UInt64(capacity))
        let first = min(n, capacity - slot)
        let tail = source + input.count - n
        memcpy(bytes + slot, tail, first)
        if first < n { memcpy(bytes, tail + first, n - first) }
        let oldest = end - min(UInt64(capacity), end)
        range = max(oldest, range.upperBound == offset ? range.lowerBound : offset)..<end
    }

    func contains(_ interval: Range<UInt64>) -> Bool {
        !interval.isEmpty && interval.lowerBound >= range.lowerBound && interval.upperBound <= range.upperBound
    }

    /// Each read first checks the original coordinator's generation. A stale stream cannot
    /// consume replay bytes, pin the arena after invalidation, or advance the live decoder.
    func stream(_ interval: Range<UInt64>, validate: @escaping () throws -> Void) -> any Decompressor {
        Replay(history: self, interval: interval, validate: validate)
    }

    private final class Replay: Decompressor {
        private weak var history: SolidOutputHistory?
        private var position: UInt64
        private let end: UInt64
        private let validate: () throws -> Void

        init(history: SolidOutputHistory, interval: Range<UInt64>, validate: @escaping () throws -> Void) {
            self.history = history
            position = interval.lowerBound
            end = interval.upperBound
            self.validate = validate
        }

        var isFinished: Bool { position == end }

        func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            try validate()
            guard position < end, !buffer.isEmpty, let destination = buffer.baseAddress else { return 0 }
            guard let history, history.contains(position..<end) else {
                throw KaitoError.malformed("solid history is no longer available")
            }
            let n = min(buffer.count, Int(end - position)) // retained range is at most capacity
            let slot = Int(position % UInt64(history.capacity))
            let first = min(n, history.capacity - slot)
            memcpy(destination, history.bytes + slot, first)
            if first < n { memcpy(destination + first, history.bytes, n - first) }
            position += UInt64(n)
            return n
        }
    }
}
