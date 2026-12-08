import Foundation

protocol DirectIndependentDataDecoding: Decompressor {
    func decodeDirect() throws -> Data
}

/// 独立した frame / member / chunk の結果を入力順に返す。葉は他の葉を待たない。
/// 失敗した単位は順番が来てから直列で再実行し、単位内の部分出力と元のエラーも保存する。
final class ParallelIndependentDecompressor: Decompressor {
    struct Unit: Sendable {
        let outputSize: Int
        let heldBytes: Int
        let makeDecoder: @Sendable () throws -> any Decompressor

        init(outputSize: UInt64, scratchBytes: UInt64,
             makeDecoder: @escaping @Sendable () throws -> any Decompressor) throws {
            self.outputSize = try Checked.toInt(outputSize)
            heldBytes = try Checked.toInt(Checked.add(Checked.add(outputSize, 1), scratchBytes))
            self.makeDecoder = makeDecoder
        }
    }

    final class Diagnostics: @unchecked Sendable {
        private let lock = NSLock()
        private var live = 0, peak = 0, held = 0, peakHeld = 0
        var liveWorkers: Int { lock.withLock { live } }
        var peakWorkers: Int { lock.withLock { peak } }
        var heldBytes: Int { lock.withLock { held } }
        var peakHeldBytes: Int { lock.withLock { peakHeld } }
        fileprivate func worker(_ delta: Int) { lock.withLock { live += delta; peak = max(peak, live) } }
        fileprivate func bytes(_ delta: Int) { lock.withLock { held += delta; peakHeld = max(peakHeld, held) } }
        func serialFallback() { lock.withLock { peak = max(peak, 1) } }
    }
    private final class Reservation: Sendable {
        let diagnostics: Diagnostics?
        let bytes: Int
        init(_ bytes: Int, _ diagnostics: Diagnostics?) {
            self.bytes = bytes; self.diagnostics = diagnostics; diagnostics?.bytes(bytes)
        }
        deinit { diagnostics?.bytes(-bytes) }
    }
    private struct Decoded: Sendable {
        let bytes: Data
        let reservation: Reservation
    }
    /// queue の予約を実行された leaf だけが結果へ移す。返却済みの予約を closure に残さない。
    private final class PendingJob: @unchecked Sendable {
        var reservation: Reservation?
        init(_ reservation: Reservation) { self.reservation = reservation }
    }
    private final class Workers: @unchecked Sendable {
        private let condition = NSCondition()
        private let group = LeafDecodePool.Group()
        let diagnostics: Diagnostics?
        private var abandoned = false
        private var tickets: [Int: LeafDecodePool.Ticket] = [:]
        private var results: [Int: Result<Decoded, any Error>] = [:]

        // Running jobs can outlive their decoder after abandon().
        private let reservation: ParallelDecodeMemoryReservation
        init(_ diagnostics: Diagnostics?, reservation: ParallelDecodeMemoryReservation) {
            self.diagnostics = diagnostics
            self.reservation = reservation
        }
        var isAbandoned: Bool { condition.withLock { abandoned } }
        func abandon() {
            condition.lock(); abandoned = true; results.removeAll(); tickets.removeAll(); condition.broadcast(); condition.unlock()
            LeafDecodePool.shared.cancel(group: group)
        }
        func submit(_ unit: Unit, id: Int) {
            let pending = PendingJob(Reservation(unit.heldBytes, diagnostics))
            let ticket = LeafDecodePool.shared.submit(group: group) { [self] in
                guard !isAbandoned else { return }
                diagnostics?.worker(1)
                defer { diagnostics?.worker(-1) }
                var result: Result<Decoded, any Error>? = Result {
                    let reservation = pending.reservation!
                    pending.reservation = nil
                    let decoder = try unit.makeDecoder()
                    if let direct = decoder as? DirectIndependentDataDecoding {
                        let output = try direct.decodeDirect()
                        guard output.count == unit.outputSize, direct.isFinished else {
                            throw KaitoError.malformed("independent unit output size mismatch")
                        }
                        return Decoded(bytes: output, reservation: reservation)
                    }
                    // 余分な 1 byte で、宣言長の後の終端検査と過大な出力を両方確認する。
                    let capacity = unit.outputSize + 1
                    var output = Data(count: capacity)
                    try output.withUnsafeMutableBytes { destination in
                        var total = 0
                        while !decoder.isFinished, total < capacity {
                            if isAbandoned { throw CancellationError() }
                            let count = min(256 * 1_024, capacity - total)
                            let produced = try decoder.read(into: UnsafeMutableRawBufferPointer(
                                rebasing: destination[total..<(total + count)]))
                            guard produced > 0 || decoder.isFinished else {
                                throw KaitoError.malformed("independent decoder made no progress")
                            }
                            total += produced
                        }
                        guard total == unit.outputSize, decoder.isFinished else {
                            throw KaitoError.malformed("independent unit output size mismatch")
                        }
                    }
                    output.removeLast()
                    return Decoded(bytes: output, reservation: reservation)
                }
                condition.lock()
                if !abandoned { results[id] = result }
                result = nil
                condition.broadcast(); condition.unlock()
            }
            condition.withLock { if !abandoned { tickets[id] = ticket } }
        }
        func take(_ id: Int) throws -> Result<Decoded, any Error> {
            var hasWaited = false
            while true {
                try Task.checkCancellation()
                condition.lock()
                if let result = results.removeValue(forKey: id) { tickets.removeValue(forKey: id); condition.unlock(); return result }
                if abandoned { condition.unlock(); throw CancellationError() }
                let ticket = tickets[id]
                condition.unlock()
                // まず Dispatch に譲り、1 poll 待っても未開始の葉だけを lock の外で実行する。
                if hasWaited, let ticket, LeafDecodePool.shared.runInline(ticket) { continue }
                condition.lock()
                if results[id] != nil || abandoned { condition.unlock(); continue }
                _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05))
                condition.unlock()
                hasWaited = true
            }
        }
    }

    private let units: [Unit]
    private let firstUnit: Int
    private let workerCount: Int
    private let coalescingReads: Bool
    private let streamsFirstUnit: Bool
    private let workers: Workers
    private var spare: Reservation?
    private var firstReservation: Reservation?
    private var firstOutputCount = 0
    private var submitted = 0, emitted = 0, currentOffset = 0
    private var current: Decoded?
    private var replaying = false
    private var serial: (any Decompressor)?
    private var terminalError: (any Error)?
    private(set) var isFinished = false

    /// 予約は実行中・待機中・未返却の出力に渡す。追加の一単位分は失敗時の直列再実行用。
    /// 走査や予算で並列化できないときは、呼出元が元の直列 decoder に戻す。
    /// 7z の先頭単位は consumer で逐次復号し、同じ read の充足と失敗順を保つ。
    init?(units: [Unit], limits: ReadLimits, workers: Int, diagnostics: Diagnostics? = nil,
          coalescingReads: Bool = false, streamsFirstUnit: Bool = false,
          reservation suppliedReservation: ParallelDecodeMemoryReservation? = nil, retainedInputBytes: Int = 0,
          startingAt firstUnit: Int = 0) {
        guard units.indices.contains(firstUnit), units.count - firstUnit >= 2,
              let maximum = units[firstUnit...].lazy.map(\.heldBytes).max(), maximum > 0 else { return nil }
        let reservation = suppliedReservation ?? limits.reserveParallelDecodeMemory()
        let jobBudget = max(0, reservation.amount - retainedInputBytes)
        let count = min(max(1, workers), LeafDecodePool.shared.capacity, units.count - firstUnit,
                        max(0, jobBudget / maximum - 1))
        guard count >= 2 else { return nil }
        self.units = units
        self.firstUnit = firstUnit
        emitted = firstUnit
        submitted = firstUnit
        workerCount = count; self.workers = Workers(diagnostics, reservation: reservation)
        self.coalescingReads = coalescingReads
        self.streamsFirstUnit = streamsFirstUnit
        spare = Reservation(maximum, diagnostics)
    }
    deinit { workers.abandon() }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if let terminalError { throw terminalError }
        guard !buffer.isEmpty, !isFinished else { return 0 }
        // LZMA2 の read は reset を跨いで 256 KiB まで満たす。失敗した read の
        // 部分出力を返さない性質も保つため、単位境界だけでは呼出元へ返さない。
        let capacity = min(buffer.count, 256 * 1_024)
        var written = 0
        do {
            try Task.checkCancellation()
            while emitted < units.count {
                if streamsFirstUnit, emitted == firstUnit {
                    if submitted == firstUnit {
                        // consumer も一つの実行枠と予約を使う。後続の worker は count - 1
                        // 個までで、予算と失敗時の spare は従来と同じ上限を守る。
                        firstReservation = Reservation(units[firstUnit].heldBytes, workers.diagnostics)
                        submitted = firstUnit + 1
                    }
                    while submitted < units.count, submitted - emitted < workerCount {
                        workers.submit(units[submitted], id: submitted); submitted += 1
                    }
                    if serial == nil { serial = try units[firstUnit].makeDecoder() }
                    // written <= capacity <= buffer.count。既に返却予定の prefix を除いた
                    // 残りだけを渡し、単位境界も同じ read の中で満たす。
                    let destination = UnsafeMutableRawBufferPointer(rebasing: buffer[written..<capacity])
                    let count = try serial!.read(into: destination)
                    if count > 0 {
                        firstOutputCount += count
                        written += count
                        if !coalescingReads || written == capacity { return written }
                        continue
                    }
                    guard serial!.isFinished else { throw KaitoError.malformed("independent decoder made no progress") }
                    guard firstOutputCount == units[firstUnit].outputSize else {
                        throw KaitoError.malformed("independent unit output size mismatch")
                    }
                    serial = nil; firstReservation = nil; emitted += 1
                    continue
                }
                if replaying {
                    if serial == nil { serial = try units[emitted].makeDecoder() }
                    let destination = coalescingReads
                        ? UnsafeMutableRawBufferPointer(rebasing: buffer[written..<capacity]) : buffer
                    let count = try serial!.read(into: destination)
                    if count > 0 {
                        written += count
                        if !coalescingReads || written == capacity { return written }
                        continue
                    }
                    guard serial!.isFinished else { throw KaitoError.malformed("independent decoder made no progress") }
                    serial = nil; emitted += 1
                    continue
                }
                if current == nil {
                    while submitted < units.count, submitted - emitted < workerCount {
                        workers.submit(units[submitted], id: submitted); submitted += 1
                    }
                    switch try workers.take(emitted) {
                    case .success(let decoded): current = decoded
                    case .failure:
                        workers.abandon(); replaying = true
                        continue
                    }
                }
                let count = min(capacity - written, units[emitted].outputSize - currentOffset)
                if count > 0 {
                    current!.bytes.withUnsafeBytes { bytes in
                        buffer.baseAddress!.advanced(by: written).copyMemory(
                            from: bytes.baseAddress!.advanced(by: currentOffset), byteCount: count)
                    }
                    currentOffset += count
                    written += count
                }
                if currentOffset == units[emitted].outputSize {
                    current = nil; currentOffset = 0; emitted += 1
                    if emitted == units.count { isFinished = true; spare = nil }
                }
                if count > 0, !coalescingReads || written == capacity { return written }
            }
            isFinished = true; spare = nil
            return written
        } catch {
            terminalError = error; workers.abandon(); current = nil; serial = nil; spare = nil; firstReservation = nil
            throw error
        }
    }
}
