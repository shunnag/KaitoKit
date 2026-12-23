import Foundation
@testable import KaitoKit
import XCTest

/// ISO 9660 と UDF の `reopen()` が、開き直した reader と同じ一覧・本文・誤りを返すことと、その一覧を作る走査の
/// 公開値・metadata 予算の加算順。
///
/// KAITOKIT_ISO_UDF_SCALE_PROBE=1 で、合成した大きな image の open と reopen の時間を `KAITOKIT-PROBE` 行で出す（無ければ skip）。
final class ISOUDFReopenSharingTests: XCTestCase {
    private typealias B = ISOImageBuilder

    private enum Outcome: Equatable {
        case bytes(Data)
        case failure(KaitoError)

        init(_ body: () throws -> Data) throws {
            do { self = .bytes(try body()) } catch let error as KaitoError { self = .failure(error) }
        }

        var isLimitExceeded: Bool {
            if case .failure(.limitExceeded) = self { true } else { false }
        }
    }

    // MARK: - images

    /// 三つの extent（二つ目は空）に分かれた file と、普通の file。
    private static func multiExtentISO() -> Data {
        var builder = B()
        let first = builder.file("SPLIT.BIN;1", payload: [UInt8](1...200), flags: 128)
        let second = builder.file("SPLIT.BIN;1", payload: [], flags: 128)
        let last = builder.file("SPLIT.BIN;1", payload: [UInt8](repeating: 7, count: 3_000))
        let plain = builder.file("PLAIN.TXT;1")
        builder.root([first, second, last, plain])
        return builder.data
    }

    /// 記録済・未記録・未割当の extent、inline の本文、resource fork、symlink を持つ sparable partition。
    private static func mixedUDF() -> UDFImageBuilder {
        let table: [(original: UInt32, mapped: UInt32)] = [(original: 32, mapped: 1_400), (original: 0, mapped: 1_450)]
        let extents: [UDFImageBuilder.Extent] = [
            .init(block: 40, length: 40_960), .init(length: 4_096, type: 1), .init(length: 2_048, type: 2), .init(block: 100, length: 77),
        ]
        let forked = UDFImageBuilder.Item.file("forked", .inline(Array("data fork".utf8)), resourceFork: Array("resource fork".utf8))
        let directory: [UDFImageBuilder.Item] = [forked, .symlink("link", "forked"), .file("empty", .extents([]))]
        return UDFImageBuilder(.sparable(packet: 16, table: table), length: 300,
                               items: [.file("mixed.bin", .extents(extents)), .directory("dir", directory)])
    }

    private typealias Image = (name: String, format: ArchiveFormat, source: any ByteSource)

    private static func images() throws -> [Image] {
        let fixtures: [(String, ArchiveFormat)] = [
            ("iso/joliet.iso", .iso), ("iso/rr-joliet.iso", .iso), ("iso/zisofs-32k.iso", .iso),
            ("bincue/mode1.bin", .iso), ("bincue/mode2-2336.bin", .iso), ("bincue/udf-mode1.bin", .udf),
            ("udf/hybrid102.iso", .iso), ("udf/pure150.iso", .udf), ("udf/udf201-512.img", .udf),
            ("udf/udf260-meta.img", .udf), ("udf/sparable150-relocated.iso", .udf), ("udf/vat2x.iso", .udf),
        ]
        var images: [Image] = []
        for (path, format) in fixtures {
            images.append((name: path, format: format, source: DataByteSource(try TestFixtures.gzipBase64(path))))
        }
        images.append((name: "multi-extent.iso", format: .iso, source: DataByteSource(multiExtentISO())))
        images.append((name: "mixed.udf", format: .udf, source: mixedUDF().source))
        return images
    }

    /// `ArchiveReader` を通さずに作った形式 reader。
    private static func formatReader(_ image: Image, options: ReaderOptions) throws -> any FormatReader {
        if image.format == .iso { return try ISOReader(source: image.source, options: options) }
        return try UDFReader(source: image.source, options: options)
    }

    private static func outcomes(_ reader: ArchiveReader) throws -> [Outcome] {
        try reader.entries.map { entry in try Outcome { try reader.read(entry) } }
    }

    // MARK: - reopen

    func testReopenMatchesAFreshOpen() throws {
        for image in try Self.images() {
            let source = CountingByteSource(image.source)
            let primary = try ArchiveReader.open(source: source)
            XCTAssertEqual(primary.format, image.format, image.name)
            let expected = try Self.outcomes(primary)
            for threads in [1, 4] {
                var options = ReaderOptions(decodeThreads: threads)
                options.inputLatency = .high
                options.limits.parallelDecodeMemory = threads == 1 ? 0 : 8 << 20
                source.reset()
                let reopened = try primary.reopen(options: options)
                XCTAssertEqual(source.bytesRead, 0, "\(image.name): reopen must share the parsed image")
                let fresh = try ArchiveReader.open(source: image.source, options: options)
                for reader in [reopened, fresh] {
                    XCTAssertEqual(reader.format, primary.format, image.name)
                    XCTAssertEqual(reader.entries, primary.entries, image.name)
                    XCTAssertEqual(reader.nameEncoding, primary.nameEncoding, image.name)
                    XCTAssertEqual(try Self.outcomes(reader), expected, image.name)
                }
                source.reset()
                let again = try reopened.reopen()
                XCTAssertEqual(source.bytesRead, 0, "\(image.name): successive reopen must share the parsed image")
                XCTAssertEqual(again.entries, primary.entries, image.name)
                XCTAssertEqual(try Self.outcomes(again), expected, image.name)
            }
            XCTAssertEqual(try Self.outcomes(primary), expected, image.name)
        }
    }

    func testReopenAppliesTheLimitsOfAFreshOpen() throws {
        for image in try Self.images() {
            let source = CountingByteSource(image.source)
            let primary = try ArchiveReader.open(source: source)
            let sizes = primary.entries.map { $0.uncompressedSize ?? 0 }
            let largest = try XCTUnwrap(sizes.max()), total = sizes.reduce(0, +)

            // 一覧は作れるが、最大の entry を memory へ読めない上限。
            let readable = ReaderOptions(limits: ReadLimits(maxInMemorySize: largest - 1))
            let fresh = try ArchiveReader.open(source: image.source, options: readable)
            let reopened = try ArchiveReader.open(source: image.source, options: readable).reopen()
            let expected = try Self.outcomes(fresh)
            XCTAssertEqual(try Self.outcomes(reopened), expected, image.name)
            XCTAssertTrue(expected.contains(where: \.isLimitExceeded), image.name)

            // 一覧を作れない上限。開き直しでは limitExceeded、reopen では上限を変えられない。
            let rejecting: [ReadLimits] = [ReadLimits(maxEntryCount: sizes.count - 1), ReadLimits(maxEntrySize: largest - 1),
                                           ReadLimits(maxTotalUncompressedSize: total - 1), ReadLimits(maxTotalMetadataSize: 1)]
            for limits in rejecting {
                let options = ReaderOptions(limits: limits)
                XCTAssertThrowsError(try ArchiveReader.open(source: image.source, options: options), image.name) {
                    guard case .limitExceeded = $0 as? KaitoError else { return XCTFail("\(image.name): \($0)") }
                }
                source.reset()
                XCTAssertThrowsError(try primary.reopen(options: options), image.name) {
                    XCTAssertEqual($0 as? KaitoError, .unsupportedMethod("reopen cannot change limits (only parallelDecodeMemory may change)"))
                }
                XCTAssertEqual(source.bytesRead, 0, image.name)
            }
        }
    }

    /// 共有した一覧からの stream も、呼出しごとの上限を開き直した reader と同じように当てる。
    func testReopenedFormatReaderAppliesTheLimitsOfEachStream() throws {
        for image in try Self.images() {
            let options = ReaderOptions()
            let fresh = try Self.formatReader(image, options: options)
            let reopened = try XCTUnwrap(fresh.reopened(options: options), image.name)
            XCTAssertEqual(reopened.entries, fresh.entries, image.name)
            var rejected = 0
            for entry in fresh.entries {
                let size = entry.uncompressedSize ?? 0
                let limitsToTry: [UInt64] = [size, max(size, 1) - 1]
                for limit in limitsToTry {
                    let limits = ReadLimits(maxEntrySize: limit)
                    let expected = try Outcome { try fresh.stream(for: entry, limits: limits).readAll() }
                    XCTAssertEqual(try Outcome { try reopened.stream(for: entry, limits: limits).readAll() }, expected, "\(image.name) \(entry.name)")
                    if case .failure(.limitExceeded) = expected { rejected += 1 }
                }
            }
            XCTAssertEqual(rejected, fresh.entries.count { ($0.uncompressedSize ?? 0) > 0 }, image.name)
        }
    }

    func testForeignEntriesAreRejectedByTheReaderThatOwnsTheTree() throws {
        let foreign = try ArchiveReader.open(data: Self.multiExtentISO()).entries[1]
        let options = ReaderOptions()
        for image in try Self.images() where ["iso/rr-joliet.iso", "udf/hybrid102.iso", "udf/pure150.iso"].contains(image.name) {
            let label = String(image.name.prefix(3))
            let fresh = try Self.formatReader(image, options: options)
            var readers: [any FormatReader] = [fresh]
            if let reopened = try fresh.reopened(options: options) { readers.append(reopened) }
            for reader in readers {
                XCTAssertThrowsError(try reader.stream(for: foreign, limits: ReadLimits()), image.name) {
                    XCTAssertEqual($0 as? KaitoError, .notFound("\(label) entry index 1"), image.name)
                }
            }
        }
    }

    func testReopenedReadersDecodeConcurrently() async throws {
        for image in try Self.images() {
            let primary = try ArchiveReader.open(source: image.source)
            let expected = try Self.outcomes(primary)
            var sessions: [ReadingSession] = []
            for _ in 0..<4 { sessions.append(ReadingSession(reader: try primary.reopen())) }
            try await withThrowingTaskGroup(of: [Outcome].self) { group in
                for session in sessions {
                    group.addTask { try await session.outcomes() }
                }
                for try await outcomes in group { XCTAssertEqual(outcomes, expected, image.name) }
            }
        }
    }

    private actor ReadingSession {
        let reader: ArchiveReader
        init(reader: sending ArchiveReader) { self.reader = reader }
        func outcomes() throws -> [Outcome] { try ISOUDFReopenSharingTests.outcomes(reader) }
    }

    // MARK: - 一覧の公開値と予算

    /// 重なる path は最初の物を残して数え、捨てた directory の子孫は数えずに捨てる。
    private static func duplicatedISO() -> Data {
        var builder = B()
        let first = builder.file("A.TXT;2", payload: [1]), older = builder.file("A.TXT;1", payload: [2]), oldest = builder.file("A.TXT", payload: [3])
        let inner = builder.file("X;1", payload: [4]), hidden = builder.file("Y;1", payload: [5])
        builder.root([
            first, older, oldest,
            B.record(Array("DIR".utf8), lba: 27, length: 2_048, flags: 2),
            B.record(Array("DIR.".utf8), lba: 28, length: 2_048, flags: 2),
            B.record(Array("EMPTY".utf8), lba: 30, length: 2_048, flags: 2),
        ])
        builder.directory(27, [inner, B.record(Array("SUB".utf8), lba: 29, length: 2_048, flags: 2), inner])
        builder.directory(28, [hidden, B.record(Array("SUB".utf8), lba: 31, length: 2_048, flags: 2)])
        builder.directory(29, [hidden])
        builder.directory(31, [inner])
        return builder.data
    }

    private static func duplicatedUDF() -> UDFImageBuilder {
        typealias Item = UDFImageBuilder.Item
        let sub: Item = .directory("sub", [.file("y", .inline([6]))]), hiddenSub: Item = .directory("sub", [.file("z", .inline([9]))])
        let items: [Item] = [
            .file("a", .inline([1]), resourceFork: [2]), .file("a", .inline([3]), resourceFork: [4, 4]),
            .directory("dir", [.file("x", .inline([5])), sub, .file("x", .inline([7]))]),
            .directory("dir", [.file("hidden", .inline([8])), hiddenSub]),
            .file("a", .inline([10])), .symlink("link", "dir/x"),
        ]
        return UDFImageBuilder(length: 200, items: items)
    }

    func testISODuplicatesKeepTheFirstEntryAndDropTheSubtreeOfASkippedDirectory() throws {
        let reader = try ArchiveReader.open(data: Self.duplicatedISO())
        XCTAssertEqual(reader.entries.map(\.name), ["A.TXT", "DIR", "DIR/X", "DIR/SUB", "DIR/SUB/Y", "EMPTY"])
        XCTAssertEqual(reader.entries.map { $0.formatSpecific["skippedOlderVersions"] }, ["2", "1", "1", nil, nil, nil])
        XCTAssertEqual(reader.entries.map(\.pathComponents), [["A.TXT"], ["DIR"], ["DIR", "X"], ["DIR", "SUB"], ["DIR", "SUB", "Y"], ["EMPTY"]])
        XCTAssertEqual(reader.entries.map { String(decoding: $0.rawName.bytes, as: UTF8.self) },
                       ["A.TXT;2", "DIR", "DIR/X;1", "DIR/SUB", "DIR/SUB/Y;1", "EMPTY"])
        XCTAssertEqual(reader.entries.map(\.index), Array(0..<6))
        let bodies: [Data] = [Data([1]), Data(), Data([4]), Data(), Data([5]), Data()]
        XCTAssertEqual(try reader.entries.map { try reader.read($0) }, bodies)
    }

    func testUDFDuplicatesKeepTheFirstEntryAndItsResourceFork() throws {
        let reader = try ArchiveReader.open(source: Self.duplicatedUDF().source)
        // directory は中身より先に並び、子は幅優先でなく directory ごとに続く。
        XCTAssertEqual(reader.entries.map(\.name), ["a", "a/..namedfork/rsrc", "dir", "link", "dir/x", "dir/sub", "dir/sub/y"])
        XCTAssertEqual(reader.entries.map { $0.formatSpecific["skippedDuplicates"] }, ["2", nil, "1", nil, "1", nil, nil])
        XCTAssertEqual(reader.entries.map(\.pathComponents),
                       [["a"], ["a", "..namedfork", "rsrc"], ["dir"], ["link"], ["dir", "x"], ["dir", "sub"], ["dir", "sub", "y"]])
        XCTAssertEqual(reader.entries.map { String(decoding: $0.rawName.bytes, as: UTF8.self) }, reader.entries.map(\.name))
        XCTAssertEqual(reader.entries.map(\.index), Array(0..<7))
        let bodies: [Data] = [Data([1]), Data([2]), Data(), Data(), Data([5]), Data(), Data([6])]
        XCTAssertEqual(try reader.entries.map { try reader.read($0) }, bodies)
    }

    /// link の検査は、ISO では残す entry を見つけた順に、UDF では全 entry の名前を検査した後に行う。
    func testLinkErrorsKeepTheirOrderAmongNameErrors() throws {
        let limits = ReaderOptions(limits: ReadLimits(maxPathComponentCount: 3))
        func link(_ name: String) -> UDFImageBuilder.Item { .symlink(name, "a/b/c/d") }
        let cases: [(items: [UDFImageBuilder.Item], error: KaitoError)] = [
            (items: [link("deep")], error: .limitExceeded("udf link component count")),
            (items: [link("deep"), .file("..", .inline([]))], error: .malformed("udf name")),
            (items: [.symlink("null", "a\0b"), link("deep")], error: .malformed("udf link")),
        ]
        for (items, expected) in cases {
            XCTAssertThrowsError(try ArchiveReader.open(source: UDFImageBuilder(length: 100, items: items).source, options: limits)) {
                XCTAssertEqual($0 as? KaitoError, expected)
            }
        }
        // 捨てる重複の link は見ない。
        let kept = UDFImageBuilder(length: 100, items: [.symlink("same", "a"), link("same")])
        XCTAssertEqual(try ArchiveReader.open(source: kept.source, options: limits).entries.map { $0.formatSpecific["linkPath"] }, ["a"])

        func rock(_ name: String, components: Int) -> [UInt8] {
            var link: [UInt8] = [0]
            for _ in 0..<components { link += [0, 1, 97] }
            var bytes = B.nm(name)
            bytes += B.px(0o120777)
            bytes += B.su("SL", link)
            return bytes
        }
        func image(_ links: [(String, Int)]) -> Data {
            var builder = B()
            var records: [[UInt8]] = []
            for (index, link) in links.enumerated() {
                records.append(builder.file("L\(index)", payload: [], su: rock(link.0, components: link.1)))
            }
            builder.root(records, systemUse: B.sp())
            return builder.data
        }
        XCTAssertThrowsError(try ArchiveReader.open(data: image([("deep", 4), ("..", 1)]), options: limits)) {
            XCTAssertEqual($0 as? KaitoError, .limitExceeded("iso link component count"))
        }
        XCTAssertThrowsError(try ArchiveReader.open(data: image([("..", 1), ("deep", 4)]), options: limits)) {
            XCTAssertEqual($0 as? KaitoError, .malformed("iso name"))
        }
        let reader = try ArchiveReader.open(data: image([("same", 2), ("same", 4)]), options: limits)
        XCTAssertEqual(reader.entries.map { $0.formatSpecific["linkPath"] }, ["a/a"])
        XCTAssertEqual(reader.entries.map { $0.formatSpecific["skippedOlderVersions"] }, ["1"])
    }

    /// `maxTotalMetadataSize` を、超過した合計まで一つずつ上げて開き直すと、加算の途中の合計がすべて誤りの文言に現れる。
    /// 加算の回数・順序・量のどれが変わっても、この並びが変わる。
    private static func chargeTrace(_ image: Image) throws -> [UInt64] {
        var trace: [UInt64] = []
        while true {
            let limit = trace.last ?? 0
            do {
                _ = try formatReader(image, options: ReaderOptions(limits: ReadLimits(maxTotalMetadataSize: limit)))
                return trace
            } catch KaitoError.limitExceeded(let reason) {
                let words = reason.split(separator: " ")
                guard words.count == 5, words[0] == "size", words[4] == "\(limit)", let total = UInt64(words[1]), total > limit else {
                    throw KaitoError.limitExceeded("unexpected: \(reason)")
                }
                trace.append(total)
            }
        }
    }

    func testMetadataBudgetChargesKeepTheirSequence() throws {
        let golden: [String: (count: Int, total: UInt64, sha: String)] = [
            "iso/joliet.iso": (19, 12664, "8a4e248e20771ac694e2b7c115aeed869a1ce4167d761beede92e06072aa7e5f"),
            "iso/rr-joliet.iso": (15, 7994, "f367c4a4cb5de7e3ca55cd76807e586f9670f865367677903758b3d0a776f574"),
            "iso/zisofs-32k.iso": (17, 8585, "a0cb98c483eb5a101d4869adb1682b274f62b5d59cb50f317b3839e69bfc5933"),
            "udf/hybrid102.iso": (41, 28451, "1e7506b1523c2822510831c605e51c87821f0bea18ad48ffb1c4f02003a1edd8"),
            "udf/pure150.iso": (41, 28451, "1e7506b1523c2822510831c605e51c87821f0bea18ad48ffb1c4f02003a1edd8"),
            "udf/udf201-512.img": (43, 17802, "a7980ab9182f89dab88defc92089e6e4401499a572d45659a083169bba15a1e2"),
            "udf/udf260-meta.img": (43, 34062, "a4cc55fd6bc20b4805aab5dfbf059772146e7957b1fbbf0aef17b10c3b3f7966"),
            "udf/sparable150-relocated.iso": (41, 28515, "3e64d7d40043f0d90072b7891d02938c11adffe8d07be93b96236d6eaae5029e"),
            "udf/vat2x.iso": (42, 30763, "fc4dfa5c3f0186c7f3760f4683286e167f0a0dea2cccd6194eba74455adf7c38"),
            "multi-extent.iso": (5, 3282, "b201122b32c343d9f90814b0321a8f6fc118d84bebc4ad954af966ae46072fc8"),
            "mixed.udf": (28, 18050, "39b8b89cfa82980f823e89aac7fe27b4422bab7549432dc1c08a5d3fd3b9b27d"),
            "duplicated.iso": (25, 17778, "7be2b2bcce5fa8e47465e591cc870f0271a91fdd4b88960983bcf3253931bd8c"),
            "duplicated.udf": (50, 25972, "2a0e338aa01850b64ec7eb93269f400960be4b9b4da147abfe778fcd6e009c8c"),
        ]
        var images = try Self.images().filter { !$0.name.hasPrefix("bincue/") }
        images.append((name: "duplicated.iso", format: .iso, source: DataByteSource(Self.duplicatedISO())))
        images.append((name: "duplicated.udf", format: .udf, source: Self.duplicatedUDF().source))
        for image in images {
            let trace = try Self.chargeTrace(image)
            let text = trace.map { String($0) }.joined(separator: ",")
            let sha = Data(text.utf8).sha256Hex
            guard let expected = golden[image.name] else {
                XCTFail("no golden for \(image.name)")
                continue
            }
            XCTAssertEqual(trace.count, expected.count, image.name)
            XCTAssertEqual(trace.last, expected.total, image.name)
            XCTAssertEqual(sha, expected.sha, image.name)
        }
    }

    // MARK: - 計測

    private typealias ProbeImage = (name: String, entries: Int, source: any ByteSource)

    /// 100 directory × 1,000 file の ISO 9660。一つの directory は 24 sector に収まる。
    private static func largeISO() -> any ByteSource {
        var iso = B(sectors: 2_500)
        var directories: [[UInt8]] = []
        for index in 0..<100 {
            directories.append(B.record(Array("DIR\(index)".utf8), lba: UInt32(30 + index * 24), length: 49_152, flags: 2))
        }
        iso.root(directories, length: 8_192)
        var files: [[UInt8]] = []
        for index in 1_000..<2_000 { files.append(B.record(Array("FILE\(index).TXT;1".utf8), lba: 2_490, length: 7)) }
        for index in 0..<100 { iso.directory(UInt32(30 + index * 24), files) }
        return DataByteSource(iso.data)
    }

    /// 50 directory × 1,000 file の UDF。本文は ICB の中に置く。
    private static func largeUDF() -> any ByteSource {
        var files: [UDFImageBuilder.Item] = []
        for index in 0..<1_000 { files.append(.file("file\(index).txt", .inline([UInt8(index % 251)]))) }
        var directories: [UDFImageBuilder.Item] = []
        for index in 0..<50 { directories.append(.directory("dir\(index)", files)) }
        return UDFImageBuilder(length: 120_000, items: directories).source
    }

    /// `count` 個の、`blocks` block ずつ続けて置いた file。
    private static func largeFiles(_ count: UInt32, blocks: UInt32) -> [UDFImageBuilder.Item] {
        var items: [UDFImageBuilder.Item] = []
        for index in 0..<count {
            let extent = UDFImageBuilder.Extent(block: 1_000 + index * blocks, length: blocks * 2_048)
            items.append(.file("file\(index)", .extents([extent])))
        }
        return items
    }

    private static func probeImages() -> [ProbeImage] {
        // 8 GiB の sparable partition。1,024 packet を等間隔に再配置する。
        var table: [(original: UInt32, mapped: UInt32)] = []
        for index in 0..<UInt32(1_024) { table.append((original: index * 4_096, mapped: 4_195_328 + index * 32)) }
        let sparable = UDFImageBuilder(.sparable(packet: 32, table: table), length: 4_194_304, spareSectors: 40_000,
                                       items: largeFiles(16, blocks: 262_000))
        // 1,048,576 entry の VAT。64 block ごとに一つ離れた block へ移る。
        var blocks: [UInt32] = []
        for block in 0..<UInt32(1_048_576) { blocks.append(block % 64 == 63 ? 1_050_000 + block / 64 : block) }
        let virtual = UDFImageBuilder(.virtual(blocks), length: 1_100_000, items: largeFiles(4, blocks: 261_000))
        // 5,300 block の run を 200 個持つ metadata file。
        var runs: [UDFImageBuilder.Run] = []
        for index in 0..<UInt32(200) { runs.append((physical: 2 + index * 5_400, blocks: 5_300)) }
        let metadata = UDFImageBuilder(.metadata(runs: runs, mirror: []), length: 1_100_000, items: largeFiles(4, blocks: 262_000))
        return [("iso_100k", 100_100, largeISO()), ("udf_50k", 50_050, largeUDF()), ("sparable_8g", 16, sparable.source),
                ("virtual_2g", 4, virtual.source), ("metadata_2g", 4, metadata.source)]
    }

    func testScaleProbe() throws {
        guard ProcessInfo.processInfo.environment["KAITOKIT_ISO_UDF_SCALE_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_ISO_UDF_SCALE_PROBE=1 to measure ISO and UDF open and reopen")
        }
        func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1e3 + Double(duration.components.attoseconds) / 1e15
        }
        for image in Self.probeImages() {
            // open が読む回数と byte 数（header の読み方の probe）。
            let counting = CallCountingByteSource(image.source)
            XCTAssertEqual(try ArchiveReader.open(source: counting).entries.count, image.entries, image.name)
            print("KAITOKIT-PROBE\tiso-udf\t\(image.name)\topen_reads\t\(counting.readCount)\tbytes\t\(counting.readBytes)\tentries\t\(image.entries)")
            var samples: [String: [Double]] = [:]
            // 最初の一回は暖機として捨てる。
            for round in 0..<10 {
                let start = ContinuousClock.now
                let reader = try ArchiveReader.open(source: image.source)
                let opened = ContinuousClock.now
                let reopened = try reader.reopen()
                let end = ContinuousClock.now
                XCTAssertEqual(reopened.entries.count, image.entries, image.name)
                guard round > 0 else { continue }
                samples["open", default: []].append(milliseconds(start.duration(to: opened)))
                samples["reopen", default: []].append(milliseconds(opened.duration(to: end)))
            }
            for metric in ["open", "reopen"] {
                let values = try XCTUnwrap(samples[metric]).sorted()
                let result = String(format: "%.3f\tmin\t%.3f", values[values.count / 2], values[0])
                print("KAITOKIT-PROBE\tiso-udf\t\(image.name)\t\(metric)\tms\t\(result)")
            }
        }
    }
}
