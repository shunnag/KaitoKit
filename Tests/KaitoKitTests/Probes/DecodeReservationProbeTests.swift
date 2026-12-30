import Darwin
import Foundation
@testable import KaitoKit
import Synchronization
import XCTest

/// 一つの予算を分け合う並列 decoder の時間・CPU 時間・memory を `KAITOKIT-PROBE` 行で出す。
///
/// KAITOKIT_DECODE_RESERVATION_PROBE=1 で動く（無ければ skip）。書庫は 8 MiB の文章を 12 回並べた 96 MiB から外の道具で作り、
/// 道具の無い形式は飛ばす。KAITOKIT_DECODE_RESERVATION_PROBE_KINDS は形式、_MODES は次の測り方を選ぶ（どちらもコンマ区切り）。
/// _ROUNDS=0 なら時間を測らず、memory だけを出す。
/// 形式の `lz4-short` は 24 MiB の LZ4。`partial` の予算が小さいと、全体を読んで単位に分けた後で直列に戻る。
/// - `lone`: 一つの reader が全部を読む
/// - `pair`: 二つの reader が同時に全部を読む
/// - `parked`: 一つ目の reader が 1 MiB だけ読んで待つ間に、二つ目が全部を読む
/// - `partial`: 予算の大きさ（_CAPACITIES の MiB）を変えて一つの reader が読む。`serial` は decodeThreads 1。memory は測らない
///
/// `submissions` は測った reader が葉を投入した回数で、0 なら直列。`parked-mib` は待っている decoder が予算から持つ量。
/// `footprint-mib` は、条件ごとに新しい process で一度読み、2 ms ごとに調べた phys_footprint の増分の最大。
/// 予約の量を変える前の版でも同じ条件で測れるように、decoder の内部の値には触れない。
final class DecodeReservationProbeTests: XCTestCase {
    private static let megabyte = 1 << 20

    private struct Archive: Codable {
        let kind: String, path: String, size: Int, checksum: UInt32
    }

    private struct Condition: Codable {
        let name: String, archive: Archive, readers: Int, parks: Bool, capacity: Int, threads: Int?
    }

    private struct Sample: Codable {
        var milliseconds = 0.0, cpu = 0.0, footprint = 0.0, submissions = 0, parked = 0
    }

    private static let samplePrefix = "DECODE-RESERVATION-SAMPLE "

    private final class ReaderBox: @unchecked Sendable {
        let reader: ArchiveReader
        init(_ reader: ArchiveReader) { self.reader = reader }
    }

    private final class Counter: Sendable {
        private let value = Mutex(0)
        var count: Int { value.withLock { $0 } }
        func increment() { value.withLock { $0 += 1 } }
    }

    func testSharedBudget() throws {
        guard TestEnvironment.flag("KAITOKIT_DECODE_RESERVATION_PROBE") else {
            throw XCTSkip("set KAITOKIT_DECODE_RESERVATION_PROBE=1 to measure decoders on one budget; run in release")
        }
        func list(_ name: String) -> [String]? { TestEnvironment.path(name)?.split(separator: ",").map(String.init) }
        let kinds = list("KAITOKIT_DECODE_RESERVATION_PROBE_KINDS")
        let modes = list("KAITOKIT_DECODE_RESERVATION_PROBE_MODES") ?? ["lone", "pair", "parked", "partial"]
        let rounds = TestEnvironment.path("KAITOKIT_DECODE_RESERVATION_PROBE_ROUNDS").flatMap { Int($0) } ?? 7
        let capacities = list("KAITOKIT_DECODE_RESERVATION_PROBE_CAPACITIES")?.compactMap { Int($0) }
            ?? [8, 16, 24, 32, 48, 64, 96, 128, 192, 256, 384, 512]
        let full = Int(clamping: ProcessInfo.processInfo.physicalMemory / 2)
        let directory = try TestFixtures.makeTemporaryDirectory(label: "decode-reservation")
        defer { try? FileManager.default.removeItem(at: directory) }
        for archive in try archives(kinds, in: directory) {
            for mode in modes {
                func condition(_ name: String, _ capacity: Int, threads: Int? = nil) -> Condition {
                    Condition(name: name, archive: archive, readers: mode == "pair" ? 2 : 1, parks: mode == "parked", capacity: capacity, threads: threads)
                }
                var conditions = [condition("full", full)]
                if mode == "partial" {
                    conditions += [condition("serial", full, threads: 1)] + capacities.map { condition("\($0)", $0 * Self.megabyte) }
                }
                var samples = [[Sample]](repeating: [], count: conditions.count)
                // 最初の一回は中身も確かめ、暖機として捨てる。
                for condition in conditions where rounds > 0 { _ = try measure(condition, checksOutput: true) }
                for round in 0..<rounds {
                    for index in round % 2 == 0 ? Array(conditions.indices) : conditions.indices.reversed() {
                        samples[index].append(try measure(conditions[index]))
                    }
                }
                for (condition, samples) in zip(conditions, samples) {
                    var line = "KAITOKIT-PROBE\tdecode-reservation\t\(archive.kind)\t\(mode)\tbudget-mib\t\(condition.name)"
                    if let first = samples.first {
                        let times = samples.map(\.milliseconds).sorted(), cpu = samples.map(\.cpu).sorted()
                        line += String(format: "\tms\t%.2f\tmin\t%.2f\tmax\t%.2f\tcpu\t%.1f", times[times.count / 2], times[0], times[times.count - 1], cpu[cpu.count / 2])
                            + String(format: "\tparked-mib\t%.1f\tsubmissions\t%d", Double(first.parked) / Double(Self.megabyte), first.submissions)
                    }
                    if mode != "partial" { line += String(format: "\tfootprint-mib\t%.1f", try child(condition).footprint) }
                    print(line)
                }
            }
        }
    }

    /// 前の条件が残した heap の影響を受けないように、memory は新しい process で測る。
    func testFootprintChild() throws {
        guard let text = TestEnvironment.value("KAITOKIT_DECODE_RESERVATION_PROBE_CHILD") else {
            throw XCTSkip("run by testSharedBudget in a child process")
        }
        let sample = try measure(JSONDecoder().decode(Condition.self, from: Data(text.utf8)), checksOutput: true, measuresFootprint: true)
        print(Self.samplePrefix + String(decoding: try JSONEncoder().encode(sample), as: UTF8.self))
    }

    private func child(_ condition: Condition) throws -> Sample {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["xctest", "-XCTest", "KaitoKitTests.DecodeReservationProbeTests/testFootprintChild",
                             Bundle(for: DecodeReservationProbeTests.self).bundleURL.path]
        process.environment = TestEnvironment.childEnvironment(adding: [
            "KAITOKIT_DECODE_RESERVATION_PROBE_CHILD": String(decoding: try JSONEncoder().encode(condition), as: UTF8.self),
        ])
        let captured = try TestProcess.capture(process), text = captured.diagnostics
        XCTAssertTrue(captured.succeeded, text)
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix(Self.samplePrefix) }, text)
        return try JSONDecoder().decode(Sample.self, from: Data(line.dropFirst(Self.samplePrefix.count).utf8))
    }

    // MARK: - 計測

    private func measure(_ condition: Condition, checksOutput: Bool = false, measuresFootprint: Bool = false) throws -> Sample {
        let archive = condition.archive, budget = ParallelDecodeMemoryBudget(capacity: UInt64(condition.capacity)), counter = Counter()
        func reader() throws -> ReaderBox {
            try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                ReaderBox(try ArchiveReader.open(url: URL(fileURLWithPath: archive.path), options: ReaderOptions(decodeThreads: condition.threads)))
            }
        }
        var sample = Sample()
        let sampler = measuresFootprint ? FootprintSampler() : nil
        let readers = try (0..<condition.readers).map { _ in try reader() }
        let parkedReader = condition.parks ? try reader() : nil
        let parkedStream = try parkedReader.map { box in
            try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                let stream = try box.reader.stream(XCTUnwrap(box.reader.entries.first))
                XCTAssertGreaterThan(try Self.read(stream, upTo: Self.megabyte), 0)
                return stream
            }
        }
        settle()
        sample.parked = condition.capacity - budget.availableBytes
        let failures = Mutex<[String]>([]), cpu = Self.cpuMilliseconds(), start = ContinuousClock.now
        DispatchQueue.concurrentPerform(iterations: condition.readers) { index in
            do {
                try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                    try LeafDecodePool.$testingSubmission.withValue({ counter.increment() }) {
                        let reader = readers[index].reader, stream = try reader.stream(XCTUnwrap(reader.entries.first))
                        var checksum = CRC32()
                        let size = try Self.read(stream) { if checksOutput { checksum.update($0) } }
                        guard size == archive.size, !checksOutput || checksum.value == archive.checksum else {
                            throw ZipTestSupportError.fixture("\(archive.kind): unexpected output of \(size) bytes")
                        }
                    }
                }
            } catch { failures.withLock { $0.append(String(describing: error)) } }
        }
        let elapsed = start.duration(to: .now).components
        sample.milliseconds = Double(elapsed.seconds) * 1e3 + Double(elapsed.attoseconds) / 1e15
        sample.cpu = Self.cpuMilliseconds() - cpu
        sample.footprint = sampler?.finish() ?? 0
        sample.submissions = counter.count
        XCTAssertEqual(failures.withLock { $0 }, [])
        withExtendedLifetime(parkedStream) {}
        return sample
    }

    @discardableResult
    private static func read(_ stream: EntryStream, upTo limit: Int = .max, receive: (UnsafeRawBufferPointer) -> Void = { _ in }) throws -> Int {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 256 << 10, alignment: 16)
        defer { buffer.deallocate() }
        var total = 0
        while total < limit {
            let count = try stream.read(into: buffer)
            if count == 0 { break }
            receive(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
            total += count
        }
        return total
    }

    /// 待っている decoder が先の単位を復号し終え、前の回の後始末が済むまで待つ。
    private func settle() {
        for _ in 0..<250 {
            let before = Self.cpuMilliseconds()
            Thread.sleep(forTimeInterval: 0.02)
            if Self.cpuMilliseconds() - before < 1 { return }
        }
    }

    private static func cpuMilliseconds() -> Double {
        var usage = rusage()
        _ = getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1e3 + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e3
    }

    /// 作った時からの phys_footprint の増分の最大を、2 ms ごとに調べる。
    private final class FootprintSampler: Sendable {
        private let start = FootprintSampler.footprint(), peak = Mutex<UInt64>(0), stopped = Mutex(false)
        private let ended = DispatchSemaphore(value: 0)

        init() {
            Thread.detachNewThread { [self] in
                while !stopped.withLock({ $0 }) {
                    let now = Self.footprint()
                    peak.withLock { $0 = max($0, now) }
                    Thread.sleep(forTimeInterval: 0.002)
                }
                ended.signal()
            }
        }

        func finish() -> Double {
            stopped.withLock { $0 = true }
            ended.wait()
            return (Double(peak.withLock { $0 }) - Double(start)) / Double(1 << 20)
        }

        private static func footprint() -> UInt64 {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let status = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return status == KERN_SUCCESS ? info.phys_footprint : 0
        }
    }

    // MARK: - 書庫

    private static let repeats = 12

    private func archives(_ kinds: [String]?, in directory: URL) throws -> [Archive] {
        func archive(_ kind: String, _ data: Data, size: Int, checksum: UInt32) throws -> Archive {
            let url = directory.appendingPathComponent("archive-\(kind)")
            try data.write(to: url)
            return Archive(kind: kind, path: url.path, size: size, checksum: checksum)
        }
        let segment = Self.text(8 * Self.megabyte), halves = [segment.prefix(segment.count / 2), segment.suffix(segment.count / 2)]
        let payload = Data((0..<Self.repeats).flatMap { _ in segment }), short = payload.prefix(3 * segment.count)
        try payload.write(to: directory.appendingPathComponent("payload"))
        try short.write(to: directory.appendingPathComponent("short"))
        for (index, half) in halves.enumerated() { try Data(half).write(to: directory.appendingPathComponent("half-\(index)")) }

        /// 道具の標準出力か、作らせた file。
        func make(_ tool: ExternalTool, _ arguments: [String], output: String? = nil) throws -> Data? {
            guard let path = try tool.optionalPath() else { return nil }
            let result = try TestProcess.checkedRun(path, arguments: arguments, currentDirectory: directory)
            guard let output else { return result.standardOutput }
            return try Data(contentsOf: directory.appendingPathComponent(output))
        }
        func repeated(_ parts: [Data]) -> Data { Data((0..<Self.repeats).flatMap { _ in parts.joined() }) }
        func big(_ value: Int) -> Data { Data(UInt64(value).littleEndianBytes.reversed()) }
        let builders: [(kind: String, make: () throws -> Data?)] = [
            ("7z", { try make(.sevenZip, ["a", "-bd", "-m0=lzma2:d=1m:c=4m", "p.7z", "payload"], output: "p.7z") }),
            ("xz", { try make(.xz, ["-c", "-3", "--block-size=4MiB", "-T2", "payload"]) }),
            ("bzip2", { try make(.sevenZip, ["a", "-bd", "-tbzip2", "p.bz2", "payload"], output: "p.bz2") }),
            ("lz4", { try make(.lz4, ["-q", "-c", "-B7", "-BI", "payload"]) }),
            ("lz4-short", { try make(.lz4, ["-q", "-c", "-B7", "-BI", "short"]) }),
            ("rar5", { try make(.rar, ["a", "-ma5", "-idq", "-m3", "-md4m", "p.rar", "payload"], output: "p.rar") }),
            ("zstd", {
                let frames = try halves.indices.compactMap { try make(.zstd, ["-q", "-c", "half-\($0)"]) }
                return frames.isEmpty ? nil : repeated(frames)
            }),
            ("pbzx", {
                let chunks = try halves.indices.compactMap { index in
                    try make(.xz, ["-c", "-3", "half-\(index)"]).map { big(halves[index].count) + big($0.count) + $0 }
                }
                return chunks.isEmpty ? nil : Data("pbzx".utf8) + big(halves[0].count) + repeated(chunks)
            }),
        ]
        var result: [Archive] = []
        for (kind, make) in builders where kinds?.contains(kind) != false {
            guard let data = try make() else {
                print("KAITOKIT-PROBE\tdecode-reservation\t\(kind)\tskipped: the tool is unavailable")
                continue
            }
            let body = kind == "lz4-short" ? short : payload
            result.append(try archive(kind, data, size: body.count, checksum: CRC32.checksum(body)))
        }
        if kinds?.contains("wim") != false {
            let (data, body) = Self.wim()
            result.append(try archive("wim", data, size: body.count, checksum: CRC32.checksum(body)))
        }
        return result
    }

    /// 0 の多い 32 KiB の chunk を並べた、96 MiB の XPRESS の resource。
    private static func wim() -> (archive: Data, body: Data) {
        let plain = Data(text(32 << 10).enumerated().map { $0.offset % 4 == 0 ? $0.element : 0 })
        let count = 96 * megabyte / plain.count, body = Data((0..<count).flatMap { _ in plain })
        var builder = WIMImageBuilder(compression: .xpress, chunkSize: plain.count)
        let resource = builder.add(WIMImageBuilder.Resource(chunks: Array(repeating: WIMImageBuilder.xpressLiterals(plain), count: count), plain: body))
        builder.file("payload", resource: resource)
        return (builder.build(), body)
    }

    /// 4,096 語から決まった乱数で選んだ文章。
    private static func text(_ count: Int) -> Data {
        var state: UInt64 = 0x9e37_79b9_7f4a_7c15
        func next(_ bound: UInt64) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % bound)
        }
        let words = (0..<4_096).map { _ in (0..<(2 + next(9))).map { _ in UInt8(97 + next(26)) } }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(count + 16)
        while bytes.count < count {
            bytes += words[next(64) * next(65)]
            bytes.append(next(12) == 0 ? 10 : 32)
        }
        return Data(bytes.prefix(count))
    }
}
