import CryptoKit
import Darwin
import Foundation
@testable import KaitoKit
import Synchronization
import XCTest

/// 圧縮 WIM resource の読み出しが、decodeThreads と read の大きさのどの組でも、直列と同じ byte・同じ回数の read・同じ誤りになること。
/// chunk は Tests/Fixtures/wim の書庫から取り出して並べ直すので、7-Zip が検証した符号だけを使う。
/// KAITOKIT_WIM_RESOURCE_PROBE=1 で、大きい resource と小さい file の列の読み出しの時間と確保の回数を `KAITOKIT-PROBE` 行で出す。
/// KAITOKIT_WIM_RESOURCE_PROBE_DIR=<dir> は、同じ書庫を外の道具で測るために書き出す（どちらも無ければ skip）。
/// KAITOKIT_WIM_READERS_PROBE=1 で、予算を分け合う複数の reader が書庫を読む時間と、葉を待った回数を出す。
final class WIMParallelResourceTests: XCTestCase {
    private typealias Chunk = (packed: Data, plain: Data)

    /// 一つの圧縮 resource。`plain` は壊す前の中身。
    private struct Resource {
        let name: String
        let compression: WIMCompression
        let chunkSize: Int
        var chunks: [Data]
        var plain: Data

        init(_ name: String, _ compression: WIMCompression, chunkSize: Int, _ chunks: [Chunk]) {
            self.name = name; self.compression = compression; self.chunkSize = chunkSize
            self.chunks = chunks.map(\.packed)
            plain = Data(chunks.map(\.plain).joined())
        }

        /// chunk 表を差し替えられる書庫。`table` は chunk の開始位置（最初の chunk を除く）を受け取って書き換える。
        func archive(table edit: (inout [UInt32]) -> Void = { _ in }) -> Data {
            var builder = WIMImageBuilder(compression: compression, chunkSize: chunkSize)
            let resource = builder.add(WIMImageBuilder.Resource(chunks: chunks, plain: plain, table: edit))
            builder.file("resource.bin", resource: resource)
            return builder.build()
        }
    }

    /// 読み終わりか最初の誤りまでの記録。
    private struct Outcome: Equatable {
        var bytes = Data()
        var counts: [Int] = []
        var error: String?
    }

    /// `failing` に触れる読み出しを誤りにする入力。open の後に範囲を決める。
    private final class FaultSource: ByteSource {
        private let base: DataByteSource
        let failing = Mutex<Range<UInt64>?>(nil)
        init(_ data: Data) { base = DataByteSource(data) }
        var length: UInt64 { base.length }
        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            if let range = failing.withLock({ $0 }), range.overlaps(offset..<(offset + UInt64(buffer.count))) { throw KaitoError.io(5) }
            return try base.read(into: buffer, at: offset)
        }
    }

    // MARK: - 部品

    /// fixture の file の chunk。最後の一つ以外は展開後が chunk size ちょうど。
    private static func fixtureChunks(_ file: String, in fixture: String) throws -> [Chunk] {
        let data = try TestFixtures.base64("wim/\(fixture)")
        let reader = try ArchiveReader.open(data: data, options: ReaderOptions(decodeThreads: 1))
        let entry = try XCTUnwrap(reader.entries.first { $0.name == file })
        let plain = try reader.read(entry), bytes = [UInt8](data)
        let header = try WIMHeader(Array(bytes.prefix(WIMHeader.size)))
        let lookups = stride(from: Int(header.lookupTable.offset), to: Int(header.lookupTable.offset + header.lookupTable.packedSize),
                             by: WIMLookupEntry.size).map { WIMLookupEntry(bytes, $0) }
        let digest = Array(Insecure.SHA1.hash(data: plain))
        let resource = try XCTUnwrap(lookups.first { $0.hash == digest }).header
        let size = Int(header.chunkSize), count = (plain.count + size - 1) / size
        let base = Int(resource.offset) + (count - 1) * 4
        var starts = [0]
        for index in 0..<(count - 1) { starts.append(Int(WIMBytes.u32(bytes, Int(resource.offset) + index * 4))) }
        starts.append(Int(resource.packedSize) - (count - 1) * 4)
        return (0..<count).map { index in
            (packed: Data(bytes[(base + starts[index])..<(base + starts[index + 1])]),
             plain: Data(plain[(index * size)..<min(plain.count, (index + 1) * size)]))
        }
    }

    private static func noise(_ count: Int) -> Data {
        var random = ZipDeterministicRandom(state: 0x5749_4D00 + UInt64(count))
        return Data((0..<count).map { _ in UInt8(random.next(256)) })
    }

    /// 四つに三つが 0 の乱数。
    private static func sparseNoise(_ count: Int) -> Data {
        Data(noise(count).enumerated().map { $0.offset % 4 == 0 ? $0.element : 0 })
    }

    /// `full` を順に繰り返して `count - 1` 個並べ、短い `last` で終える。
    private static func cycle(_ full: [Chunk], count: Int, last: Chunk) -> [Chunk] {
        (0..<(count - 1)).map { full[$0 % full.count] } + [last]
    }

    private static func lzx(count: Int) throws -> Resource {
        var full: [Chunk] = [], last: Chunk?
        for fixture in ["lzx.wim", "lzx-raw.wim"] {
            for file in ["text.txt", "e8.bin", "mixed.bin"] {
                let chunks = try fixtureChunks(file, in: fixture)
                full.append(chunks[0])
                last = last ?? chunks[1]
            }
        }
        let stored = noise(32_768)
        full.append((packed: stored, plain: stored))
        return Resource("lzx", .lzx, chunkSize: 32_768, cycle(full, count: count, last: try XCTUnwrap(last)))
    }

    /// `expanding` は、格納した大きさが chunk size を越える chunk を混ぜる。KaitoKit は展開するが、7-Zip は受け付けない。
    private static func xpress(count: Int, expanding: Bool = false) throws -> Resource {
        var full = try ["text.txt", "e8.bin", "mixed.bin"].map { try fixtureChunks($0, in: "xpress.wim")[0] }
        let stored = noise(32_768)
        full.append((packed: stored, plain: stored))
        let literals = expanding ? stored : sparseNoise(32_768)
        full.append((packed: WIMImageBuilder.xpressLiterals(literals), plain: literals))
        return Resource("xpress", .xpress, chunkSize: 32_768,
                        cycle(full, count: count, last: try fixtureChunks("text.txt", in: "xpress.wim")[1]))
    }

    private static func xpress4K(count: Int) throws -> Resource {
        let chunks = try fixtureChunks("chunk-large.bin", in: "xpress-4k.wim")
        let tail = noise(777)
        return Resource("xpress-4k", .xpress, chunkSize: 4_096,
                        cycle(Array(chunks.dropLast()), count: count, last: (packed: WIMImageBuilder.xpressLiterals(tail), plain: tail)))
    }

    private static func xpress64K(count: Int) throws -> Resource {
        let chunks = try fixtureChunks("chunk-large.bin", in: "xpress-64k.wim")
        let stored = noise(65_536)
        return Resource("xpress-64k", .xpress, chunkSize: 65_536,
                        cycle([chunks[0], (packed: stored, plain: stored)], count: count, last: chunks[1]))
    }

    private static func resources() throws -> [Resource] {
        [try lzx(count: 24), try xpress(count: 24, expanding: true), try xpress4K(count: 150), try xpress64K(count: 18)]
    }

    // MARK: - 比較

    private func outcome(_ source: any ByteSource, threads: Int, buffer: Int, memory: UInt64? = nil,
                         arming: () -> Void = {}) throws -> Outcome {
        let limits = ReadLimits(parallelDecodeMemory: memory)
        let reader = try ArchiveReader.open(source: source, options: ReaderOptions(limits: limits, decodeThreads: threads))
        let stream = try reader.stream(reader.entries[0])
        arming()
        var outcome = Outcome(), bytes = [UInt8](repeating: 0, count: buffer)
        do {
            while true {
                let count = try bytes.withUnsafeMutableBytes { try stream.read(into: $0) }
                if count == 0 { break }
                outcome.counts.append(count)
                outcome.bytes.append(contentsOf: bytes.prefix(count))
            }
        } catch { outcome.error = String(describing: error) }
        return outcome
    }

    /// 直列の結果を返し、並列の指定がどれも同じ結果になることを確かめる。
    @discardableResult
    private func assertSameAtEveryThreadCount(_ archive: Data, buffers: [Int], failing: Range<UInt64>? = nil, _ label: String,
                                              file: StaticString = #filePath, line: UInt = #line) throws -> Outcome {
        var last = Outcome()
        for buffer in buffers {
            func run(_ threads: Int) throws -> Outcome {
                let source = FaultSource(archive)
                return try outcome(source, threads: threads, buffer: buffer) { source.failing.withLock { $0 = failing } }
            }
            let serial = try run(1)
            for threads in [2, 8] {
                let parallel = try run(threads)
                let name = "\(label) threads=\(threads) buffer=\(buffer)"
                XCTAssertEqual(parallel.error, serial.error, name, file: file, line: line)
                XCTAssertEqual(parallel.counts, serial.counts, name, file: file, line: line)
                XCTAssertTrue(parallel.bytes == serial.bytes, name, file: file, line: line)
            }
            last = serial
        }
        return last
    }

    func testEveryThreadCountMatchesTheSerialDecoder() throws {
        for resource in try Self.resources() {
            let outcome = try assertSameAtEveryThreadCount(
                resource.archive(), buffers: [997, resource.chunkSize - 1, resource.chunkSize, 1 << 20], resource.name)
            XCTAssertNil(outcome.error, resource.name)
            XCTAssertTrue(outcome.bytes == resource.plain, resource.name)
            // 一回の read は chunk の境界を越えない。
            XCTAssertEqual(outcome.counts, stride(from: 0, to: resource.plain.count, by: resource.chunkSize).map {
                min(resource.chunkSize, resource.plain.count - $0)
            }, resource.name)
        }
        let small = try Self.xpress4K(count: 20)
        XCTAssertTrue(try assertSameAtEveryThreadCount(small.archive(), buffers: [1], "1 byte").bytes == small.plain)
    }

    /// 壊れた chunk の手前までの byte と、その chunk の誤りは、直列と同じ。
    func testDamagedChunksReportTheSamePrefixAndError() throws {
        for resource in try Self.resources() {
            let middle = resource.chunks.count / 2, last = resource.chunks.count - 1
            // 復号できない chunk。先頭の 256 byte（XPRESS の符号長の表、LZX の最初の block header）を 0 にする。
            let compressed = (0..<resource.chunks.count).filter { resource.chunks[$0].count % resource.chunkSize != 0 }
            let target = try XCTUnwrap(compressed.first { $0 >= middle })
            for index in [try XCTUnwrap(compressed.first), target, last] {
                var damaged = resource
                let count = min(256, damaged.chunks[index].count)
                damaged.chunks[index].replaceSubrange(0..<count, with: Data(count: count))
                let outcome = try assertSameAtEveryThreadCount(damaged.archive(), buffers: [997, 1 << 20], "\(resource.name) zeroed \(index)")
                XCTAssertTrue(outcome.bytes == resource.plain.prefix(index * resource.chunkSize), resource.name)
                XCTAssertTrue(outcome.error?.hasPrefix("Malformed archive") == true, "\(resource.name) \(outcome.error ?? "")")
            }
            // 途中の 1 bit と、欠けた chunk。どの誤りになるかは中身による。
            for position in [0.3, 0.6, 0.95] {
                var damaged = resource
                damaged.chunks[target][damaged.chunks[target].startIndex + Int(Double(damaged.chunks[target].count) * position)] ^= 0x10
                XCTAssertNotNil(try assertSameAtEveryThreadCount(damaged.archive(), buffers: [1 << 20], "\(resource.name) bit \(position)").error)
            }
            var cut = resource
            cut.chunks[target] = cut.chunks[target].prefix(cut.chunks[target].count / 2)
            XCTAssertNotNil(try assertSameAtEveryThreadCount(cut.archive(), buffers: [1 << 20], "\(resource.name) cut").error)
            // 大きすぎる chunk は本文を読む前に拒む。
            var large = resource
            large.chunks[target] = Data(count: resource.chunkSize + 65_536 + 1)
            let outcome = try assertSameAtEveryThreadCount(large.archive(), buffers: [1 << 20], "\(resource.name) large")
            XCTAssertEqual(outcome.error, String(describing: KaitoError.malformed("wim compressed chunk too large")))
            XCTAssertTrue(outcome.bytes == resource.plain.prefix(target * resource.chunkSize), resource.name)
            // 二つ壊れていれば先の誤り。
            var both = large
            both.chunks[target] = Data(count: 256)
            both.chunks[target + 1] = large.chunks[target]
            XCTAssertNotEqual(try assertSameAtEveryThreadCount(both.archive(), buffers: [1 << 20], "\(resource.name) both").error, outcome.error)
        }
    }

    /// SHA-1 の不一致は最後の read で分かる。それまでに返す byte は chunk の大きさで決まる。
    func testDigestMismatchIsReportedByTheLastRead() throws {
        for resource in try Self.resources() {
            var damaged = resource
            damaged.plain[damaged.plain.startIndex + 5] ^= 1
            let outcome = try assertSameAtEveryThreadCount(damaged.archive(), buffers: [1_009, 1 << 20], resource.name)
            XCTAssertEqual(outcome.error, String(describing: KaitoError.checksumMismatch(entry: 0)), resource.name)
            XCTAssertTrue(outcome.bytes == resource.plain.prefix((resource.chunks.count - 1) * resource.chunkSize), resource.name)
        }
    }

    /// chunk 表の誤りは stream を作る時でなく最初の read で、何も返さずに出る。
    func testChunkTableErrorsAppearOnTheFirstRead() throws {
        let offset = String(describing: KaitoError.malformed("wim chunk table offset"))
        for resource in try Self.resources() {
            let middle = resource.chunks.count / 2
            let edits: [(name: String, edit: (inout [UInt32]) -> Void)] = [
                ("decreasing", { $0[middle] = $0[middle - 1] - 1 }), ("beyond", { $0[middle] = .max }),
            ]
            for (name, edit) in edits {
                let outcome = try assertSameAtEveryThreadCount(resource.archive(table: edit), buffers: [1 << 20], "\(resource.name) \(name)")
                XCTAssertEqual(outcome, Outcome(error: offset), resource.name)
            }
        }
    }

    /// 入力の読み出しの誤りも、その chunk の順番が来てから出る。chunk 表が読めなければ何も返さない。
    func testSourceErrorsKeepTheirPosition() throws {
        for resource in try Self.resources() {
            let archive = resource.archive(), middle = resource.chunks.count / 2
            let table = UInt64(WIMHeader.size), body = table + UInt64(resource.chunks.count - 1) * 4
            let start = body + UInt64(resource.chunks[..<middle].reduce(0) { $0 + $1.count })
            let chunk = try assertSameAtEveryThreadCount(archive, buffers: [997, 1 << 20], failing: (start + 1)..<(start + 2), "\(resource.name) chunk")
            XCTAssertEqual(chunk.error, String(describing: KaitoError.io(5)))
            XCTAssertTrue(chunk.bytes == resource.plain.prefix(middle * resource.chunkSize))
            let header = try assertSameAtEveryThreadCount(archive, buffers: [1 << 20], failing: table..<(table + 1), "\(resource.name) table")
            XCTAssertEqual(header, Outcome(error: String(describing: KaitoError.io(5))))
        }
    }

    // MARK: - 葉の使い方

    /// `body` の間に投入した葉の数。
    private func leaves(_ body: () throws -> Void) rethrows -> Int {
        let count = Mutex(0)
        try LeafDecodePool.$testingSubmission.withValue({ count.withLock { $0 += 1 } }, operation: body)
        return count.withLock { $0 }
    }

    /// decodeThreads が 2 以上で、大きい resource で、予算が足りる時だけ葉を使う。reopen で変えた値も効く。
    func testOnlyLargeResourcesUseLeaves() throws {
        for (resource, small) in zip(try Self.resources(), [try Self.lzx(count: 15), try Self.xpress(count: 15),
                                                            try Self.xpress4K(count: 15), try Self.xpress64K(count: 15)]) {
            func leaves(_ resource: Resource, threads: Int, reopenedTo reopened: Int? = nil, memory: UInt64 = 64 << 20) throws -> Int {
                var options = ReaderOptions(limits: ReadLimits(parallelDecodeMemory: memory), decodeThreads: threads)
                var reader = try ArchiveReader.open(data: resource.archive(), options: options)
                if let reopened {
                    options.decodeThreads = reopened
                    reader = try reader.reopen(options: options)
                }
                return try self.leaves { XCTAssertTrue(try reader.read(reader.entries[0]) == resource.plain, resource.name) }
            }
            XCTAssertEqual(try leaves(resource, threads: 1), 0, resource.name)
            XCTAssertGreaterThan(try leaves(resource, threads: 8), 1, resource.name)
            XCTAssertEqual(try leaves(resource, threads: 8, reopenedTo: 1), 0, resource.name)
            XCTAssertGreaterThan(try leaves(resource, threads: 1, reopenedTo: 2), 1, resource.name)
            XCTAssertEqual(try leaves(resource, threads: 8, memory: 0), 0, resource.name)
            XCTAssertEqual(try leaves(small, threads: 8), 0, resource.name)
        }
    }

    /// 予算を等分した reader だけで worker が埋まる時は、worker に葉を一つずつ配れる大きさまでの file を直列で読む。その境は reader の
    /// 数で動かない。reader が少なければ、また予算の取り分から reader の数が分からなければ、葉を使う。
    func testReadersThatFillTheWorkersReadMediumFilesSerially() throws {
        let budget = ParallelDecodeMemoryBudget(capacity: 64 << 20), workers = LeafDecodePool.shared.capacity
        try XCTSkipIf(workers < 2, "needs two workers")
        func leaves(_ resource: Resource, threads: Int, share: Int) throws -> Int {
            try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                let primary = try ArchiveReader.open(data: resource.archive(), options: ReaderOptions(decodeThreads: threads))
                let reader = try primary.reopen(parallelDecodeMemory: UInt64(share))
                return try self.leaves { XCTAssertTrue(try reader.read(reader.entries[0]) == resource.plain, resource.name) }
            }
        }
        // 一つの葉になる chunk の数。
        let formats: [(chunksPerLeaf: Int, make: (Int) throws -> Resource)] = [
            (8, { try Self.lzx(count: $0) }), (8, { try Self.xpress(count: $0) }), (64, { try Self.xpress4K(count: $0) }), (4, { try Self.xpress64K(count: $0) }),
        ]
        for threads in [2, 4] where threads <= workers {
            // 16 chunk に満たない resource は、いつも直列で読む。
            for (chunksPerLeaf, make) in formats where chunksPerLeaf * threads >= 16 {
                let medium = try make(chunksPerLeaf * threads), large = try make(chunksPerLeaf * threads + 1), name = "\(medium.name) threads=\(threads)"
                for readers in [1, threads - 1] {
                    XCTAssertEqual(try leaves(medium, threads: threads, share: budget.capacity / readers), threads, "\(name) readers=\(readers)")
                }
                XCTAssertEqual(try leaves(medium, threads: threads, share: 2 * budget.capacity), threads, name)
                for readers in [threads, threads + 1, 8 * threads] {
                    XCTAssertEqual(try leaves(medium, threads: threads, share: budget.capacity / readers), 0, "\(name) readers=\(readers)")
                    XCTAssertEqual(try leaves(large, threads: threads, share: budget.capacity / readers), threads + 1, "\(name) readers=\(readers)")
                }
            }
        }
        // open で読む metadata は一度だけなので、予算の分け方によらず葉を使う。
        var builder = WIMImageBuilder(compression: .xpress)
        builder.compressesMetadata = true
        for file in 0..<9_000 { builder.file("file-\(file).txt", resource: nil) }
        let options = ReaderOptions(limits: ReadLimits(parallelDecodeMemory: 8 << 20), decodeThreads: 2)
        let opened = try ParallelDecodeMemoryBudget.$active.withValue(budget) {
            try self.leaves { XCTAssertEqual(try ArchiveReader.open(data: builder.build(), options: options).entries.count, 9_000) }
        }
        XCTAssertGreaterThan(opened, 1)
    }

    /// 一つの葉は 256 KiB 分の chunk を展開する。
    func testLeavesTakeSeveralChunks() throws {
        for resource in try Self.resources() {
            let reader = try ArchiveReader.open(data: resource.archive(), options: ReaderOptions(
                limits: ReadLimits(parallelDecodeMemory: 64 << 20), decodeThreads: 4))
            let count = try leaves { XCTAssertTrue(try reader.read(reader.entries[0]) == resource.plain, resource.name) }
            XCTAssertEqual(count, (resource.plain.count + (256 << 10) - 1) / (256 << 10), resource.name)
        }
    }

    /// 待機中・展開中・未返却の chunk が持つ byte 数は予算を越えず、読み終えれば共有の予算へ返る。
    func testLeavesStayWithinTheMemoryBudget() throws {
        for resource in try Self.resources() {
            let archive = resource.archive(), bytes = [UInt8](archive)
            let header = try WIMHeader(Array(bytes.prefix(WIMHeader.size)))
            let target = WIMLookupEntry(bytes, Int(header.lookupTable.offset)).header
            var peaks: [Int] = []
            for memory in [100_000, 600_000, 1_500_000, 64 << 20] {
                let diagnostics = LeafDecodeDiagnostics(), budget = ParallelDecodeMemoryBudget(capacity: UInt64(memory))
                try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                    let decoder = try WIMResourceDecompressor(source: DataByteSource(archive), resource: target, chunkSize: header.chunkSize,
                                                              compression: resource.compression, limits: ReadLimits(), workers: 8,
                                                              diagnostics: diagnostics)
                    var output = [UInt8](repeating: 0, count: resource.plain.count), filled = 0
                    while !decoder.isFinished {
                        filled += try output.withUnsafeMutableBytes {
                            try decoder.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[filled...]))
                        }
                    }
                    XCTAssertTrue(Data(output) == resource.plain, resource.name)
                }
                XCTAssertLessThanOrEqual(diagnostics.peakHeldBytes, memory, resource.name)
                XCTAssertLessThanOrEqual(diagnostics.peakWorkers, 8, resource.name)
                // 最後の葉の closure が後から手放すことがある。
                for _ in 0..<500 where budget.availableBytes != memory { Thread.sleep(forTimeInterval: 0.01) }
                XCTAssertEqual(budget.availableBytes, memory, resource.name)
                peaks.append(diagnostics.peakWorkers)
            }
            XCTAssertGreaterThan(try XCTUnwrap(peaks.last), 0, resource.name)
        }
    }

    /// open で読む metadata も大きければ葉を使い、一覧と誤りは直列と同じ。
    func testLargeMetadataUsesLeaves() throws {
        var builder = WIMImageBuilder(compression: .xpress)
        builder.compressesMetadata = true
        for file in 0..<9_000 { builder.file("file-\(file).txt", resource: nil) }
        let archive = builder.build(), bytes = [UInt8](archive)
        let header = try WIMHeader(Array(bytes.prefix(WIMHeader.size)))
        let metadata = WIMLookupEntry(bytes, Int(header.lookupTable.offset)).header
        XCTAssertGreaterThan(metadata.originalSize, 1 << 20)
        func open(_ data: Data, threads: Int) throws -> ArchiveReader {
            try ArchiveReader.open(data: data, options: ReaderOptions(limits: ReadLimits(parallelDecodeMemory: 64 << 20), decodeThreads: threads))
        }
        let serial = try open(archive, threads: 1).entries
        XCTAssertEqual(serial.count, 9_000)
        XCTAssertEqual(try leaves { XCTAssertEqual(try open(archive, threads: 1).entries, serial) }, 0)
        XCTAssertGreaterThan(try leaves { XCTAssertEqual(try open(archive, threads: 8).entries, serial) }, 1)
        // 途中の chunk の符号長の表を 0 にする。
        let table = Int(metadata.offset), count = Int((metadata.originalSize - 1) / 32_768), middle = count / 2
        let chunk = table + count * 4 + Int(WIMBytes.u32(bytes, table + middle * 4))
        var damaged = archive
        damaged.replaceSubrange(chunk..<(chunk + 256), with: Data(count: 256))
        let errors = [1, 2, 8].map { threads in ZipTestOutcome { try open(damaged, threads: threads).entries } }
        guard case .failure = errors[0] else { return XCTFail("damaged metadata opened") }
        XCTAssertEqual(errors[1], errors[0])
        XCTAssertEqual(errors[2], errors[0])
    }

    // MARK: - 計測

    private struct ProbeArchive {
        let name: String
        let data: Data
        let bytes: Int
    }

    /// 約 128 MiB の resource 一つの書庫と、二つの chunk からなる file が 2,000 個並ぶ書庫。
    private static func probeArchives() throws -> [ProbeArchive] {
        var archives: [ProbeArchive] = []
        for resource in [try lzx(count: 4_096), try xpress(count: 4_096), try xpress4K(count: 32_768), try xpress64K(count: 2_048)] {
            archives.append(ProbeArchive(name: "\(resource.name)_large", data: resource.archive(), bytes: resource.plain.count))
        }
        for (name, compression, fixture) in [("lzx_small", WIMCompression.lzx, "lzx.wim"), ("xpress_small", .xpress, "xpress.wim")] {
            let chunks = try fixtureChunks("text.txt", in: fixture)
            let resource = Resource(name, compression, chunkSize: 32_768, chunks)
            var builder = WIMImageBuilder(compression: compression, chunkSize: 32_768)
            let index = builder.add(WIMImageBuilder.Resource(chunks: resource.chunks, plain: resource.plain))
            for file in 0..<2_000 { builder.file("file\(file).txt", resource: index) }
            archives.append(ProbeArchive(name: name, data: builder.build(), bytes: resource.plain.count * 2_000))
        }
        return archives
    }

    private func readEverything(_ reader: ArchiveReader, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        var total = 0
        for entry in reader.entries {
            let stream = try reader.stream(entry)
            while true {
                let count = try stream.read(into: buffer)
                if count == 0 { break }
                total += count
            }
        }
        return total
    }

    func testResourceProbe() throws {
        guard TestEnvironment.flag("KAITOKIT_WIM_RESOURCE_PROBE") else {
            throw XCTSkip("set KAITOKIT_WIM_RESOURCE_PROBE=1 to measure WIM resources; run in release")
        }
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16_384)
        defer { buffer.deallocate() }
        for archive in try Self.probeArchives() {
            for threads in [1, 2, 4, 8] {
                let reader = try ArchiveReader.open(data: archive.data, options: ReaderOptions(decodeThreads: threads))
                // 最初の一回は暖機を兼ねて、確保の回数だけを数える。
                let allocations = try AllocationCounter.count { XCTAssertEqual(try readEverything(reader, into: buffer), archive.bytes) }
                var samples: [Double] = []
                for _ in 0..<7 {
                    let start = ContinuousClock.now
                    XCTAssertEqual(try readEverything(reader, into: buffer), archive.bytes)
                    let parts = start.duration(to: .now).components
                    samples.append(Double(parts.seconds) * 1e3 + Double(parts.attoseconds) / 1e15)
                }
                samples.sort()
                print("KAITOKIT-PROBE\twim-resource\t\(archive.name)\tthreads\t\(threads)\tms\t"
                    + String(format: "%.3f\tmin\t%.3f", samples[samples.count / 2], samples[0])
                    + "\tallocations\t\(allocations)\tbytes\t\(archive.bytes)")
            }
        }
    }

// MARK: - 複数の reader の計測

    /// 取り合いの列の一回分。
    private struct ReadersRun {
        let milliseconds: Double, cpu: Double
        let digests: [Int: String]
    }

    /// 一つの reader は一つの thread だけが使う。
    private final class ReaderBox: @unchecked Sendable {
        let reader: ArchiveReader
        init(_ reader: ArchiveReader) { self.reader = reader }
    }

    private final class ReadersTally: Sendable {
        let next = Mutex(0), bytes = Mutex(0), digests = Mutex<[Int: String]>([:]), failures = Mutex<[String]>([])
    }

    private static func cpuMilliseconds() -> Double {
        var usage = rusage()
        _ = getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) * 1e3 + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e3
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let parts = start.duration(to: .now).components
        return Double(parts.seconds) * 1e3 + Double(parts.attoseconds) / 1e15
    }

    /// KaitoFinder の ParallelExtraction と同じく、reader の数だけの consumer が一つの列から file を取り合う。書き出しはしない。
    /// `onThreads` なら consumer を Dispatch の worker でなく独立した thread で動かす。
    private func extract(_ readers: [ReaderBox], _ entries: [ArchiveEntry], passes: Int, budget: ParallelDecodeMemoryBudget,
                         onThreads: Bool, digesting: Bool = false,
                         waits: LeafDecodePool.WaitDiagnostics = LeafDecodePool.WaitDiagnostics()) throws -> ReadersRun {
        let tally = ReadersTally(), group = DispatchGroup()
        let cpu = Self.cpuMilliseconds(), start = ContinuousClock.now
        for box in readers {
            group.enter()
            let consumer: @Sendable () -> Void = {
                defer { group.leave() }
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 128 << 10, alignment: 16_384)
                defer { buffer.deallocate() }
                ParallelDecodeMemoryBudget.$active.withValue(budget) {
                    LeafDecodePool.$testingWaits.withValue(waits) {
                        do {
                            while true {
                                let position = tally.next.withLock { $0 += 1; return $0 - 1 }
                                guard position < entries.count * passes else { return }
                                let entry = entries[position % entries.count], stream = try box.reader.stream(entry)
                                var hash = SHA256(), total = 0
                                while true {
                                    let count = try stream.read(into: buffer)
                                    if count == 0 { break }
                                    if digesting { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<count])) }
                                    total += count
                                }
                                tally.bytes.withLock { $0 += total }
                                if digesting {
                                    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
                                    tally.digests.withLock { $0[entry.index] = digest }
                                }
                            }
                        } catch { tally.failures.withLock { $0.append(String(describing: error)) } }
                    }
                }
            }
            if onThreads {
                let thread = Thread(block: consumer)
                thread.qualityOfService = .userInitiated
                thread.start()
            } else {
                DispatchQueue.global(qos: .userInitiated).async(execute: consumer)
            }
        }
        group.wait()
        let elapsed = Self.milliseconds(since: start), used = Self.cpuMilliseconds() - cpu
        XCTAssertEqual(tally.failures.withLock { $0 }, [])
        XCTAssertEqual(tally.bytes.withLock { $0 }, entries.reduce(0) { $0 + Int($1.uncompressedSize ?? 0) } * passes)
        return ReadersRun(milliseconds: elapsed, cpu: used, digests: tally.digests.withLock { $0 })
    }

    /// 複数の reader で読む書庫。`separatePasses` なら、列の終わりに一つだけ残る file が次の回の列に隠れないよう、一回ずつ読み終えてから繰り返す。
    private struct ReadersArchive {
        let name: String, separatePasses: Bool
        let data: () throws -> Data
    }

    /// 0.5〜2 MiB の file が 128 個並ぶ WIM と、その最後に大きい file を足した WIM、小さい file の列の先頭に一つだけ大きい file のある WIM。
    private static func readersWIMArchives() -> [ReadersArchive] {
        func wim(_ counts: ClosedRange<Int>, files: Int = 128, first: Int? = nil, last: Int? = nil, _ make: (Int) throws -> Resource) throws -> Data {
            let sample = try make(counts.lowerBound)
            var builder = WIMImageBuilder(compression: sample.compression, chunkSize: sample.chunkSize), known: [Int: Int] = [:]
            func add(_ count: Int) throws -> Int {
                let resource = try make(count)
                return builder.add(WIMImageBuilder.Resource(chunks: resource.chunks, plain: resource.plain))
            }
            if let first {
                let resource = try add(first)
                builder.file("first.bin", resource: resource)
            }
            for file in 0..<files {
                let count = counts.lowerBound + file * 7 % counts.count
                if known[count] == nil { known[count] = try add(count) }
                builder.file("file\(file).bin", resource: known[count])
            }
            if let last {
                let resource = try add(last)
                builder.file("last.bin", resource: resource)
            }
            return builder.build()
        }
        var archives: [ReadersArchive] = []
        func add(_ name: String, separatePasses: Bool = false, _ data: @escaping () throws -> Data) {
            archives.append(ReadersArchive(name: name, separatePasses: separatePasses, data: data))
        }
        // 32 KiB の chunk で 24 MiB と、worker に葉を一つずつ配る大きさ。
        let large = 768, oneLeafEach = 8 * LeafDecodePool.shared.capacity
        add("wim-lzx") { try wim(16...64) { try Self.lzx(count: $0) } }
        add("wim-xpress") { try wim(16...64) { try Self.xpress(count: $0) } }
        add("wim-xpress-4k") { try wim(128...512) { try Self.xpress4K(count: $0) } }
        add("wim-lzx-4m") { try wim(96...160, files: 64) { try Self.lzx(count: $0) } }
        add("wim-lzx-large-last", separatePasses: true) { try wim(16...64, last: 2_048) { try Self.lzx(count: $0) } }
        add("wim-lzx-24m-last", separatePasses: true) { try wim(16...64, last: large) { try Self.lzx(count: $0) } }
        add("wim-xpress-24m-last", separatePasses: true) { try wim(16...64, last: large) { try Self.xpress(count: $0) } }
        add("wim-lzx-24m-alone", separatePasses: true) { try wim(2...5, files: 127, first: large) { try Self.lzx(count: $0) } }
        add("wim-xpress-24m-alone", separatePasses: true) { try wim(2...5, files: 127, first: large) { try Self.xpress(count: $0) } }
        add("wim-lzx-bound-alone", separatePasses: true) { try wim(2...5, files: 127, first: oneLeafEach) { try Self.lzx(count: $0) } }
        return archives
    }

    /// 前から pool を使っていた形式の、同じ大きさの file の書庫。道具が無い形式は省く。
    private static func otherArchives(in directory: URL) throws -> [(name: String, data: Data)] {
        var random = ZipDeterministicRandom(state: 0x5749_4D01)
        let words = (0..<4_096).map { _ in Data((0..<(2 + random.next(9))).map { _ in UInt8(97 + random.next(26)) } + [32]) }
        let source = directory.appendingPathComponent("source"), part = 256 << 10
        var plains: [Data] = [], names: [String] = [], parts: [String] = []
        for file in 0..<128 {
            let size = (16 + file * 7 % 49) * 32_768 - file
            var plain = Data(capacity: size + 16)
            while plain.count < size { plain.append(words[random.next(random.next(2) == 0 ? 256 : words.count)]) }
            plain = Data(plain.prefix(size))
            names.append(String(format: "file%03d.txt", file))
            plains.append(plain)
            try SevenZipTestSupport.write(plain, relativePath: names[file], below: source)
            for start in stride(from: 0, to: size, by: part) {
                parts.append("\(file)-\(start)")
                try SevenZipTestSupport.write(Data(plain[start..<min(size, start + part)]), relativePath: "parts/\(file)-\(start)", below: directory)
            }
        }
        var archives: [(name: String, data: Data)] = []
        func add(_ name: String, _ tool: ExternalTool, _ arguments: [String]) throws {
            guard let path = try tool.optionalPath() else { return }
            let archive = directory.appendingPathComponent(name)
            try ZipTestSupport.checkedRun(path, arguments: arguments + [archive.path] + names, currentDirectory: source)
            archives.append((name, try Data(contentsOf: archive)))
        }
        if let zstd = try ExternalTool.zstd.optionalPath() {
            let below = directory.appendingPathComponent("parts")
            try ZipTestSupport.checkedRun(zstd, arguments: ["-q"] + parts, currentDirectory: below)
            archives.append(("zstd-frames.zip", try ZipTestSupport.makeArchive(entries: plains.enumerated().map { file, plain in
                let frames = try stride(from: 0, to: plain.count, by: part).map { try Data(contentsOf: below.appendingPathComponent("\(file)-\($0).zst")) }
                return HandZipEntry(name: names[file], uncompressedData: plain, compressedData: Data(frames.joined()), method: 93)
            })))
        }
        try add("lzma2-non-solid.7z", .sevenZip, ["a", "-bd", "-bb0", "-t7z", "-mx=3", "-m0=LZMA2", "-ms=off"])
        try add("bzip2.zip", .sevenZip, ["a", "-bd", "-bb0", "-tzip", "-mm=BZip2", "-mx=1"])
        try add("non-solid.rar", .rar, ["a", "-idq", "-ma5", "-m1", "-s-"])
        return archives
    }

    /// 直列（decodeThreads 1）と自動を同じ process で交互に測る。二度目の直列との差が誤差の幅になる。
    func testManyReadersProbe() throws {
        guard TestEnvironment.flag("KAITOKIT_WIM_READERS_PROBE") else {
            throw XCTSkip("set KAITOKIT_WIM_READERS_PROBE=1 to measure many readers of one archive; run in release")
        }
        func list(_ name: String) -> [String]? { TestEnvironment.value(name)?.split(separator: ",").map(String.init) }
        let rounds = list("KAITOKIT_WIM_READERS_PROBE_ROUNDS").flatMap { Int($0[0]) } ?? 7, target = list("KAITOKIT_WIM_READERS_PROBE_MILLISECONDS").flatMap { Double($0[0]) } ?? 500
        let readerCounts = list("KAITOKIT_WIM_READERS_PROBE_READERS")?.compactMap { Int($0) } ?? [1, 4, 8, 10]
        let directory = try SevenZipTestSupport.temporaryDirectory(label: "many-readers")
        defer { try? FileManager.default.removeItem(at: directory) }
        var archives = Self.readersWIMArchives()
        let known = archives.map(\.name), wanted = list("KAITOKIT_WIM_READERS_PROBE_ARCHIVES")
        if wanted?.allSatisfy({ known.contains($0) }) != true {
            for (name, data) in try Self.otherArchives(in: directory) { archives.append(ReadersArchive(name: name, separatePasses: false) { data }) }
        }
        if let wanted { archives.removeAll { !wanted.contains($0.name) } }
        let capacity = ProcessInfo.processInfo.physicalMemory / 2, budget = ParallelDecodeMemoryBudget(capacity: capacity)
        for archive in archives {
            let data = try archive.data()
            func readers(_ count: Int, threads: Int?) throws -> [ReaderBox] {
                try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                    let primary = try ArchiveReader.open(data: data, options: ReaderOptions(
                        limits: ReadLimits(maxTotalUncompressedSize: 1 << 50), decodeThreads: threads))
                    return try (0..<count).map { _ in
                        ReaderBox(count == 1 ? try primary.reopen() : try primary.reopen(parallelDecodeMemory: capacity / UInt64(count)))
                    }
                }
            }
            let entries = try readers(1, threads: 1)[0].reader.entries
            let expected = try extract(readers(1, threads: 1), entries, passes: 1, budget: budget, onThreads: false, digesting: true).digests
            XCTAssertEqual(expected.count, entries.count)
            for count in readerCounts {
                let modes: [(name: String, readers: [ReaderBox])] = [
                    ("serial", try readers(count, threads: 1)), ("auto", try readers(count, threads: nil)), ("serial-again", try readers(count, threads: 1)),
                ]
                XCTAssertEqual(try extract(modes[1].readers, entries, passes: 1, budget: budget, onThreads: false, digesting: true).digests, expected, archive.name)
                let once = try extract(modes[0].readers, entries, passes: 1, budget: budget, onThreads: false).milliseconds
                let repeats = max(1, Int((target / once).rounded(.up)))
                for (passes, times) in archive.separatePasses ? [(1, repeats)] : Set([1, repeats]).sorted().map({ ($0, 1) }) {
                    for onThreads in list("KAITOKIT_WIM_READERS_PROBE_CONSUMERS") == ["threads"] ? [true] : list("KAITOKIT_WIM_READERS_PROBE_CONSUMERS") == nil ? [false] : [false, true] {
                        for round in 0..<rounds {
                            for mode in round % 2 == 0 ? modes : modes.reversed() {
                                let diagnostics = LeafDecodePool.WaitDiagnostics()
                                let runs = try (0..<times).map { _ in
                                    try extract(mode.readers, entries, passes: passes, budget: budget, onThreads: onThreads, waits: diagnostics)
                                }
                                let milliseconds = runs.reduce(0) { $0 + $1.milliseconds }, cpu = runs.reduce(0) { $0 + $1.cpu }
                                let waits = LeafDecodePool.WaitDiagnostics.LeafState.allCases.map { state in
                                    let waits = diagnostics.waits(state)
                                    return "\(state)\t\(waits.count)/\(waits.timeouts)/" + String(format: "%.1f", Double(waits.nanoseconds) / 1e6)
                                }
                                let starts = diagnostics.workerStarts
                                print("KAITOKIT-PROBE\twim-readers\t\(archive.name)\treaders\t\(count)\tpasses\t\(passes)\ttimes\t\(times)"
                                    + "\ton\t\(onThreads ? "threads" : "dispatch")\t\(mode.name)\tms\t" + String(format: "%.3f\tcpu\t%.1f", milliseconds, cpu)
                                    + "\tcount/timeouts/ms\t" + waits.joined(separator: "\t") + "\tinline\t\(diagnostics.inlineLeaves)\tstarts\t\(starts.count)"
                                    + String(format: "\tstart-us\t%.1f\tlongest\t%.1f", Double(starts.nanoseconds) / 1e3 / Double(max(1, starts.count)), Double(starts.longest) / 1e3))
                            }
                        }
                    }
                }
            }
        }
        // 大きい metadata の open。
        var builder = WIMImageBuilder(compression: .xpress)
        builder.compressesMetadata = true
        for folder in 0..<100 { builder.directory("folder-\(folder)", files: (0..<300).map { (name: "file-\($0).txt", resource: nil) }) }
        let metadata = builder.build()
        for round in 0..<(3 * rounds) {
            for (name, threads) in [("serial", 1), ("auto", nil), ("serial-again", 1)] as [(String, Int?)] {
                let start = ContinuousClock.now
                let reader = try ParallelDecodeMemoryBudget.$active.withValue(budget) {
                    try ArchiveReader.open(data: metadata, options: ReaderOptions(decodeThreads: threads))
                }
                let elapsed = Self.milliseconds(since: start)
                XCTAssertEqual(reader.entries.count, 30_100)
                if round > 0 { print("KAITOKIT-PROBE\twim-readers\topen\t\(name)\tms\t" + String(format: "%.3f", elapsed)) }
            }
        }
    }

    func testWriteProbeArchives() throws {
        guard let path = TestEnvironment.value("KAITOKIT_WIM_RESOURCE_PROBE_DIR") else {
            throw XCTSkip("set KAITOKIT_WIM_RESOURCE_PROBE_DIR to write the probe archives")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for archive in try Self.probeArchives() {
            let url = directory.appendingPathComponent("\(archive.name).wim")
            try archive.data.write(to: url)
            print("KAITOKIT-PROBE\twim-resource\tarchive\t\(url.path)")
        }
    }
}

/// 試験用の WIM。image は一つで、file は root の直下か、その下の一段の directory に置く。
struct WIMImageBuilder {
    /// 書庫に置く resource。圧縮するときは chunk 表を含む。
    struct Resource {
        let body: Data
        let isCompressed: Bool
        let originalSize: Int
        let sha1: [UInt8]

        init(stored: Data) {
            body = stored; isCompressed = false; originalSize = stored.count
            sha1 = Array(Insecure.SHA1.hash(data: stored))
        }

        init(chunks: [Data], plain: Data, table edit: (inout [UInt32]) -> Void = { _ in }) {
            var starts: [UInt32] = [], position: UInt32 = 0
            for chunk in chunks.dropLast() {
                position += UInt32(chunk.count)
                starts.append(position)
            }
            edit(&starts)
            var body = Data()
            body.reserveCapacity(starts.count * 4 + chunks.reduce(0) { $0 + $1.count })
            for start in starts { body.appendLittleEndian(start) }
            for chunk in chunks { body.append(chunk) }
            self.body = body; isCompressed = true; originalSize = plain.count
            sha1 = Array(Insecure.SHA1.hash(data: plain))
        }
    }

    private struct File {
        let name: String
        let resource: Int?
    }

    let compression: WIMCompression
    let chunkSize: Int
    /// metadata を literal だけの XPRESS で圧縮する。
    var compressesMetadata = false
    private var resources: [Resource] = []
    private var files: [File] = []
    private var directories: [(name: String, files: [File])] = []

    init(compression: WIMCompression = .none, chunkSize: Int = 32_768) {
        self.compression = compression; self.chunkSize = chunkSize
    }

    mutating func add(_ resource: Resource) -> Int {
        resources.append(resource)
        return resources.count - 1
    }

    mutating func file(_ name: String, resource: Int?) { files.append(File(name: name, resource: resource)) }

    mutating func directory(_ name: String, files: [(name: String, resource: Int?)]) {
        directories.append((name: name, files: files.map { File(name: $0.name, resource: $0.resource) }))
    }

    /// literal だけの XPRESS の chunk。0 に 1 bit、他の値と終端（symbol 256）に 9 bit の正準符号を割り当てる。0 の多い中身は縮む。
    /// [MS-XCA] の形のとおり、終端の symbol と余分な 1 word で終える。
    static func xpressLiterals(_ plain: Data) -> Data {
        var packed: [UInt8] = [0x91] + [UInt8](repeating: 0x99, count: 127) + [0x09] + [UInt8](repeating: 0, count: 127)
        var bits: UInt32 = 0, count = 0
        func put(_ code: UInt32, _ length: Int) {
            bits = bits << length | code
            count += length
            guard count >= 16 else { return }
            count -= 16
            packed.appendLittleEndian(UInt16(truncatingIfNeeded: bits >> count))
        }
        for byte in plain {
            if byte == 0 { put(0, 1) } else { put(255 + UInt32(byte), 9) }
        }
        put(511, 9)
        if count > 0 { put(0, 16 - count) }
        packed += [0, 0]
        return Data(packed)
    }

    private static func header(packed: Int, flags: UInt8, offset: Int, original: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.appendLittleEndian(UInt64(packed) | UInt64(flags) << 56)
        bytes.appendLittleEndian(UInt64(offset))
        bytes.appendLittleEndian(UInt64(original))
        return bytes
    }

    /// 空でない名前は UTF-16 の NUL で終わる。名前の長さの欄には数えない。
    private static func entrySize(_ name: String) -> Int { (102 + name.utf16.count * 2 + (name.isEmpty ? 0 : 2) + 7) / 8 * 8 }

    private func directoryEntry(_ name: String, subdirectory: Int?, resource: Int?) -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.appendLittleEndian(UInt64(Self.entrySize(name)))
        bytes.appendLittleEndian(UInt32(subdirectory == nil ? 0x20 : 0x10))
        bytes.appendLittleEndian(UInt32.max)
        bytes.appendLittleEndian(UInt64(subdirectory ?? 0))
        bytes += [UInt8](repeating: 0, count: 16)
        for _ in 0..<3 { bytes.appendLittleEndian(UInt64(133_000_000_000_000_000)) }
        bytes += resource.map { resources[$0].sha1 } ?? [UInt8](repeating: 0, count: 20)
        // hard link の番号、stream の数、短い名前の長さ。
        bytes += [UInt8](repeating: 0, count: 16)
        bytes.appendLittleEndian(UInt16(name.utf16.count * 2))
        for unit in name.utf16 { bytes.appendLittleEndian(unit) }
        return bytes + [UInt8](repeating: 0, count: Self.entrySize(name) - bytes.count)
    }

    private func metadata() -> [UInt8] {
        var bytes: [UInt8] = []
        bytes.appendLittleEndian(UInt32(8))
        bytes.appendLittleEndian(UInt32(0))
        // root だけの一覧も、長さ 0 の entry で終わる。
        let listing = 8 + Self.entrySize("") + 8
        bytes += directoryEntry("", subdirectory: listing, resource: nil)
        bytes += [UInt8](repeating: 0, count: 8)
        var next = listing + 8 + directories.reduce(0) { $0 + Self.entrySize($1.name) } + files.reduce(0) { $0 + Self.entrySize($1.name) }
        for directory in directories {
            bytes += directoryEntry(directory.name, subdirectory: next, resource: nil)
            next += 8 + directory.files.reduce(0) { $0 + Self.entrySize($1.name) }
        }
        for file in files { bytes += directoryEntry(file.name, subdirectory: nil, resource: file.resource) }
        bytes += [UInt8](repeating: 0, count: 8)
        for directory in directories {
            for file in directory.files { bytes += directoryEntry(file.name, subdirectory: nil, resource: file.resource) }
            bytes += [UInt8](repeating: 0, count: 8)
        }
        return bytes
    }

    /// 最初に足した resource が header の直後（offset 208）に来る。
    func build() -> Data {
        let metadata = Data(metadata())
        var stored = Resource(stored: metadata)
        if compressesMetadata {
            precondition(compression == .xpress)
            let chunks = stride(from: 0, to: metadata.count, by: chunkSize).map {
                Self.xpressLiterals(metadata[$0..<min(metadata.count, $0 + chunkSize)])
            }
            stored = Resource(chunks: chunks, plain: metadata)
        }
        var output = Data(count: WIMHeader.size), lookup: [UInt8] = []
        for (resource, flags) in resources.map({ ($0, UInt8(0)) }) + [(stored, WIMResourceHeader.flagMetadata)] {
            lookup += Self.header(packed: resource.body.count, flags: flags | (resource.isCompressed ? WIMResourceHeader.flagCompressed : 0),
                                  offset: output.count, original: resource.originalSize)
            lookup.appendLittleEndian(UInt16(1))
            lookup.appendLittleEndian(UInt32(1))
            lookup += resource.sha1
            output.append(resource.body)
        }
        var header = WIMHeader.signature
        header.appendLittleEndian(UInt32(WIMHeader.size))
        header.appendLittleEndian(UInt32(0x0001_0D00))
        switch compression {
        case .none: header.appendLittleEndian(UInt32(0))
        case .xpress: header.appendLittleEndian(WIMHeader.flagCompression | WIMHeader.flagCompressXpress)
        case .lzx: header.appendLittleEndian(WIMHeader.flagCompression | WIMHeader.flagCompressLZX)
        }
        header.appendLittleEndian(UInt32(chunkSize))
        header += [UInt8](repeating: 0, count: 16)
        header.appendLittleEndian(UInt16(1))
        header.appendLittleEndian(UInt16(1))
        header.appendLittleEndian(UInt32(1))
        header += Self.header(packed: lookup.count, flags: 0, offset: output.count, original: lookup.count)
        output.replaceSubrange(0..<header.count, with: header)
        output.append(contentsOf: lookup)
        return output
    }
}

/// 計測の間に起きた確保の回数。Darwin の malloc_logger を使う（Tests/Measurement/open-io-r2/Allocations.c と同じ数え方）。
enum AllocationCounter {
    private typealias Logger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void
    private static let events = Atomic(0)

    /// logger が見つからなければ -1。
    static func count(_ body: () throws -> Void) rethrows -> Int {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else {
            try body()
            return -1
        }
        let logger = symbol.assumingMemoryBound(to: Logger?.self)
        events.store(0, ordering: .relaxed)
        logger.pointee = { type, _, _, _, result, _ in
            if type & 2 != 0, result != 0 { AllocationCounter.events.add(1, ordering: .relaxed) }
        }
        defer { logger.pointee = nil }
        try body()
        return events.load(ordering: .relaxed)
    }
}
