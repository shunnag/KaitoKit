import Darwin

// Provenance:
// - bitplane/rar-research's unofficial RAR 1.5-4.x format notes.
// - libarchive archive_read_support_format_rar.c (BSD-2-Clause), consulted
//   for solid-stream behavior only, not for code or structure.
// - RARLab, "RAR 5.0 archive format": https://www.rarlab.com/technote.htm
// - KaitoKit's own RAR5 raw-buffer reuse pattern for drain scratch.
// No unrar, 7-Zip, XADMaster, or The Unarchiver source was used.
// RAR4Reader supplies RAR15Decoder.SolidState, RAR20Decoder.SolidState, or
// RAR29Decoder.SolidState with a known UInt64 size; RAR5Reader supplies
// RAR5Decoder.SolidState and an optional UInt64 size.

protocol RARSolidState: AnyObject {
    init(dictionarySize: UInt64) throws
    /// Window bytes `init(dictionarySize:)` allocates, checked against the
    /// dictionary limit first. Deliberately without a default: each unpack
    /// version has its own bounds, and RAR5's 128 KiB minimum is not RAR4's.
    static func allocationSize(for dictionarySize: UInt64) throws -> Int
}

extension RAR15Decoder.SolidState: RARSolidState {
    static func allocationSize(for dictionarySize: UInt64) throws -> Int { RAR15Decoder.windowSize }
}
extension RAR20Decoder.SolidState: RARSolidState {
    static func allocationSize(for dictionarySize: UInt64) throws -> Int { RAR20Decoder.windowSize }
}
extension RAR29Decoder.SolidState: RARSolidState {
    /// The declared size itself, from 64 KiB; `init` requires a power of two.
    static func allocationSize(for dictionarySize: UInt64) throws -> Int { try Checked.toInt(dictionarySize) }
}
extension RAR5Decoder.SolidState: RARSolidState {
    static func allocationSize(for dictionarySize: UInt64) throws -> Int {
        try RAR5Decoder.allocationWindowSize(for: Checked.toInt(dictionarySize))
    }
}

/// Advances a solid group in archive order and publishes generation-checked
/// ranges. Forward seeks drain and verify predecessors while retaining state;
/// backward seeks reconstruct state from the beginning of the group.
final class RARSolidCoordinator<State: RARSolidState> {
    typealias StreamFactory = (
        Int,
        State
    ) throws -> EntryStream

    private let formatLabel: String
    private let entryIndices: [Int]
    private let entryPositions: [Int: Int]
    private let dictionarySize: UInt64
    private let limits: ReadLimits
    private let factory: StreamFactory

    /// Three machine words per slot live inside the reserved arena. A complete entry is
    /// indexed only after the inner stream has verified its length and checksums.
    private struct HistoryEntry {
        var member = -1
        var start: UInt64 = 0
        var end: UInt64 = 0
    }
    private static var slotCount: Int { 128 }
    private let historyUsefulBytes: UInt64
    private let historyBudget: ParallelDecodeMemoryBudget?
    private var history: SolidOutputHistory?
    private var activeHistoryStart: UInt64?

    private let drainCapacity = 256 * 1_024
    private var drainScratch: UnsafeMutableRawPointer?
    private var state: State?
    private var nextPosition = 0
    private var activePosition: Int?
    private var activeStream: EntryStream?
    private var generation: UInt64 = 0

    init(
        formatLabel: String,
        entryIndices: [Int],
        dictionarySize: UInt64,
        limits: ReadLimits,
        historyBudget: ParallelDecodeMemoryBudget? = nil,
        publishedEntries: [ArchiveEntry] = [],
        factory: @escaping StreamFactory
    ) {
        self.formatLabel = formatLabel
        self.entryIndices = entryIndices
        self.entryPositions = Dictionary(uniqueKeysWithValues:
            entryIndices.enumerated().map { ($0.element, $0.offset) }
        )
        self.dictionarySize = dictionarySize
        self.limits = limits
        self.factory = factory
        self.historyBudget = historyBudget
        // A small group only claims the pages needed for its complete output. A missing size
        // leaves the existing bounded maximum in force. No per-member offset table is built.
        var useful: UInt64 = 0
        let maximum = UInt64(SolidOutputHistory.maximumPerGroup)
        if historyBudget != nil {
            for index in entryIndices {
                guard publishedEntries.indices.contains(index), let size = publishedEntries[index].uncompressedSize,
                      size < maximum - useful else { useful = maximum; break }
                useful += size
            }
        }
        self.historyUsefulBytes = useful
    }

    deinit {
        if let drainScratch { free(drainScratch) }
    }

    func stream(entryIndex: Int, unpackedSize: UInt64?) throws -> any Decompressor {
        guard let requestedPosition = entryPositions[entryIndex] else {
            throw KaitoError.malformed(
                "\(formatLabel) solid entry is not in its published group"
            )
        }
        generation = try Checked.add(generation, 1)

        if history == nil, let historyBudget {
            history = SolidOutputHistory(budget: historyBudget, maximumSize: limits.maxInMemorySize, usefulBytes: historyUsefulBytes,
                reservedPrefix: Self.slotCount * MemoryLayout<HistoryEntry>.stride)
            history?.allocation.initializeMemory(as: HistoryEntry.self, repeating: HistoryEntry(), count: Self.slotCount)
        }
        if let history {
            let slot = history.allocation.assumingMemoryBound(to: HistoryEntry.self)[requestedPosition % Self.slotCount]
            if slot.member == requestedPosition, history.contains(slot.start..<slot.end) {
                let expected = generation
                return history.stream(slot.start..<slot.end) { try self.checkGeneration(expected) }
            }
        }
        do {
            if state == nil || requestedPosition < nextPosition
                || activePosition.map({ requestedPosition <= $0 }) == true {
                try restart()
            }

            if activeStream != nil {
                try drainActiveStream()
            }
            while nextPosition < requestedPosition {
                try openNextStream()
                try drainActiveStream()
            }
            guard nextPosition == requestedPosition else {
                throw KaitoError.malformed(
                    "\(formatLabel) solid coordinator passed its requested entry"
                )
            }
            try openNextStream()
            let initiallyFinished = activeStream?.remaining == 0
            if initiallyFinished { completeActiveStream(preserveState: true) }
            return RARSolidRangeDecompressor<State>(
                coordinator: self,
                generation: generation,
                entryIndex: entryIndex,
                unpackedSize: unpackedSize,
                initiallyFinished: initiallyFinished
            )
        } catch {
            abandonState()
            throw error
        }
    }

    fileprivate func read(
        generation expectedGeneration: UInt64,
        entryIndex: Int,
        remaining: inout UInt64?,
        finished: inout Bool,
        into buffer: UnsafeMutableRawBufferPointer
    ) throws -> Int {
        try checkGeneration(expectedGeneration)
        guard !finished, !buffer.isEmpty else { return 0 }
        guard let activePosition,
              entryIndices[activePosition] == entryIndex,
              let activeStream else {
            throw KaitoError.malformed(
                "\(formatLabel) solid coordinator has no active entry stream"
            )
        }

        do {
            let actual = try activeStream.read(into: buffer)
            remember(buffer, count: actual)
            if let current = remaining {
                remaining = try Checked.sub(current, UInt64(actual))
            }
            if activeStream.remaining == 0 {
                finished = true
                remaining = 0
                completeActiveStream(preserveState: true)
            } else if actual == 0 {
                throw KaitoError.truncated
            }
            return actual
        } catch {
            abandonState()
            throw error
        }
    }

    private func checkGeneration(_ expectedGeneration: UInt64) throws {
        guard expectedGeneration == generation else {
            throw KaitoError.malformed(
                "a newer \(formatLabel) solid stream invalidated this stream"
            )
        }
    }

    private func remember(_ buffer: UnsafeMutableRawBufferPointer, count: Int) {
        guard let history else { return }
        let start = history.range.upperBound
        guard UInt64(count) <= UInt64.max - start else {
            self.history = nil
            activeHistoryStart = nil
            return
        }
        history.append(UnsafeRawBufferPointer(rebasing: buffer[..<count]), at: start)
    }

    private func restart() throws {
        let allocationSize = try State.allocationSize(for: dictionarySize)
        try Checked.size(UInt64(allocationSize), limit: limits.maxDictionarySize)
        state = try State(dictionarySize: dictionarySize)
        nextPosition = 0
        activePosition = nil
        activeStream = nil
    }

    private func openNextStream() throws {
        guard activeStream == nil,
              entryIndices.indices.contains(nextPosition),
              let state else {
            throw KaitoError.malformed(
                "\(formatLabel) solid coordinator cannot open its next entry"
            )
        }
        let position = nextPosition
        activeStream = try factory(entryIndices[position], state)
        activePosition = position
        activeHistoryStart = history?.range.upperBound
    }

    private func drainActiveStream() throws {
        guard let activeStream else { return }
        if drainScratch == nil {
            guard let scratch = malloc(drainCapacity) else {
                throw KaitoError.limitExceeded("unable to allocate solid drain scratch")
            }
            drainScratch = scratch
        }
        // EntryStream receives exactly the allocated extent and validates its
        // returned count. It writes bytes before CRC/limit checks read them;
        // only the successfully read prefix may be copied into the history arena.
        let scratch = UnsafeMutableRawBufferPointer(start: drainScratch!, count: drainCapacity)
        while activeStream.remaining != 0 {
            let count = try activeStream.read(into: scratch)
            remember(scratch, count: count)
            guard count > 0 || activeStream.remaining == 0 else {
                throw KaitoError.truncated
            }
        }
        completeActiveStream(preserveState: true)
    }

    private func completeActiveStream(preserveState: Bool) {
        guard let position = activePosition else { return }
        if let history, let activeHistoryStart, history.contains(activeHistoryStart..<history.range.upperBound) {
            history.allocation.assumingMemoryBound(to: HistoryEntry.self)[position % Self.slotCount] =
                HistoryEntry(member: position, start: activeHistoryStart, end: history.range.upperBound)
        }
        nextPosition = position + 1
        activePosition = nil
        activeStream = nil
        if !preserveState || nextPosition == entryIndices.count {
            state = nil
        }
    }

    /// Drops published ranges and the dictionary on a group switch, keeping
    /// the non-thread-safe parent reader's retained dictionary count at one.
    func invalidateAndRelease() {
        generation &+= 1
        abandonState()
    }

    /// Checks the abandoned range's generation and releases its stream/state.
    fileprivate func releaseAbandonedRange(
        generation expectedGeneration: UInt64,
        entryIndex: Int
    ) {
        guard expectedGeneration == generation,
              let activePosition,
              entryIndices[activePosition] == entryIndex else { return }
        invalidateAndRelease()
    }

    private func abandonState() {
        history = nil
        state = nil
        nextPosition = 0
        activePosition = nil
        activeStream = nil
    }
}

private final class RARSolidRangeDecompressor<State: RARSolidState>: Decompressor {
    private let coordinator: RARSolidCoordinator<State>
    private let generation: UInt64
    private let entryIndex: Int
    private var remaining: UInt64?
    private var finished: Bool

    init(
        coordinator: RARSolidCoordinator<State>,
        generation: UInt64,
        entryIndex: Int,
        unpackedSize: UInt64?,
        initiallyFinished: Bool
    ) {
        self.coordinator = coordinator
        self.generation = generation
        self.entryIndex = entryIndex
        self.remaining = unpackedSize
        self.finished = initiallyFinished
    }

    var isFinished: Bool { finished }

    deinit {
        coordinator.releaseAbandonedRange(
            generation: generation,
            entryIndex: entryIndex
        )
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        try coordinator.read(
            generation: generation,
            entryIndex: entryIndex,
            remaining: &remaining,
            finished: &finished,
            into: buffer
        )
    }
}

/// Without independent password verification, structural errors from damaged
/// ciphertext and from incorrect keys have the same password-error semantics.
final class RARPasswordAmbiguousDecompressor: Decompressor {
    private let base: any Decompressor
    private let expectedSize: UInt64?
    private var produced: UInt64 = 0

    init(base: any Decompressor, expectedSize: UInt64?) {
        self.base = base
        self.expectedSize = expectedSize
    }

    var isFinished: Bool {
        guard base.isFinished else { return false }
        return expectedSize.map { produced == $0 } ?? true
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        do {
            let count = try base.read(into: buffer)
            guard count >= 0, count <= buffer.count else { return count }
            if count == 0, let expectedSize, produced < expectedSize {
                throw KaitoError.wrongPassword
            }
            let (total, overflow) = produced.addingReportingOverflow(UInt64(count))
            if overflow || expectedSize.map({ total > $0 }) == true {
                throw KaitoError.wrongPassword
            }
            produced = total
            return count
        } catch {
            try Self.rethrowNormalized(error)
        }
    }

    static func rethrowNormalized(_ error: Error) throws -> Never {
        if let kaitoError = error as? KaitoError {
            switch kaitoError {
            case .malformed, .truncated:
                throw KaitoError.wrongPassword
            default:
                break
            }
        }
        throw error
    }
}
