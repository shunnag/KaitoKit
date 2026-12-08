import Foundation

// Dmitry Shkarin の公開ドメイン Model.cpp（var.I rev.1、2002-04-28）の復号側。
// 原典の 12 バイト context と 6 バイト state を、検証付き arena offset で表す。
//
// PPMd variant I rev.1 の model で、ZIP method 98（PPMdVarIDecoder）だけが使う。割り当ては
// PPMdVarISuballocator、range coder は PPMdVarIRangeDecoder。7z と RAR が使う variant H は
// 別系統の PPMd7Model、PPMd7Suballocator、PPMd7RangeDecoding。
final class PPMdVarIModel {
    typealias Offset = PPMdVarISuballocator.Offset
    private struct State {
        var symbol: UInt8
        var frequency: Int
        var successor: Offset
    }
    private struct SEE {
        var sum: UInt16
        var shift: UInt8
        var count: UInt8
        init(_ value: Int) {
            sum = UInt16(truncatingIfNeeded: value << 3)
            shift = 3
            count = 7
        }
        init(signature: UInt32) {
            sum = UInt16(truncatingIfNeeded: signature)
            shift = UInt8(truncatingIfNeeded: signature >> 16)
            count = UInt8(truncatingIfNeeded: signature >> 24)
        }
        @inline(__always)
        mutating func mean() -> Int {
            let result = sum >> shift
            sum &-= result
            return Int(result) + (result == 0 ? 1 : 0)
        }
        @inline(__always)
        mutating func update() {
            if shift < 7 {
                count &-= 1
                if count == 0 {
                    sum &+= sum
                    count = UInt8(truncatingIfNeeded: 3 << Int(shift))
                    shift += 1
                }
            }
        }
    }

    private static let qTable: [Int] = {
        var result = [Int](repeating: 0, count: 260)
        for i in 0..<5 { result[i] = i }
        var m = 5, k = 1, step = 1
        for i in 5..<260 {
            result[i] = m
            k -= 1
            if k == 0 { step += 1; k = step; m += 1 }
        }
        return result
    }()
    private static let nsToBS = (0..<256).map { $0 < 2 ? 2 * $0 : ($0 < 11 ? 4 : 6) }
    private static let expEscape = [25, 14, 9, 7, 5, 5, 4, 4, 4, 3, 3, 3, 2, 2, 2, 2]
    /// 原典の STATE（Symbol、Freq、Successor）の byte 数。context は suballocator の 1 unit（12 byte）。
    private static let stateSize = 6
    // BinSumm は行が qTable[Freq - 1]、列が suffix の state 数・直前の成功・Flags・run の組。
    // SEE は行が qTable[NumStats + 2] - 3、列が escape の特徴 bit と Flags。
    private static let binarySummaryRows = 25
    private static let binarySummaryColumns = 64
    private static let seeRows = 24
    private static let seeColumns = 32
    private let arena: PPMdVarISuballocator
    private let maximumOrder: Int
    private var restoreMethod: Int
    private var maximumContext: Offset = 0
    private var foundState: Offset = 0
    private var orderFall = 0
    private var runLength: Int32 = 0
    private var initialRunLength: Int32 = 0
    private var initialEscape = 0
    private var previousSuccess = 0
    private var numberMasked = 0
    private var escapeCount: UInt8 = 1
    private let charMask: UnsafeMutablePointer<UInt8>
    private let binSumm: UnsafeMutablePointer<UInt16>
    private let see: UnsafeMutablePointer<SEE>
    private var dummySEE = SEE(signature: 0x84ACAF8F)
    private var needsNormalization = false

    // Test hook: 以下の四つは ZipPPMdTests と PPMdVarIMemoryTests が復元方式と arena の解放を
    // 確かめるために読む。本番の呼出元はない。
    internal private(set) var restartCount = 0
    internal private(set) var cutOffCount = 0
    internal private(set) var freezeCount = 0
    var isArenaReleased: Bool { arena.isReleased }

    init(maximumOrder: Int, memorySize: UInt64, restoreMethod: Int) throws {
        guard (2...16).contains(maximumOrder), (0...2).contains(restoreMethod) else {
            throw KaitoError.malformed("PPMd var.I: invalid model parameters")
        }
        self.maximumOrder = maximumOrder
        self.restoreMethod = restoreMethod
        arena = try PPMdVarISuballocator(memorySize: memorySize)
        charMask = .allocate(capacity: 256)
        binSumm = .allocate(capacity: Self.binarySummaryRows * Self.binarySummaryColumns)
        see = .allocate(capacity: Self.seeRows * Self.seeColumns)
        charMask.initialize(repeating: 0, count: 256)
        binSumm.initialize(repeating: 0, count: Self.binarySummaryRows * Self.binarySummaryColumns)
        see.initialize(repeating: SEE(0), count: Self.seeRows * Self.seeColumns)
        // 確保後の例外は全プロパティの初期化後に発生させ、失敗時も解放処理を通す。
        try startModelRare()
    }

    deinit {
        charMask.deinitialize(count: 256)
        charMask.deallocate()
        binSumm.deinitialize(count: Self.binarySummaryRows * Self.binarySummaryColumns)
        binSumm.deallocate()
        see.deinitialize(count: Self.seeRows * Self.seeColumns)
        see.deallocate()
    }

    func releaseArena() { arena.release() }

    // completed is local to the caller, avoiding a class-property update for
    // every byte while preserving the decoder's progress if a symbol throws.
    func decode(into buffer: UnsafeMutableRawBufferPointer, using decoder: PPMdVarIRangeDecoder,
                completed: inout Int) throws {
        for index in 0..<buffer.count {
            buffer[index] = try decodeByte(using: decoder)
            completed += 1
        }
    }

    @inline(__always)
    func decodeByte(using decoder: PPMdVarIRangeDecoder) throws -> UInt8 {
        // 前の symbol の正規化を次の要求まで遅延し、既知サイズの末尾で入力を要求しない。
        if needsNormalization { try decoder.normalize() }
        var minimum = maximumContext
        if try numStats(minimum) != 0 { try decodeSymbol1(minimum, decoder) }
        else { try decodeBinSymbol(minimum, decoder) }
        var depth = 0
        while foundState == 0 {
            try decoder.normalize()
            repeat {
                try step(&depth)
                orderFall += 1
                minimum = try suffix(minimum)
                if minimum == 0 { throw KaitoError.truncated }
            } while try numStats(minimum) == numberMasked
            try decodeSymbol2(minimum, decoder)
        }
        let selected = try state(foundState)
        if orderFall == 0, selected.successor >= arena.unitsStart {
            maximumContext = selected.successor
        } else {
            try updateModel(minimum, selected: selected)
            if escapeCount == 0 { clearMask() }
        }
        needsNormalization = true
        return selected.symbol
    }

    private func startModelRare() throws {
        charMask.update(repeating: 0, count: 256)
        escapeCount = 1
        orderFall = maximumOrder
        arena.initialize()
        initialRunLength = Int32(-min(maximumOrder, 12) - 1)
        runLength = initialRunLength
        maximumContext = try arena.allocateContext()
        let states = try arena.allocateUnits(128)
        guard maximumContext != 0, states != 0 else { throw malformed("root allocation failed") }
        try setNumStats(maximumContext, 255)
        try setFlags(maximumContext, 0)
        try setSum(maximumContext, 257)
        try setStats(maximumContext, states)
        try setSuffix(maximumContext, 0)
        for i in 0..<256 {
            try writeState(at(states, i), State(symbol: UInt8(i), frequency: 1, successor: 0))
        }
        previousSuccess = 0
        let initialBinEscape = [0x3CDD, 0x1F3F, 0x59BF, 0x48F3, 0x64A1, 0x5ABC, 0x6632, 0x6051]
        var i = 0
        for m in 0..<Self.binarySummaryRows {
            while i < Self.qTable.count, Self.qTable[i] == m { i += 1 }
            for k in 0..<Self.binarySummaryColumns {
                binSumm[m * Self.binarySummaryColumns + k] = UInt16((1 << 14) - initialBinEscape[k & 7] / (i + 1))
            }
        }
        i = 0
        for m in 0..<Self.seeRows {
            while i + 3 < Self.qTable.count, Self.qTable[i + 3] == m + 3 { i += 1 }
            for k in 0..<Self.seeColumns { see[m * Self.seeColumns + k] = SEE(2 * i + 5) }
        }
    }

    @inline(__always)
    private func decodeBinSymbol(_ c: Offset, _ decoder: PPMdVarIRangeDecoder) throws {
        // numStats at the call site validates the context and its inline state.
        let p = c + 2
        let stateIndex = try arena.checkedInt(p, count: Self.stateSize)
        var s = uncheckedState(stateIndex)
        guard (1...196).contains(s.frequency) else { throw malformed("invalid binary frequency") }
        let suffixCount = try numStats(arena.uncheckedGet32(Int(c) + 8))
        let row = Self.qTable[s.frequency - 1]
        let column = Self.nsToBS[suffixCount] + previousSuccess
            + Int(arena.uncheckedGet8(Int(c) + 1)) + Int((runLength >> 26) & 0x20)
        guard row < Self.binarySummaryRows, (0..<Self.binarySummaryColumns).contains(column) else { throw malformed("invalid binary index") }
        let index = row * Self.binarySummaryColumns + column
        let probability = Int(binSumm[index])
        if try decoder.shiftThreshold() < probability {
            try decoder.remove(low: 0, high: probability)
            foundState = p
            s.frequency += s.frequency < 196 ? 1 : 0
            arena.uncheckedPut8(UInt8(s.frequency), stateIndex + 1)
            binSumm[index] &+= UInt16(128 - ((probability + 32) >> 7))
            previousSuccess = 1
            runLength &+= 1
        } else {
            try decoder.remove(low: probability, high: 1 << 14)
            binSumm[index] &-= UInt16((probability + 32) >> 7)
            initialEscape = Self.expEscape[Int(binSumm[index] >> 10)]
            charMask[Int(s.symbol)] = escapeCount
            numberMasked = 0
            previousSuccess = 0
            foundState = 0
        }
    }

    @inline(__always)
    private func decodeSymbol1(_ c: Offset, _ decoder: PPMdVarIRangeDecoder) throws {
        // numStats at the call site covers every fixed-offset context field.
        let n = Int(arena.uncheckedGet8(Int(c)))
        let base = arena.uncheckedGet32(Int(c) + 4)
        try arena.requireUnit(base, count: (n + 1) * Self.stateSize)
        let total = Int(arena.uncheckedGet16(Int(c) + 2))
        let count = try decoder.threshold(total: total)
        // requireUnit checked (n + 1) * 6 bytes. All symbol/frequency
        // offsets below are i * 6 + {0, 1}, i <= n, inside this live span.
        // No allocation/release occurs before a selected-state update returns.
        let states = try arena.checkedBytes(base, count: (n + 1) * Self.stateSize)
        // n + 1 <= 256 and every frequency is UInt8: every partial sum
        // is <= 65,280, so wrapping addition cannot overflow even on corrupt
        // input. The range decoder still checks the resulting interval.
        var high = Int(states[1])
        if count < high {
            try decoder.remove(low: 0, high: high)
            previousSuccess = 2 * high >= total ? 1 : 0
            foundState = base
            try updateDecodedFrequency(c, base, frequency: high + 4, total: total + 4)
            runLength &+= Int32(previousSuccess)
            if high + 4 > 124 { try rescale(c) }
            return
        }
        previousSuccess = 0
        var stateBytes = states + Self.stateSize
        for i in 1...n {
            let f = Int(stateBytes[1])
            high &+= f
            if count < high {
                try decoder.remove(low: high - f, high: high)
                try update1(c, base + Offset(i * Self.stateSize), frequency: f + 4, total: total + 4)
                return
            }
            stateBytes += Self.stateSize
        }
        try decoder.remove(low: high, high: total)
        stateBytes = states
        for _ in 0...n {
            charMask[Int(stateBytes.pointee)] = escapeCount
            stateBytes += Self.stateSize
        }
        numberMasked = n
        foundState = 0
    }

    @inline(__always)
    private func update1(_ c: Offset, _ p: Offset, frequency f: Int, total: Int) throws {
        foundState = p
        try updateDecodedFrequency(c, p, frequency: f, total: total)
        // decodeSymbol1 selected i >= 1 inside the checked state block.
        let previous = p - Offset(Self.stateSize)
        if f > Int(arena.uncheckedGet8(Int(previous) + 1)) {
            try swap(p, previous)
            foundState = previous
            if f > 124 { try rescale(c) }
        }
    }

    @inline(__always)
    private func update2(_ c: Offset, _ p: Offset) throws {
        foundState = p
        // decodeSymbol2 selected p from its checked state block; range/SEE
        // updates have not allocated, released or moved either span.
        let f = Int(arena.uncheckedGet8(Int(p) + 1)) + 4
        let total = Int(arena.uncheckedGet16(Int(c) + 2)) + 4
        try updateDecodedFrequency(c, p, frequency: f, total: total)
        if f > 124 { try rescale(c) }
        escapeCount &+= 1
        runLength = initialRunLength
    }

    // Only used after decodeSymbol1/2 validate the complete context and
    // state block. p is a selected six-byte member; p + 1 and c + 2..<c + 4
    // are inside those live spans. The allocator gives multi-state storage
    // and its context disjoint live units, so the frequency write cannot change
    // NumStats or invalidate that proof. Preserve value checks and write order.
    @inline(__always)
    private func updateDecodedFrequency(_ c: Offset, _ p: Offset, frequency: Int, total: Int) throws {
        guard (0...255).contains(frequency) else { throw malformed("invalid state frequency") }
        arena.uncheckedPut8(UInt8(frequency), Int(p) + 1)
        guard (0...Int(UInt16.max)).contains(total) else { throw malformed("invalid frequency sum") }
        arena.uncheckedPut16(UInt16(total), Int(c) + 2)
    }

    @inline(__always)
    private func makeEscFreq2(_ c: Offset, n: Int) throws -> (index: Int?, scale: Int) {
        // The enclosing suffix walk already validated this multi-state context.
        if n == 255 { return (nil, 1) }
        let t = try numStats(arena.uncheckedGet32(Int(c) + 8))
        let row = Self.qTable[n + 2] - 3
        let column = (Int(arena.uncheckedGet16(Int(c) + 2)) > 11 * (n + 1) ? 1 : 0)
            + 2 * (2 * n < t + numberMasked ? 1 : 0)
            + Int(arena.uncheckedGet8(Int(c) + 1))
        guard (0..<Self.seeRows).contains(row), (0..<Self.seeColumns).contains(column) else {
            throw malformed("invalid SEE index")
        }
        let i = row * Self.seeColumns + column
        return (i, see[i].mean())
    }

    @inline(__always)
    private func decodeSymbol2(_ c: Offset, _ decoder: PPMdVarIRangeDecoder) throws {
        let n = Int(arena.uncheckedGet8(Int(c)))
        let estimator = try makeEscFreq2(c, n: n)
        let base = arena.uncheckedGet32(Int(c) + 4)
        try arena.requireUnit(base, count: (n + 1) * Self.stateSize)
        let expected = n - numberMasked
        guard expected > 0 else { throw malformed("no unmasked states") }
        // All cursors stay inside the checked (n + 1) * 6 span. The shared
        // H/I scan counts unmasked states without a branch or scratch offsets.
        // No range/SEE operation allocates; update2 ends pointer use.
        let states = try arena.checkedBytes(base, count: (n + 1) * Self.stateSize)
        let scan = PPMdStateScan.unmaskedForVariantI(in: states, count: n + 1,
                                                    mask: charMask, escapeCount: escapeCount)
        guard scan.count == expected else { throw malformed("inconsistent symbol mask") }
        let high = scan.frequency
        let total = high + estimator.scale
        let threshold = try decoder.threshold(total: total)
        if threshold < high {
            var low = 0
            var stateBytes = states
            for i in 0...n {
                let available = charMask[Int(stateBytes.pointee)] != escapeCount ? 1 : 0
                let f = Int(stateBytes[1]) &* available
                let next = low &+ f
                if threshold < next {
                    try decoder.remove(low: low, high: next)
                    if let index = estimator.index { see[index].update() }
                    else { dummySEE.update() }
                    try update2(c, base + Offset(i * Self.stateSize))
                    return
                }
                low = next
                stateBytes += Self.stateSize
            }
            throw malformed("unmasked symbol is missing")
        }
        try decoder.remove(low: high, high: total)
        numberMasked = n
        var stateBytes = states
        for _ in 0...n {
            // Already-masked symbols receive the same value again.
            charMask[Int(stateBytes.pointee)] = escapeCount
            stateBytes += Self.stateSize
        }
        if let index = estimator.index { see[index].sum &+= UInt16(truncatingIfNeeded: total) }
        else { dummySEE.sum &+= UInt16(truncatingIfNeeded: total) }
    }

    private func clearMask() {
        escapeCount = 1
        charMask.update(repeating: 0, count: 256)
    }

    private func rescale(_ c: Offset) throws {
        var base = try stats(c), n = try numStats(c)
        guard foundState >= base, (foundState - base).isMultiple(of: Offset(Self.stateSize)),
              Int(foundState - base) / Self.stateSize <= n else { throw malformed("missing rescale state") }
        var p = foundState
        while p != base {
            let previous = try arena.advance(p, -Self.stateSize)
            try swap(p, previous)
            p = previous
        }
        let first = try frequency(base) + 4
        var escape = try sum(c) + 4 - first
        let adder = orderFall != 0 || restoreMethod > 2 ? 1 : 0
        try setFrequency(base, (first + adder) >> 1)
        var total = (first + adder) >> 1
        for i in 1...n {
            p = try at(base, i)
            var s = try state(p)
            escape -= s.frequency
            s.frequency = (s.frequency + adder) >> 1
            total += s.frequency
            try writeState(p, s)
            var destination = p
            while destination > base {
                let previous = try arena.advance(destination, -Self.stateSize)
                if s.frequency <= (try frequency(previous)) { break }
                try copyState(previous, destination)
                destination = previous
            }
            try writeState(destination, s)
        }
        if try frequency(at(base, n)) == 0 {
            var removed = 0
            while n - removed >= 0, try frequency(at(base, n - removed)) == 0 { removed += 1 }
            guard removed <= n else { throw malformed("rescale removed every state") }
            escape += removed
            let oldUnits = (n + 2) >> 1
            n -= removed
            try setNumStats(c, n)
            if n == 0 {
                guard escape > 0 else { throw malformed("zero rescale escape frequency") }
                var s = try state(base)
                s.frequency = min((2 * s.frequency + escape - 1) / escape, 124 / 3)
                try arena.freeUnits(base, oldUnits)
                try writeState(oneState(c), s)
                try setFlags(c, (flags(c) & 0x10) + (s.symbol >= 0x40 ? 8 : 0))
                foundState = try oneState(c)
                return
            }
            base = try arena.shrinkUnits(base, oldUnits, (n + 2) >> 1)
            try setStats(c, base)
            var f = try flags(c) & ~8
            for i in 0...n { if try symbol(at(base, i)) >= 0x40 { f |= 8 } }
            try setFlags(c, f)
        }
        total += escape - (escape >> 1)
        guard total > 0 else { throw malformed("invalid rescale sum") }
        try setSum(c, total)
        try setFlags(c, flags(c) | 4)
        foundState = base
    }

    private func refresh(_ c: Offset, _ oldUnits: Int, scale: Bool) throws {
        let n = try numStats(c), shift = scale ? 1 : 0
        guard n > 0 else { throw malformed("refresh requires multiple states") }
        let base = try arena.shrinkUnits(stats(c), oldUnits, (n + 2) >> 1)
        try setStats(c, base)
        var f = try flags(c) & (0x10 + 4 * shift)
        var escape = try sum(c), total = 0
        for i in 0...n {
            let p = try at(base, i), old = try frequency(p)
            escape -= old
            let frequency = (old + shift) >> shift
            try setFrequency(p, frequency)
            total += frequency
            if try symbol(p) >= 0x40 { f |= 8 }
        }
        guard escape >= 0 else { throw malformed("invalid refresh escape frequency") }
        total += (escape + shift) >> shift
        try setFlags(c, f)
        try setSum(c, total)
    }

    private func createSuccessors(skip: Bool, hint: Offset, context: Offset) throws -> Offset {
        try withUnsafeTemporaryAllocation(of: Offset.self, capacity: 16) { pending in
            let selected = try state(foundState)
            let upBranch = selected.successor
            var pc = context, p = hint
            var pendingCount = 0
            defer { pending.baseAddress!.deinitialize(count: pendingCount) }
            if !skip {
                pending.baseAddress!.initialize(to: foundState)
                pendingCount = 1
            }
            var depth = 0
            if try skip || suffix(pc) != 0 {
                while true {
                    try step(&depth)
                    pc = try suffix(pc)
                    guard pc != 0 else { throw malformed("successor suffix is missing") }
                    if p == 0 {
                        p = try findState(pc, selected.symbol)
                        let f = try frequency(p)
                        if try numStats(pc) != 0 {
                            let delta = f < 124 - 9 ? 1 : 0
                            try setFrequency(p, f + delta)
                            try setSum(pc, sum(pc) + delta)
                        } else {
                            let delta = try numStats(suffix(pc)) == 0 && f < 24 ? 1 : 0
                            try setFrequency(p, f + delta)
                        }
                    }
                    let successor = try self.successor(p)
                    if successor != upBranch { pc = successor; break }
                    guard pendingCount < 16 else { throw malformed("successor stack overflow") }
                    pending.baseAddress!.advanced(by: pendingCount).initialize(to: p)
                    pendingCount += 1
                    if try suffix(pc) == 0 { break }
                    p = 0
                }
            }
            if pendingCount == 0 { return pc }
            guard upBranch >= PPMdVarISuballocator.heapStart, upBranch < arena.text else {
                throw malformed("successor text is unresolved")
            }
            let newSymbol = try arena.get8(upBranch)
            let newSuccessor = try arena.advance(upBranch, 1)
            let newFlags = (selected.symbol >= 0x40 ? 0x10 : 0) + (newSymbol >= 0x40 ? 8 : 0)
            let newFrequency: Int
            if try numStats(pc) != 0 {
                p = try findState(pc, newSymbol)
                let cf = try frequency(p) - 1
                let s0 = try sum(pc) - numStats(pc) - cf
                guard cf >= 0, s0 > 0 else { throw malformed("invalid successor frequency") }
                newFrequency = 1 + (2 * cf <= s0 ? (5 * cf > s0 ? 1 : 0) : (cf + 2 * s0 - 3) / s0)
            } else { newFrequency = try frequency(oneState(pc)) }
            for i in stride(from: pendingCount - 1, through: 0, by: -1) {
                let owner = pending[i]
                let next = try arena.allocateContext()
                if next == 0 { return 0 }
                try setNumStats(next, 0)
                try setFlags(next, newFlags)
                try writeState(oneState(next), State(symbol: newSymbol, frequency: newFrequency, successor: newSuccessor))
                try setSuffix(next, pc)
                pc = next
                try setSuccessor(owner, pc)
            }
            return pc
        }
    }

    private func reduceOrder(hint: Offset, context: Offset) throws -> Offset {
        try withUnsafeTemporaryAllocation(of: Offset.self, capacity: 16) { pending in
            let selectedSymbol = try symbol(foundState), upBranch = arena.text
            pending.baseAddress!.initialize(to: foundState)
            var pendingCount = 1
            defer { pending.baseAddress!.deinitialize(count: pendingCount) }
            var pc = context, p = hint, depth = 0
            try setSuccessor(foundState, upBranch)
            orderFall += 1
            while true {
                try step(&depth)
                if p == 0 {
                    if try suffix(pc) == 0 {
                        if restoreMethod > 2 {
                            for i in stride(from: pendingCount - 1, through: 0, by: -1) {
                                try setSuccessor(pending[i], pc)
                            }
                            arena.resetText(plusOne: true)
                            orderFall = 1
                        }
                        return pc
                    }
                    pc = try suffix(pc)
                    p = try findState(pc, selectedSymbol)
                    let f = try frequency(p)
                    if try numStats(pc) != 0 {
                        let delta = f < 124 - 9 ? 2 : 0
                        try setFrequency(p, f + delta)
                        try setSum(pc, sum(pc) + delta)
                    } else { try setFrequency(p, f + (f < 32 ? 1 : 0)) }
                } else { pc = try suffix(pc) }
                if try successor(p) != 0 { break }
                guard pendingCount < 16 else { throw malformed("reduce-order stack overflow") }
                pending.baseAddress!.advanced(by: pendingCount).initialize(to: p)
                pendingCount += 1
                try setSuccessor(p, upBranch)
                orderFall += 1
                p = 0
            }
            if restoreMethod > 2 {
                pc = try successor(p)
                for i in stride(from: pendingCount - 1, through: 0, by: -1) {
                    try setSuccessor(pending[i], pc)
                }
                arena.resetText(plusOne: true)
                orderFall = 1
                return pc
            }
            if try successor(p) <= upBranch {
                let saved = foundState
                foundState = p
                let result = try createSuccessors(skip: false, hint: 0, context: pc)
                try setSuccessor(p, result)
                foundState = saved
            }
            let result = try successor(p)
            if orderFall == 1, context == maximumContext {
                try setSuccessor(foundState, result)
                try arena.retractText()
            }
            return result
        }
    }

    private func updateModel(_ minimum: Offset, selected: State) throws {
        let fFrequency = selected.frequency, fSymbol = selected.symbol
        var fSuccessor = selected.successor
        var pc = try suffix(minimum), pc1 = maximumContext, p: Offset = 0
        if fFrequency < 124 / 4, pc != 0 {
            p = try findState(pc, fSymbol)
            if arena.uncheckedGet8(Int(pc)) != 0 {
                // findState has validated the context, complete state block and
                // returned member. Swapping states does not move the block.
                let base = arena.uncheckedGet32(Int(pc) + 4)
                if p != base {
                    let previous = p - Offset(Self.stateSize)
                    if arena.uncheckedGet8(Int(p) + 1)
                        >= arena.uncheckedGet8(Int(previous) + 1) {
                        try swap(p, previous)
                        p = previous
                    }
                }
                let f = Int(arena.uncheckedGet8(Int(p) + 1)), delta = f < 124 - 9 ? 2 : 0
                try setFrequency(p, f + delta)
                try setSum(pc, sum(pc) + delta)
            } else {
                let f = Int(arena.uncheckedGet8(Int(p) + 1))
                try setFrequency(p, f + (f < 32 ? 1 : 0))
            }
        }
        if orderFall == 0, fSuccessor != 0 {
            let result = try createSuccessors(skip: true, hint: p, context: minimum)
            try setSuccessor(foundState, result)
            if result == 0 { try restartModelRare(pc1, minimum, fSuccessor) }
            else { maximumContext = result }
            return
        }
        var next = try arena.appendText(fSymbol)
        if arena.text >= arena.unitsStart {
            try restartModelRare(pc1, minimum, fSuccessor)
            return
        }
        if fSuccessor != 0 {
            if fSuccessor < arena.unitsStart {
                fSuccessor = try createSuccessors(skip: false, hint: p, context: minimum)
            }
        } else { fSuccessor = try reduceOrder(hint: p, context: minimum) }
        if fSuccessor == 0 { try restartModelRare(pc1, minimum, fSuccessor); return }
        guard orderFall > 0 else { throw malformed("order fall underflow") }
        orderFall -= 1
        if orderFall == 0 {
            next = fSuccessor
            if maximumContext != minimum { try arena.retractText() }
        } else if restoreMethod > 2 {
            next = fSuccessor
            arena.resetText()
            orderFall = 0
        }
        let ns = try numStats(minimum)
        // 単一 state では SummFreq は Symbol/Freq と同じ二バイトを指す。
        let s0 = UInt32(try sum(minimum)) &- UInt32(ns) &- UInt32(fFrequency)
        let flag = fSymbol >= 0x40 ? 8 : 0
        var depth = 0
        while pc1 != minimum {
            try step(&depth)
            let ns1 = try numStats(pc1)
            guard ns1 < 255 else { throw malformed("too many context states") }
            if ns1 != 0 {
                p = arena.uncheckedGet32(Int(pc1) + 4)
                if ns1 & 1 != 0 {
                    p = try arena.expandUnits(p, (ns1 + 1) >> 1)
                    if p == 0 { try restartModelRare(pc1, minimum, fSuccessor); return }
                    try setStats(pc1, p)
                }
                try setSum(pc1, sum(pc1) + (3 * ns1 + 1 < ns ? 1 : 0))
            } else {
                p = try arena.allocateUnits(1)
                if p == 0 { try restartModelRare(pc1, minimum, fSuccessor); return }
                var s = try state(oneState(pc1))
                s.frequency = s.frequency < 124 / 4 - 1 ? 2 * s.frequency : 124 - 4
                try writeState(p, s)
                try setStats(pc1, p)
                try setSum(pc1, s.frequency + initialEscape + (ns > 2 ? 1 : 0))
            }
            let sum = Int(arena.uncheckedGet16(Int(pc1) + 2))
            let cf = UInt32(2 * fFrequency * (sum + 6)), sf = s0 &+ UInt32(sum)
            let frequency: Int
            if cf < 6 &* sf {
                frequency = 1 + (cf > sf ? 1 : 0) + (cf >= 4 &* sf ? 1 : 0)
                try setSum(pc1, sum + 4)
            } else {
                frequency = 4 + (cf > 9 &* sf ? 1 : 0) + (cf > 12 &* sf ? 1 : 0) + (cf > 15 &* sf ? 1 : 0)
                try setSum(pc1, sum + frequency)
            }
            try setNumStats(pc1, ns1 + 1)
            // The allocator has not moved this block since selecting p. Check
            // the enlarged span as stats(c) did before writing its last member.
            try arena.requireUnit(p, count: (ns1 + 2) * Self.stateSize)
            p += Offset((ns1 + 1) * Self.stateSize)
            try writeState(p, State(symbol: fSymbol, frequency: frequency, successor: next))
            try setFlags(pc1, flags(pc1) | flag)
            pc = try suffix(pc1)
            pc1 = pc
        }
        maximumContext = fSuccessor
    }

    // 原典の RestoreModelRare に対応する。復元中に増えた state を先に戻す。
    private func restartModelRare(_ stopped: Offset, _ minimum: Offset, _ fSuccessor: Offset) throws {
        arena.resetText()
        var pc = maximumContext, depth = 0
        while pc != stopped {
            try step(&depth)
            let old = try numStats(pc), base = try stats(pc)
            guard old > 0 else { throw malformed("invalid restore context") }
            try setNumStats(pc, old - 1)
            if old == 1 {
                var s = try state(base)
                try setFlags(pc, (flags(pc) & 0x10) + (s.symbol >= 0x40 ? 8 : 0))
                try writeState(oneState(pc), s)
                try arena.specialFreeUnit(base)
                s.frequency = (s.frequency + 11) >> 3
                try writeState(oneState(pc), s)
            } else { try refresh(pc, (old + 2) >> 1, scale: false) }
            pc = try suffix(pc)
        }
        while pc != minimum {
            try step(&depth)
            let n = try numStats(pc)
            if n == 0 {
                let p = try oneState(pc), f = try frequency(p)
                try setFrequency(p, f - (f >> 1))
            } else {
                let total = try sum(pc) + 4
                try setSum(pc, total)
                if total > 128 + 4 * n { try refresh(pc, (n + 2) >> 1, scale: true) }
            }
            pc = try suffix(pc)
        }
        if restoreMethod > 2 {
            maximumContext = fSuccessor
            arena.glueCount &+= arena.secondListStamp & 1 == 0 ? 1 : 0
        } else if restoreMethod == 2 {
            freezeCount += 1
            maximumContext = try root(maximumContext)
            var budget = arena.size / 6
            _ = try removeBinConts(maximumContext, order: 0, budget: &budget)
            restoreMethod = 3
            arena.glueCount = 0
            orderFall = maximumOrder
        } else if try restoreMethod == 0 || arena.usedMemory() < arena.size >> 1 {
            restartCount += 1
            try startModelRare()
            escapeCount = 0
        } else {
            cutOffCount += 1
            maximumContext = try root(maximumContext)
            // 各 pass は枝を短縮する。最大次数より多い無進行の繰返しは破損とする。
            var passes = 0
            repeat {
                guard passes <= maximumOrder + 1 else { throw malformed("cut-off did not converge") }
                passes += 1
                var budget = arena.size / 6
                _ = try cutOff(maximumContext, order: 0, budget: &budget)
                try arena.expandTextArea()
            } while try arena.usedMemory() > 3 * (arena.size >> 2)
            arena.glueCount = 0
            orderFall = maximumOrder
        }
    }

    private func cutOff(_ c: Offset, order: Int, budget: inout Int) throws -> Offset {
        try visit(order, &budget)
        let n = try numStats(c)
        if n == 0 {
            let p = try oneState(c), next = try successor(p)
            if next >= arena.unitsStart {
                let result = order < maximumOrder ? try cutOff(next, order: order + 1, budget: &budget) : 0
                try setSuccessor(p, result)
                if result != 0 || order <= 9 { return c }
            }
            try arena.specialFreeUnit(c)
            return 0
        }
        let units = (n + 2) >> 1
        let base = try arena.moveUnitsUp(stats(c), units)
        try setStats(c, base)
        var i = n
        for j in stride(from: n, through: 0, by: -1) {
            let p = try at(base, j), next = try successor(p)
            if next < arena.unitsStart {
                try setSuccessor(p, 0)
                try swap(p, at(base, i))
                i -= 1
            } else {
                let result = order < maximumOrder ? try cutOff(next, order: order + 1, budget: &budget) : 0
                try setSuccessor(p, result)
            }
        }
        if i != n, order != 0 {
            if i < 0 {
                try arena.freeUnits(base, units)
                try arena.specialFreeUnit(c)
                return 0
            }
            try setNumStats(c, i)
            if i == 0 {
                var s = try state(base)
                try setFlags(c, (flags(c) & 0x10) + (s.symbol >= 0x40 ? 8 : 0))
                try writeState(oneState(c), s)
                try arena.freeUnits(base, units)
                s.frequency = (s.frequency + 11) >> 3
                try writeState(oneState(c), s)
            } else { try refresh(c, units, scale: sum(c) > 16 * i) }
        }
        return c
    }

    private func removeBinConts(_ c: Offset, order: Int, budget: inout Int) throws -> Offset {
        try visit(order, &budget)
        let n = try numStats(c)
        if n == 0 {
            let p = try oneState(c), next = try successor(p)
            let result: Offset
            if next >= arena.unitsStart, order < maximumOrder {
                result = try removeBinConts(next, order: order + 1, budget: &budget)
            } else { result = 0 }
            try setSuccessor(p, result)
            let parent = try suffix(c)
            if result == 0, try numStats(parent) == 0 || flags(parent) == 0xFF {
                try arena.freeUnits(c, 1)
                return 0
            }
        } else {
            let base = try stats(c)
            for i in stride(from: n, through: 0, by: -1) {
                let p = try at(base, i), next = try successor(p)
                let result: Offset
                if next >= arena.unitsStart, order < maximumOrder {
                    result = try removeBinConts(next, order: order + 1, budget: &budget)
                } else { result = 0 }
                try setSuccessor(p, result)
            }
        }
        return c
    }

    private func root(_ context: Offset) throws -> Offset {
        var c = context, depth = 0
        while true {
            let next = try suffix(c)
            if next == 0 { return c }
            try step(&depth)
            c = next
        }
    }

    private func step(_ depth: inout Int) throws {
        guard depth <= maximumOrder else { throw malformed("cyclic context chain") }
        depth += 1
    }
    private func visit(_ order: Int, _ budget: inout Int) throws {
        guard order <= maximumOrder, budget > 0 else { throw malformed("cyclic context tree") }
        budget -= 1
    }

    // context: NumStats@0、Flags@1、SummFreq@2、Stats@4、Suffix@8。
    // 単一 state: Symbol@2、Freq@3、Successor@4。
    // 識別子は原典に合わせる: c = context の offset、p = state の offset、n = NumStats、
    // f = Freq、pc / pc1 = suffix を辿る context の cursor。
    @inline(__always)
    private func numStats(_ c: Offset) throws -> Int {
        try arena.requireUnit(c)
        return Int(try arena.get8(c))
    }
    @inline(__always)
    private func flags(_ c: Offset) throws -> Int { Int(try arena.get8(arena.advance(c, 1))) }
    @inline(__always)
    private func sum(_ c: Offset) throws -> Int { Int(try arena.get16(arena.advance(c, 2))) }
    @inline(__always)
    private func suffix(_ c: Offset) throws -> Offset {
        try arena.requireUnit(c)
        return try arena.get32(arena.advance(c, 8))
    }
    @inline(__always)
    private func stats(_ c: Offset) throws -> Offset {
        let n = try numStats(c)
        // numStats が検証した 12 バイトの文脈内に、4 バイトの参照が収まる。
        let p = arena.uncheckedGet32(Int(c) + 4)
        try arena.requireUnit(p, count: Self.stateSize * (n + 1))
        return p
    }
    @inline(__always)
    private func oneState(_ c: Offset) throws -> Offset {
        try arena.requireUnit(c)
        return try arena.advance(c, 2)
    }
    @inline(__always)
    private func setNumStats(_ c: Offset, _ n: Int) throws {
        guard (0...255).contains(n) else { throw malformed("invalid state count") }
        try arena.put8(UInt8(n), c)
    }
    @inline(__always)
    private func setFlags(_ c: Offset, _ value: Int) throws {
        try arena.put8(UInt8(truncatingIfNeeded: value), arena.advance(c, 1))
    }
    @inline(__always)
    private func setSum(_ c: Offset, _ value: Int) throws {
        guard (0...Int(UInt16.max)).contains(value) else { throw malformed("invalid frequency sum") }
        try arena.put16(UInt16(value), arena.advance(c, 2))
    }
    @inline(__always)
    private func setStats(_ c: Offset, _ p: Offset) throws { try arena.put32(p, arena.advance(c, 4)) }
    @inline(__always)
    private func setSuffix(_ c: Offset, _ p: Offset) throws { try arena.put32(p, arena.advance(c, 8)) }
    @inline(__always)
    private func at(_ base: Offset, _ index: Int) throws -> Offset {
        guard (0...255).contains(index) else { throw malformed("invalid state index") }
        return try arena.advance(base, index * Self.stateSize)
    }
    @inline(__always)
    private func symbol(_ p: Offset) throws -> UInt8 { try arena.get8(p) }
    @inline(__always)
    private func frequency(_ p: Offset) throws -> Int { Int(try arena.get8(arena.advance(p, 1))) }
    @inline(__always)
    private func successor(_ p: Offset) throws -> Offset { try arena.get32(arena.advance(p, 2)) }
    @inline(__always)
    private func setFrequency(_ p: Offset, _ value: Int) throws {
        guard (0...255).contains(value) else { throw malformed("invalid state frequency") }
        try arena.put8(UInt8(value), arena.advance(p, 1))
    }
    @inline(__always)
    private func setSuccessor(_ p: Offset, _ value: Offset) throws {
        try arena.put32(value, arena.advance(p, 2))
    }
    @inline(__always)
    private func state(_ p: Offset) throws -> State {
        guard p >= arena.unitsStart else { throw malformed("state outside unit area") }
        let i = try arena.checkedInt(p, count: Self.stateSize)
        return uncheckedState(i)
    }
    // 呼出元の checkedInt または stats が検証した 6 バイトだけを読む。
    @inline(__always)
    private func uncheckedState(_ i: Int) -> State {
        State(symbol: arena.uncheckedGet8(i), frequency: Int(arena.uncheckedGet8(i + 1)),
              successor: arena.uncheckedGet32(i + 2))
    }
    @inline(__always)
    private func writeState(_ p: Offset, _ value: State) throws {
        let i = try arena.checkedInt(p, count: Self.stateSize)
        arena.uncheckedPut8(value.symbol, i)
        guard (0...255).contains(value.frequency) else { throw malformed("invalid state frequency") }
        arena.uncheckedPut8(UInt8(value.frequency), i + 1)
        arena.uncheckedPut32(value.successor, i + 2)
    }
    @inline(__always)
    private func copyState(_ source: Offset, _ destination: Offset) throws {
        try arena.copy(from: source, to: destination, count: Self.stateSize)
    }
    @inline(__always)
    private func swap(_ a: Offset, _ b: Offset) throws {
        if a == b { return }
        let saved = try state(a)
        try copyState(b, a)
        try writeState(b, saved)
    }
    @inline(__always)
    private func findState(_ c: Offset, _ symbol: UInt8) throws -> Offset {
        let n = try numStats(c), base = try n == 0 ? oneState(c) : stats(c)
        // stats checks all multi-state bytes; oneState checks the enclosing
        // 12-byte binary context. i * 6 is within the (n + 1) * 6 span, which
        // remains live and unchanged throughout this search.
        let states = try arena.checkedBytes(base, count: (n + 1) * Self.stateSize)
        guard let index = PPMdStateScan.index(of: symbol, in: states, count: n + 1) else {
            throw malformed("suffix symbol is missing")
        }
        return base + Offset(index * Self.stateSize)
    }
    @inline(__always)
    private func malformed(_ message: String) -> KaitoError { .malformed("PPMd var.I: " + message) }
}
