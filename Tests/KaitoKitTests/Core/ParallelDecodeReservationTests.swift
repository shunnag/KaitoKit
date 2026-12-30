import Foundation
@_spi(Parallelism) @testable import KaitoKit
import Synchronization
import XCTest

/// 共有の予算から並列 decoder が持ち続ける量と、残りの予算で二つ目の decoder が並列になることの試験。
/// 保持量・投入の時点・観測値の期待値は、decoder の値を使わずに、書庫の大きさと窓の規則から求める。
final class ParallelDecodeReservationTests: XCTestCase {
    private typealias Subject = ParallelDecodeReservationSubject

    /// どの decoder も二つ以上が並列に動ける大きさ。確保はしない。
    private static let capacity = 1 << 30

    // MARK: - 形式ごとの保持量

    func testSevenZip() throws {
        let subject = try Subject.sevenZip()
        try check(subject, held: subject.bound(), secondSubmissions: subject.submissions())
    }

    func testXZ() throws {
        let subject = try Subject.xz()
        try check(subject, held: subject.bound(), secondSubmissions: subject.submissions())
    }

    func testBzip2() throws {
        let subject = try Subject.bzip2()
        try check(subject, held: subject.bound(), secondSubmissions: subject.submissions())
    }

    func testLZ4() throws {
        let subject = Subject.lz4()
        try check(subject, held: subject.bound(), secondSubmissions: subject.submissions())
    }

    func testWIM() throws {
        let subject = try Subject.wim()
        try check(subject, held: subject.bound(), secondSubmissions: subject.submissions())
    }

    func testRAR5() throws {
        let subject = Subject.rar5()
        try check(subject, held: subject.bound(), secondSubmissions: subject.submissions())
    }

    func testZstd() throws {
        let subject = try Subject.zstd()
        try check(subject, held: subject.bound(), secondSubmissions: subject.submissions())
    }

    func testLzip() throws {
        let subject = try Subject.lzip()
        try check(subject, held: subject.bound(), secondSubmissions: subject.submissions())
    }

    func testPbzx() throws {
        let subject = try Subject.pbzx()
        try check(subject, held: subject.bound(), secondSubmissions: subject.submissions())
    }

    /// 一つ目を読みかけのまま、同じ予算で二つ目を最後まで読む。
    private func check(_ subject: Subject, held: Int, secondSubmissions: [Int],
                       file: StaticString = #filePath, line: UInt = #line) throws {
        try Subject.requireWorkers()
        let budget = ParallelDecodeMemoryBudget(capacity: UInt64(Self.capacity)), diagnostics = LeafDecodeDiagnostics()
        try ParallelDecodeMemoryBudget.$active.withValue(budget) {
            let first = try subject.start(diagnostics: diagnostics)
            XCTAssertEqual(budget.capacity - budget.availableBytes, held, "held by \(subject.name)", file: file, line: line)
            do {
                let second = try subject.start()
                try second.finish()
                XCTAssertTrue(second.output == subject.expected, subject.name, file: file, line: line)
                XCTAssertEqual(second.submissions, secondSubmissions, "second \(subject.name)", file: file, line: line)
            }
            Self.wait { budget.capacity - budget.availableBytes == held }
            XCTAssertEqual(budget.capacity - budget.availableBytes, held, "the second \(subject.name) returned its bytes", file: file, line: line)
            try first.finish()
            XCTAssertTrue(first.output == subject.expected, subject.name, file: file, line: line)
            XCTAssertEqual(first.submissions, subject.submissions(), "first \(subject.name)", file: file, line: line)
        }
        assertFree(budget, subject.name, file: file, line: line)
        if subject.reportsHeldBytes {
            // 観測値が数えない入力や単位の表を足しても、式の上限を越えない。
            let peak = diagnostics.peakHeldBytes + subject.uncounted
            XCTAssertGreaterThan(diagnostics.peakHeldBytes, 0, subject.name, file: file, line: line)
            XCTAssertLessThanOrEqual(peak, subject.bound(), subject.name, file: file, line: line)
            if subject.reachesBound { XCTAssertEqual(peak, subject.bound(), "the bound of \(subject.name) is exact", file: file, line: line) }
            Self.wait { diagnostics.heldBytes == 0 }
            XCTAssertEqual(diagnostics.heldBytes, 0, subject.name, file: file, line: line)
        }
        if !secondSubmissions.isEmpty { try checkExactFit(subject, file: file, line: line) }
    }

    /// 上限の二つ分ちょうどの予算で、二つまでは worker を減らさずに並列になり、三つ目は待たずに直列で読む。
    private func checkExactFit(_ subject: Subject, file: StaticString, line: UInt) throws {
        let budget = ParallelDecodeMemoryBudget(capacity: UInt64(2 * subject.bound()))
        try ParallelDecodeMemoryBudget.$active.withValue(budget) {
            let runs = try [subject.start(), subject.start()]
            XCTAssertEqual(budget.availableBytes, 0, subject.name, file: file, line: line)
            let third = try subject.start()
            for (run, submissions) in [(third, []), (runs[0], subject.submissions()), (runs[1], subject.submissions())] {
                try run.finish()
                XCTAssertTrue(run.output == subject.expected, subject.name, file: file, line: line)
                XCTAssertEqual(run.submissions, submissions, subject.name, file: file, line: line)
            }
        }
        assertFree(budget, subject.name, file: file, line: line)
    }

    /// 途中の単位から始める decoder の上限は、残りの単位だけで決まる。
    func testTheRemainingUnitsDecideTheBound() throws {
        try Subject.requireWorkers()
        let units = try [900_000, 10_000, 30_000, 20_000, 10_000].map { size in
            try ParallelIndependentDecompressor.Unit(outputSize: size, scratchBytes: 7) { throw KaitoError.truncated }
        }
        for (start, largest) in [(0, 900_000), (1, 30_000), (2, 30_000)] {
            let budget = ParallelDecodeMemoryBudget(capacity: UInt64(Self.capacity))
            ParallelDecodeMemoryBudget.$active.withValue(budget) {
                let decoder = ParallelIndependentDecompressor(units: units, limits: ReadLimits(), workers: Subject.workers,
                                                              retainedInputBytes: 5, startingAt: start)
                XCTAssertNotNil(decoder)
                XCTAssertEqual(budget.capacity - budget.availableBytes, (Subject.workers + 1) * (largest + 1 + 7) + 5)
                withExtendedLifetime(decoder) {}
            }
            assertFree(budget, "start=\(start)")
        }
    }

    /// 7z の離れた entry へは、読みかけの decoder が共有の予算を持っていても、予算が無い時と同じに飛び越して並列に読む。
    func testSevenZipJumpsWhileTheCurrentDecoderIsHeld() throws {
        try Subject.requireWorkers()
        var fixture = Subject.sevenZipFixture
        fixture.folderCRC = nil
        let offset = fixture.payloads.prefix(3).reduce(0) { $0 + $1.count }, budget = ParallelDecodeMemoryBudget(capacity: UInt64(Self.capacity))
        for active in [nil, budget] {
            let submissions = Mutex(0)
            try ParallelDecodeMemoryBudget.$active.withValue(active) {
                try LeafDecodePool.$testingSubmission.withValue({ submissions.withLock { $0 += 1 } }) {
                    let coordinator = try SevenZipFolderCoordinator(factory: fixture.factory(workers: Subject.workers))
                    XCTAssertEqual(try drain(coordinator.stream(offset: 0, length: 1)), fixture.output.prefix(1))
                    XCTAssertEqual(submissions.withLock { $0 }, 2)
                    let rest = try coordinator.stream(offset: UInt64(offset), length: UInt64(fixture.output.count - offset),
                                                      seekingToIndependentEntry: true)
                    XCTAssertTrue(try drain(rest) == fixture.output.dropFirst(offset))
                    XCTAssertEqual(submissions.withLock { $0 }, 4, "budget=\(active != nil)")
                }
            }
        }
        assertFree(budget, "7z")
    }

    // MARK: - 一つだけの decoder

    /// 予算を独り占めする decoder の worker 数と投入の時点は、窓の規則だけで決まる。予算が無い時も、上限ちょうどの時も変わらない。
    func testLoneDecodersKeepTheirWorkersAndSubmissions() throws {
        try Subject.requireWorkers()
        for subject in try Subject.all() {
            for capacity in [nil, Self.capacity, subject.bound()] {
                let budget = capacity.map { ParallelDecodeMemoryBudget(capacity: UInt64($0)) }
                try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                    let run = try subject.start()
                    try run.finish()
                    XCTAssertTrue(run.output == subject.expected, subject.name)
                    XCTAssertEqual(run.submissions, subject.submissions(), "\(subject.name) capacity=\(capacity ?? -1)")
                }
                if let budget { assertFree(budget, subject.name) }
            }
        }
    }

    /// 上限に 1 byte 足りない予算では worker を一つ減らす。
    func testOneMissingByteCostsOneWorker() throws {
        try Subject.requireWorkers()
        for subject in try Subject.all() where subject.memoryDecidesWorkers {
            let budget = ParallelDecodeMemoryBudget(capacity: UInt64(subject.bound() - 1))
            try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                let run = try subject.start()
                try run.finish()
                XCTAssertTrue(run.output == subject.expected, subject.name)
                XCTAssertEqual(run.submissions, subject.submissions(workers: Subject.workers - 1), subject.name)
            }
            assertFree(budget, subject.name)
        }
    }

    // MARK: - 予約

    /// 差は一度だけ返る。残りは、写しがすべて無くなった時に返る。
    func testShrinkingReturnsTheDifferenceOnce() {
        let budget = ParallelDecodeMemoryBudget(capacity: 100)
        var granted: ParallelDecodeMemoryReservation? = ParallelDecodeMemoryReservation(upTo: 80, budget: budget)
        let copy = granted
        var kept: ParallelDecodeMemoryReservation? = granted?.shrunk(to: 30)
        XCTAssertEqual([kept?.amount, copy?.amount, budget.availableBytes], [30, 80, 70])
        // 残した量より大きい上限では増えず、小さい上限ではさらに返す。
        XCTAssertEqual([copy?.shrunk(to: 50).amount, budget.availableBytes], [30, 70])
        XCTAssertEqual([copy?.shrunk(to: 20).amount, budget.availableBytes], [20, 80])
        granted = nil; kept = nil
        XCTAssertEqual(budget.availableBytes, 80)
        withExtendedLifetime(copy) {}
    }

    func testShrinkingToNothingAndWithoutABudget() {
        let budget = ParallelDecodeMemoryBudget(capacity: 100)
        do {
            let granted = ParallelDecodeMemoryReservation(upTo: 40, budget: budget).shrunk(to: -1)
            XCTAssertEqual([granted.amount, budget.availableBytes], [0, 100])
        }
        XCTAssertEqual(budget.availableBytes, 100)
        XCTAssertEqual(ParallelDecodeMemoryReservation(upTo: 40, budget: nil).shrunk(to: 10).amount, 10)
        XCTAssertEqual(ParallelDecodeMemoryReservation(upTo: 40, budget: nil).shrunk(to: 50).amount, 40)
        let exact = ParallelDecodeMemoryReservation(exactly: 100, budget: budget)?.shrunk(to: 60)
        XCTAssertEqual([exact?.amount, budget.availableBytes], [60, 40])
        withExtendedLifetime(exact) {}
    }

    /// 予算の空きは、確保・縮小・返却のたびに変わる。
    func testUnreservedBytesFollowTheReservations() {
        let budget = ParallelDecodeMemoryBudget(capacity: 100)
        XCTAssertEqual(budget.unreservedBytes, 100)
        var granted: ParallelDecodeMemoryReservation? = ParallelDecodeMemoryReservation(upTo: 80, budget: budget)
        XCTAssertEqual(budget.unreservedBytes, 20)
        granted = granted?.shrunk(to: 30)
        XCTAssertEqual(budget.unreservedBytes, 70)
        granted = nil
        XCTAssertEqual(budget.unreservedBytes, 100)
        withExtendedLifetime(granted) {}
    }

    /// 写しを持つ thread が同時に減らしては手放しても、予算は増えも減りもしない。
    func testConcurrentShrinksBalance() {
        let budget = ParallelDecodeMemoryBudget(capacity: 1_000)
        for round in 0..<200 {
            let granted = ParallelDecodeMemoryReservation(upTo: 1_000, budget: budget)
            DispatchQueue.concurrentPerform(iterations: 8) { index in
                XCTAssertLessThanOrEqual(granted.shrunk(to: 900 - (index * 37 + round) % 800).amount, 900)
                XCTAssertLessThanOrEqual(budget.availableBytes, 1_000)
            }
            XCTAssertGreaterThanOrEqual(budget.availableBytes, 100)
        }
        XCTAssertEqual(budget.availableBytes, 1_000)
    }

    // MARK: - 返却

    /// 四つの decoder が予算を取り合っても、出力は変わらず、予算は越えない。
    func testConcurrentDecodersShareTheBudget() throws {
        try Subject.requireWorkers()
        for subject in try Subject.all() {
            let budget = ParallelDecodeMemoryBudget(capacity: UInt64(2 * subject.bound() + 1))
            DispatchQueue.concurrentPerform(iterations: 4) { _ in
                do {
                    try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                        let run = try subject.start()
                        XCTAssertTrue((0...budget.capacity).contains(budget.availableBytes), subject.name)
                        try run.finish()
                        XCTAssertTrue(run.output == subject.expected, subject.name)
                    }
                } catch { XCTFail("\(subject.name): \(error)") }
            }
            assertFree(budget, subject.name)
        }
    }

    func testAbandonedDecodersReturnEverything() throws {
        try Subject.requireWorkers()
        for subject in try Subject.all() {
            let budget = ParallelDecodeMemoryBudget(capacity: UInt64(Self.capacity))
            try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                let run = try subject.start()
                XCTAssertLessThan(budget.availableBytes, budget.capacity, subject.name)
                XCTAssertEqual(run.output.count, 1)
            }
            assertFree(budget, subject.name)
        }
    }

    func testCancelledDecodersReturnEverything() async throws {
        try Subject.requireWorkers()
        for subject in try Subject.all() {
            let budget = ParallelDecodeMemoryBudget(capacity: UInt64(Self.capacity))
            let failure = await Task.detached { () -> (any Error)? in
                do {
                    try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                        let run = try subject.start()
                        withUnsafeCurrentTask { $0?.cancel() }
                        try run.finish()
                    }
                    return nil
                } catch { return error }
            }.value
            if subject.checksCancellation { XCTAssertTrue(failure is CancellationError, "\(subject.name) \(String(describing: failure))") }
            assertFree(budget, subject.name)
        }
    }

    func testDamagedInputsReturnEverything() throws {
        try Subject.requireWorkers()
        for subject in try Subject.all() {
            let budget = ParallelDecodeMemoryBudget(capacity: UInt64(Self.capacity))
            XCTAssertThrowsError(try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                try subject.start(damaged: true).finish()
            }, subject.name)
            assertFree(budget, subject.name)
        }
    }

    // MARK: - 7z の判断の cache

    /// 一部しか確保できずに直列にした判断は残さない。全量を確保できた時に並列にし、その単位の表は残す。
    func testPartialGrantLeavesTheSevenZipDecisionOpen() throws {
        let subject = try Subject.sevenZip(), unit = Subject.sevenZipUnit, capacity = 4 * unit
        let fixture = Subject.sevenZipFixture, cache = LZMA2ResetIndexCache()
        let factory = try fixture.factory(workers: Subject.workers, limits: ReadLimits(parallelDecodeMemory: UInt64(capacity)),
                                          resetIndexCache: cache)
        let budget = ParallelDecodeMemoryBudget(capacity: UInt64(capacity))
        try ParallelDecodeMemoryBudget.$active.withValue(budget) {
            var other: ParallelDecodeMemoryReservation? = ParallelDecodeMemoryReservation(upTo: unit + 1, budget: budget)
            XCTAssertEqual(other?.amount, unit + 1)
            let serial = try factory.makeDecoder()
            XCTAssertFalse(serial is ParallelIndependentDecompressor)
            XCTAssertNil(cache.parallelUnits)
            XCTAssertEqual(budget.availableBytes, capacity - unit - 1)
            XCTAssertTrue(try drain(serial) == subject.expected)
            other = nil
            for _ in 0..<2 {
                let decoder = try factory.makeDecoder()
                XCTAssertTrue(decoder is ParallelIndependentDecompressor)
                guard case .success(let units?) = cache.parallelUnits else { return XCTFail("the units were not kept") }
                XCTAssertEqual(units.count, fixture.payloads.count)
                XCTAssertTrue(try drain(decoder) == subject.expected)
            }
        }
        assertFree(budget, subject.name)
    }

    // MARK: - support

    private func assertFree(_ budget: ParallelDecodeMemoryBudget, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        Self.wait { budget.availableBytes == budget.capacity }
        XCTAssertEqual(budget.availableBytes, budget.capacity, "\(name) returned everything", file: file, line: line)
    }

    private static func wait(until condition: () -> Bool) {
        let deadline = Date(timeIntervalSinceNow: 5)
        while !condition(), Date() < deadline { Thread.sleep(forTimeInterval: 0.001) }
    }
}

/// 一つの形式の入力と、その並列 decoder の作り方。DecodeReservationProbeTests も使う。
struct ParallelDecodeReservationSubject: Sendable {
    /// どの形式にも頼む worker 数。
    static let workers = 3
    /// 最初の 1 byte の後の read の大きさ。
    private static let buffer = 4_099

    let name: String
    let expected: Data
    private let source: FaultSource
    /// 壊れた中身。nil なら source の終わりの近くを、読みかけてから読めなくする。
    private var damagedInput: Data?
    /// 直列で再実行する単位や辞書を含めて、`workers` 個の worker が同時に持つ byte 数の上限。
    private let boundForWorkers: @Sendable (Int) -> Int
    /// 上限のうち、観測値が数えない分。
    private(set) var uncounted = 0
    /// 観測値の最大が上限に等しい。単位の大きさが揃っていて、投入した時に予約する形式だけ。
    private(set) var reachesBound = false
    private(set) var reportsHeldBytes = true
    /// 保持量の上限が、使える worker の数を決める。
    private(set) var memoryDecidesWorkers = true
    private(set) var checksCancellation = true
    /// 葉を投入する位置（展開後の byte 数）。
    private let boundaries: @Sendable (Int) -> [Int]
    /// 一回の read が単位の境界を越えて続く。
    private var readsAcrossUnits = false
    private let make: @Sendable (any ByteSource, LeafDecodeDiagnostics?) throws -> any Decompressor

    static func requireWorkers() throws {
        try XCTSkipIf(LeafDecodePool.shared.capacity < workers, "needs \(workers) workers")
    }

    static func all() throws -> [Self] {
        [try sevenZip(), try xz(), try bzip2(), lz4(), try wim(), rar5(), try zstd(), try lzip(), try pbzx()]
    }

    func bound(workers: Int = Self.workers) -> Int { boundForWorkers(workers) }

    /// 投入した時に返し終えている byte 数。投入の順に並ぶ。
    func submissions(workers: Int = Self.workers) -> [Int] {
        boundaries(workers).map { boundary in
            // 境界を越える read は、返す前に次の単位を投入する。
            guard readsAcrossUnits, boundary > 1 else { return boundary }
            return 1 + (boundary - 1) / Self.buffer * Self.buffer
        }
    }

    /// `sizes` の単位を順に返す窓。返し終えるたびに一つ投入する。
    private static func window(_ sizes: [Int], workers: Int, consumerTakesFirst: Bool = false) -> [Int] {
        var boundaries = [Int](repeating: 0, count: min(workers, sizes.count) - (consumerTakesFirst ? 1 : 0)), end = 0
        for index in 0..<max(0, sizes.count - workers) {
            end += sizes[index]
            boundaries.append(end)
        }
        return boundaries
    }

    // MARK: - 実行

    /// 読みかけの decoder。手放すと decoder を放棄する。
    final class Run {
        /// 返した byte 数と、葉を投入するたびに書き留めたその値。
        private final class Trace: Sendable {
            let returned = Mutex(0), offsets = Mutex<[Int]>([])
            func submitted() {
                let position = returned.withLock { $0 }
                offsets.withLock { $0.append(position) }
            }
        }
        private let decoder: any Decompressor
        private let trace = Trace()
        private(set) var output = Data()
        var submissions: [Int] { trace.offsets.withLock { $0 } }

        fileprivate init(_ make: () throws -> any Decompressor) throws {
            let trace = trace
            decoder = try LeafDecodePool.$testingSubmission.withValue({ trace.submitted() }, operation: make)
        }

        fileprivate func read(_ count: Int) throws -> Int {
            var bytes = [UInt8](repeating: 0, count: count)
            let trace = trace
            let read = try LeafDecodePool.$testingSubmission.withValue({ trace.submitted() }) {
                try bytes.withUnsafeMutableBytes { try decoder.read(into: $0) }
            }
            output.append(contentsOf: bytes.prefix(read))
            trace.returned.withLock { $0 = output.count }
            return read
        }

        func finish() throws {
            while try read(ParallelDecodeReservationSubject.buffer) > 0 {}
            guard decoder.isFinished else { throw DrainError.noProgress }
        }
    }

    /// decoder を作り、最初の 1 byte を読む。WIM は最初の read で並列にする。
    func start(diagnostics: LeafDecodeDiagnostics? = nil, damaged: Bool = false) throws -> Run {
        let source = damaged ? damagedInput.map { FaultSource($0) } ?? FaultSource(self.source.data) : self.source
        let run = try Run { try make(source, diagnostics) }
        guard try run.read(1) == 1 else { throw DrainError.noProgress }
        if damaged, damagedInput == nil { source.fail() }
        return run
    }

    /// `fail()` の後は、終わりの近くを読めない入力。
    private final class FaultSource: ByteSource {
        let data: Data
        private let base: DataByteSource, failing = Mutex(false)
        init(_ data: Data) { self.data = data; base = DataByteSource(data) }
        var length: UInt64 { base.length }
        func fail() { failing.withLock { $0 = true } }
        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            if offset + UInt64(buffer.count) + 256 > length, failing.withLock({ $0 }) { throw KaitoError.io(5) }
            return try base.read(into: buffer, at: offset)
        }
    }
}

// MARK: - 形式

extension ParallelDecodeReservationSubject {
    private static let unitSize = 100_000

    static let sevenZipFixture = SevenZipParallelTestSupport.raw(sizes: Array(repeating: unitSize, count: 6))
    /// 出力、終端検査の 1 byte、64 KiB の辞書、1 MiB の作業領域。
    static let sevenZipUnit = unitSize + 1 + (64 << 10) + (1 << 20)

    /// 先頭の単位は consumer が復号する。
    static func sevenZip() throws -> Self {
        let fixture = sevenZipFixture
        return Self(name: "7z", expected: fixture.output, source: FaultSource(fixture.packed),
                    boundForWorkers: { ($0 + 1) * sevenZipUnit }, reachesBound: true,
                    boundaries: { window(fixture.payloads.map(\.count), workers: $0, consumerTakesFirst: true) },
                    readsAcrossUnits: true) { source, diagnostics in
            try fixture.factory(workers: workers, diagnostics: diagnostics, source: source).makeDecoder()
        }
    }

    /// 一つの block が一つの job になる。job の出力と圧縮側を、worker の数と予備の二つ分だけ持つ。
    static func xz() throws -> Self {
        let size = 64 << 10, body = ParallelXZTestSupport.random(6 * size)
        let packed = try CompressedTarFramingTestSupport.xz(body, chunkSize: size).data
        let blocks = try XCTUnwrap(ParallelXZTestSupport.layout(packed).streams.first).blocks
        let job = try XCTUnwrap(blocks.map { Int($0.outputSize) + $0.compressedRange.count }.max())
        return Self(name: "xz", expected: body, source: FaultSource(packed), boundForWorkers: { ($0 + 2) * job },
                    boundaries: { window(blocks.map { Int($0.outputSize) }, workers: $0) }) { source, diagnostics in
            try ParallelXZDecompressor(source: source, limits: ReadLimits(), workers: workers,
                                       targetJobOutput: size, diagnostics: diagnostics)
        }
    }

    /// 一つの stream が一つの run になる。走査は 8 MiB の窓四つ分と 1 MiB の読み込み領域、run は圧縮側 8 MiB と展開側 16 MiB まで。
    static func bzip2() throws -> Self {
        let size = 60_000, body = ParallelXZTestSupport.random(6 * size)
        let encoded = try CompressedTarFramingTestSupport.bzip2(body, level: 1, chunkSize: size)
        var damaged = encoded.data
        damaged[encoded.chunks[3].compressed.lowerBound + 1_000] ^= 0xff
        let scanner = 4 * (8 << 20) + (1 << 20) + Bzip2StreamLayout.headerLength
        return Self(name: "bzip2", expected: body, source: FaultSource(encoded.data), damagedInput: damaged,
                    boundForWorkers: { scanner + $0 * (24 << 20) },
                    boundaries: { window(encoded.chunks.map(\.image.count), workers: $0) }) { source, diagnostics in
            try ParallelBzip2Decompressor(source: source, workers: workers, diagnostics: diagnostics)
        }
    }

    /// 64 KiB の格納 block を四つずつまとめる。block ごとに出力・終端検査の 1 byte・圧縮側・展開用の領域を持ち、まとめた単位も
    /// 1 byte 足す。圧縮側の全体は、読み終えるまで単位の列が持つ。
    static func lz4() -> Self {
        let block = 64 << 10, blocks = 24, body = ParallelXZTestSupport.random(blocks * block)
        let descriptor: [UInt8] = [0x64, 0x40] // version 1、独立した block、中身の checksum、最大 64 KiB
        var packed = Data(UInt32(LZ4FrameDecompressor.magic).littleEndianBytes + descriptor)
        packed.append(UInt8(truncatingIfNeeded: XXH32.digest(descriptor) >> 8))
        for start in stride(from: 0, to: body.count, by: block) {
            packed.append(contentsOf: (UInt32(block) | 0x8000_0000).littleEndianBytes)
            packed.append(body[start..<(start + block)])
        }
        packed.append(contentsOf: UInt32(0).littleEndianBytes + XXH32.digest([UInt8](body)).littleEndianBytes)
        var damaged = packed
        damaged[damaged.count - 1] ^= 1
        let unit = 4 * (3 * block + 1) + 1, input = packed.count
        return Self(name: "lz4", expected: body, source: FaultSource(packed), damagedInput: damaged,
                    boundForWorkers: { ($0 + 1) * unit + input }, uncounted: input, reachesBound: true,
                    boundaries: { window(Array(repeating: 4 * block, count: blocks / 4), workers: $0) }) { source, diagnostics in
            try LZ4FrameDecompressor.parallel(source: source, limits: ReadLimits(), workers: workers, diagnostics: diagnostics)
        }
    }

    /// 32 KiB の chunk を八つずつまとめる。単位は出力・終端検査の 1 byte・一番大きい圧縮 chunk・復号器の出力の配列を持つ。
    /// 単位の列は、要素一つごとに closure の context の 64 byte を加えて数える。
    static func wim() throws -> Self {
        let chunkSize = 32 << 10, chunks = 48
        let plain = Data((0..<chunkSize).map { $0 % 4 == 0 ? UInt8(truncatingIfNeeded: $0 / 4 &* 31) : 0 })
        let packed = WIMImageBuilder.xpressLiterals(plain), body = Data((0..<chunks).flatMap { _ in plain })
        var builder = WIMImageBuilder(compression: .xpress, chunkSize: chunkSize)
        let index = builder.add(WIMImageBuilder.Resource(chunks: Array(repeating: packed, count: chunks), plain: body))
        builder.file("resource.bin", resource: index)
        let archive = builder.build(), bytes = [UInt8](archive)
        let header = try WIMHeader(Array(bytes.prefix(WIMHeader.size)))
        let resource = WIMLookupEntry(bytes, Int(header.lookupTable.offset)).header
        // 40 番目の chunk の符号長の表を 0 にする。
        let target = Int(resource.offset) + (chunks - 1) * 4 + 40 * packed.count
        var damaged = archive
        damaged.replaceSubrange(target..<(target + 256), with: Data(count: 256))
        let unit = 8 * chunkSize + 1 + packed.count + chunkSize
        let list = (chunks / 8 + 1) * (MemoryLayout<ParallelIndependentDecompressor.Unit>.stride + 64)
        return Self(name: "wim", expected: body, source: FaultSource(archive), damagedInput: damaged,
                    boundForWorkers: { ($0 + 1) * unit + list }, uncounted: list, reachesBound: true,
                    boundaries: { window(Array(repeating: 8 * chunkSize, count: chunks / 8), workers: $0) }) { source, diagnostics in
            try WIMResourceDecompressor(source: source, resource: resource, chunkSize: header.chunkSize, compression: .xpress,
                                        limits: ReadLimits(), workers: workers, diagnostics: diagnostics)
        }
    }

    /// 表を持つ block を worker 一つにつき八つまで集め、consumer も復号に加わる。窓と入力のほかに、token と worker の表に 32 MiB まで使う。
    static func rar5() -> Self {
        let window = 128 << 10, count = 65_536, blocks = 30
        let literals = (0..<count).map { UInt8(truncatingIfNeeded: ($0 &* 7) >> 3 & 1) }
        // 4 bit ずつ 20 個の符号長の符号は 0 と 1 に、続く 430 個の符号長は 65 と 66 に 1 bit ずつ割り当てる。
        let tableBits = 20 * 4 + 430, ones: Set = [3, 7, 80 + 65, 80 + 66]
        let bitCount = tableBits + count
        var payload = [UInt8](repeating: 0, count: (bitCount + 7) / 8)
        for bit in 0..<bitCount {
            let isSet = bit < tableBits ? ones.contains(bit) : literals[bit - tableBits] == 1
            if isSet { payload[bit / 8] |= 0x80 >> UInt8(bit % 8) }
        }
        func block(isLast: Bool) -> Data {
            let size = UInt16(payload.count).littleEndianBytes
            // 最後の byte の bit 数、2 byte の大きさ、表の有無、最後の block。
            var flags = UInt8((bitCount - 1) % 8) | 1 << 3 | 0x80
            if isLast { flags |= 0x40 }
            return Data([flags, 0x5a ^ flags ^ size[0] ^ size[1]] + size + payload)
        }
        let middle = block(isLast: false)
        let packed = Data((0..<(blocks - 1)).flatMap { _ in middle }) + block(isLast: true)
        var damaged = packed
        damaged[27 * middle.count + 4 + 20] ^= 0xff
        let resident = window + packed.count + 16
        return Self(name: "rar5", expected: Data((0..<blocks).flatMap { _ in literals.map { 65 + $0 } }),
                    source: FaultSource(packed), damagedInput: damaged, boundForWorkers: { _ in resident + (32 << 20) },
                    memoryDecidesWorkers: false, checksCancellation: false,
                    boundaries: { workers in
                        [0, 8 * workers * count].flatMap { Array(repeating: $0, count: workers - 1) }
                    }, readsAcrossUnits: true) { source, diagnostics in
            try RAR5Decoder(source: source, offset: 0, compressedSize: source.length, expectedSize: UInt64(blocks * count),
                            dictionarySize: UInt64(window), limits: ReadLimits(), decodeThreads: workers, diagnostics: diagnostics)
        }
    }

    /// 一つの raw block からなる frame。単位は出力・終端検査の 1 byte・保持する窓の四倍・1 MiB の作業領域を持つ。
    static func zstd() throws -> Self {
        let bodies = Self.bodies()
        let packed = bodies.reduce(into: Data()) { packed, body in
            packed.append(contentsOf: UInt32(ZstdFrameHeader.magic).littleEndianBytes + [0xa0] + UInt32(body.count).littleEndianBytes)
            packed.append(contentsOf: UInt32(body.count << 3 | 1).littleEndianBytes.prefix(3))
            packed.append(body)
        }
        let frames = try XCTUnwrap(ZstdFrameIndex(source: DataByteSource(packed), limits: ReadLimits()).frames)
        let unit = try XCTUnwrap(frames.map { Int($0.contentSize) + 1 + 4 * Int($0.retainedWindowSize) + (1 << 20) }.max())
        return Self(name: "zstd", expected: Data(bodies.joined()), source: FaultSource(packed),
                    boundForWorkers: { ($0 + 1) * unit }, reachesBound: true,
                    boundaries: { window(bodies.map(\.count), workers: $0) }) { source, diagnostics in
            guard let diagnostics else { return try ZstdDecompressor.parallel(source: source, limits: ReadLimits(), workers: workers) }
            let units = try XCTUnwrap(ZstdDecompressor.parallelUnits(source: source, limits: ReadLimits()))
            return try XCTUnwrap(ParallelIndependentDecompressor(units: units, limits: ReadLimits(), workers: workers, diagnostics: diagnostics))
        }
    }

    /// 単位は出力・終端検査の 1 byte・辞書・1 MiB の作業領域を持つ。decoder は観測先を受け取らない。
    static func lzip() throws -> Self {
        let member = try TestFixtures.base64("lzip/text.lz"), packed = Data((0..<6).flatMap { _ in member })
        let members = try LzipMemberIndex(source: DataByteSource(packed), limits: ReadLimits()).members
        let unit = try XCTUnwrap(members.map { Int($0.dataSize + 1 + min($0.dictionarySize, max(1, $0.dataSize))) + (1 << 20) }.max())
        return Self(name: "lzip", expected: try drain(LzipDecompressor(source: DataByteSource(packed), limits: ReadLimits())),
                    source: FaultSource(packed), boundForWorkers: { ($0 + 1) * unit }, reportsHeldBytes: false,
                    boundaries: { window(members.map { Int($0.dataSize) }, workers: $0) }) { source, _ in
            try LzipDecompressor.parallel(source: source, limits: ReadLimits(), workers: workers)
        }
    }

    /// 格納した chunk。単位の作業領域は PbzxChunkIndex が決める。
    static func pbzx() throws -> Self {
        let bodies = Self.bodies()
        func big(_ value: Int) -> Data { Data(UInt64(value).littleEndianBytes.reversed()) }
        let packed = bodies.reduce(into: Data("pbzx".utf8) + big(1 << 20)) { $0 += big($1.count) + big($1.count) + $1 }
        let units = try PbzxDecompressor.parallelUnits(source: DataByteSource(packed), limits: ReadLimits())
        let unit = try XCTUnwrap(units.map(\.heldBytes).max())
        return Self(name: "pbzx", expected: Data(bodies.joined()), source: FaultSource(packed),
                    boundForWorkers: { ($0 + 1) * unit }, reachesBound: true,
                    boundaries: { window(bodies.map(\.count), workers: $0) }) { source, diagnostics in
            guard let diagnostics else { return try PbzxDecompressor.parallel(source: source, limits: ReadLimits(), workers: workers) }
            let units = try PbzxDecompressor.parallelUnits(source: source, limits: ReadLimits())
            return try XCTUnwrap(ParallelIndependentDecompressor(units: units, limits: ReadLimits(), workers: workers, diagnostics: diagnostics))
        }
    }

    private static func bodies() -> [Data] {
        (0..<6).map { id in Data((0..<unitSize).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ id) }) }
    }
}
