import Foundation
import Synchronization
@testable import KaitoKit
import XCTest

/// cpio・ar・ARJ の reopen が解析済みの一覧を共有し、それでも同じ options で新しく開いた reader と区別できないこと。
/// 圧縮 cpio は展開済みの source を、RPM は中の cpio を通して同じことを確かめる。
final class CpioArArjReopenSharingTests: XCTestCase {
    private struct Fixture {
        let name: String
        let bytes: Data
        /// 圧縮 cpio は名前で中の形式を選ぶ。
        var hint: String?
        var options = ReaderOptions()
        /// reopen が入力を読まないことも確かめる書庫。
        var sharesIndex = true
    }

    // MARK: - 書庫

    private func cpio(_ variant: CpioArchiveBuilder.Variant) -> CpioArchiveBuilder {
        var builder = CpioArchiveBuilder()
        builder.record("dir", variant: variant, mode: 0o040755)
        builder.record("dir/first", payload: Array("first payload".utf8), variant: variant)
        builder.record("dir/link", payload: Array("first".utf8), variant: variant, mode: 0o120777)
        builder.record("hard", variant: variant, ino: 4, nlink: 2)
        builder.record("hard2", payload: [9, 8, 7], variant: variant, ino: 4, nlink: 2)
        builder.record("fifo", variant: variant, mode: 0o010600)
        builder.trailer(variant)
        builder.record("日本語.txt", payload: Array(repeating: 0x5A, count: 40_000), variant: variant)
        builder.trailer(variant)
        return builder
    }

    /// 最後の member の本文が途中で切れた cpio。
    private func cutCpio(_ variant: CpioArchiveBuilder.Variant, complete: Int) -> Data {
        var builder = CpioArchiveBuilder()
        for index in 0..<complete { builder.record("complete\(index)", payload: [1, 2], variant: variant) }
        builder.record("cut", payload: [3, 4, 5, 6], variant: variant, declaredSize: 100)
        return builder.data
    }

    private func gzip(_ bytes: Data) throws -> Data { try CompressedTarFramingTestSupport.gzip(bytes).data }

    private func zstd(_ bytes: Data) throws -> Data? {
        guard let tool = try ExternalTool.zstd.optionalPath() else { return nil }
        let directory = try TestFixtures.makeTemporaryDirectory(label: "reopen-zstd")
        defer { try? FileManager.default.removeItem(at: directory) }
        try bytes.write(to: directory.appendingPathComponent("plain"))
        try ZipTestSupport.checkedRun(tool, arguments: ["-q", "-o", "packed", "plain"], currentDirectory: directory)
        return try Data(contentsOf: directory.appendingPathComponent("packed"))
    }

    private func fixtures() throws -> [Fixture] {
        let recovering = ReaderOptions(recoverDamagedArchives: true)
        var fixtures = CpioArchiveBuilder.Variant.allCases.map { Fixture(name: "cpio-\($0)", bytes: cpio($0).data) }
        fixtures += [
            Fixture(name: "cpio-cut", bytes: cutCpio(.newc, complete: 2), options: recovering),
            Fixture(name: "cpio.gz", bytes: try gzip(cpio(.newc).data), hint: "/archive.cpio.gz"),
            Fixture(name: "cpgz-cut", bytes: try gzip(cutCpio(.odc, complete: 1)), hint: "/archive.cpgz", options: recovering),
            Fixture(name: "ar-sysv", bytes: try TestFixtures.base64("container/ar-sysv.a")),
            Fixture(name: "ar-names", bytes: try TestFixtures.base64("container/ar-names.a")),
            Fixture(name: "ar-cut", bytes: Data(try TestFixtures.base64("container/lib.a").dropLast(1_000)), options: recovering),
            Fixture(name: "ar-empty", bytes: ArArchiveBuilder().data),
            Fixture(name: "arj", bytes: try TestFixtures.base64("arj/basic.arj")),
            Fixture(name: "arj-nodata", bytes: try TestFixtures.base64("arj/nodata.arj")),
            Fixture(name: "arj-garbled", bytes: try TestFixtures.base64("arj/garbled.arj")),
            Fixture(name: "arj-sfx", bytes: try TestFixtures.base64("arj/sfx.exe"), options: ReaderOptions(scanForSFXInData: true)),
            // RPM も解析済みの一覧を共有する。入力を読まないことは RpmCFBMacWrapperReopenSharingTests が確かめ、ここでは結果だけを比べる。
            Fixture(name: "rpm-gzip", bytes: try TestFixtures.base64("container/rpm-gzip.rpm"), sharesIndex: false),
            Fixture(name: "rpm-zstd", bytes: try TestFixtures.base64("container/rpm-zstd.rpm"), sharesIndex: false),
        ]
        if let bytes = try zstd(cpio(.crc).data) { fixtures.append(Fixture(name: "cpio.zst", bytes: bytes, hint: "/archive.cpio.zst")) }
        return fixtures
    }

    private func open(_ fixture: Fixture, options: ReaderOptions, source: (any ByteSource)? = nil) throws -> ArchiveReader {
        try ArchiveReader.open(source: source ?? DataByteSource(data: fixture.bytes),
                               sourceURL: fixture.hint.map { URL(fileURLWithPath: $0) }, options: options)
    }

    // MARK: - 新しく開いた reader との比較

    /// 全 entry の本文か誤り。
    private func contents(_ reader: ArchiveReader) -> [ZipTestOutcome<Data>] {
        reader.entries.map { entry in ZipTestOutcome { try reader.read(entry) } }
    }

    private func assertSame(_ reopened: ArchiveReader, _ fresh: ArchiveReader, _ label: String) {
        XCTAssertEqual(reopened.format, fresh.format, label)
        XCTAssertEqual(reopened.entries, fresh.entries, label)
        XCTAssertEqual(reopened.nameCodec, fresh.nameCodec, label)
        XCTAssertEqual(reopened.maximumTotalOutputSize, fresh.maximumTotalOutputSize, label)
        XCTAssertEqual(contents(reopened), contents(fresh), label)
    }

    func testReopenEqualsAFreshOpenForEveryExecutionOption() throws {
        for fixture in try fixtures() {
            let source = CountingByteSource(DataByteSource(data: fixture.bytes))
            let primary = try open(fixture, options: fixture.options, source: source)
            let first = contents(primary)
            for (threads, latency, memory) in [(1, InputLatency.low, UInt64(0)), (4, .high, 8 << 20), (4, .automatic, 64 << 20)] {
                let label = "\(fixture.name) threads=\(threads) latency=\(latency)"
                var options = fixture.options
                options.decodeThreads = threads
                options.inputLatency = latency
                options.limits.parallelDecodeMemory = memory
                source.reset()
                let reopened = try primary.reopen(options: options)
                if fixture.sharesIndex { XCTAssertEqual(source.bytesRead, 0, label) }
                assertSame(reopened, try open(fixture, options: options), label)
                source.reset()
                let again = try reopened.reopen()
                if fixture.sharesIndex { XCTAssertEqual(source.bytesRead, 0, label) }
                XCTAssertEqual(again.entries, primary.entries, label)
                XCTAssertEqual(contents(again), first, label)
            }
            XCTAssertEqual(contents(primary), first, fixture.name)
        }
    }

    /// 読み出しで初めて効く上限は、reopen した reader でも同じ誤りになる。
    func testReopenKeepsLimitsThatOnlyReadingCanExceed() throws {
        for fixture in try fixtures() {
            var options = fixture.options
            options.limits.maxInMemorySize = 3
            let primary = try open(fixture, options: options)
            let expected = contents(try open(fixture, options: options))
            if fixture.name != "ar-empty" {
                XCTAssertTrue(expected.contains { if case .failure = $0 { true } else { false } }, fixture.name)
            }
            XCTAssertEqual(contents(try primary.reopen()), expected, fixture.name)
            options.decodeThreads = 2
            XCTAssertEqual(contents(try primary.reopen(options: options)), expected, fixture.name)
        }
    }

    /// 解析の上限を書庫の必要量より下げると、新しい open は limitExceeded、reopen は入力を読まずに変更そのものを拒む。
    func testReopenRejectsLimitsBelowTheArchivesNeeds() throws {
        let changes: [(String, (inout ReadLimits) -> Void)] = [
            ("maxEntryCount", { $0.maxEntryCount = 1 }), ("maxEntrySize", { $0.maxEntrySize = 1 }),
            ("maxTotalMetadataSize", { $0.maxTotalMetadataSize = 40 }),
            ("maxTotalUncompressedSize", { $0.maxTotalUncompressedSize = 1 }),
        ]
        for fixture in try fixtures() where fixture.name != "ar-empty" {
            let source = CountingByteSource(DataByteSource(data: fixture.bytes))
            let primary = try open(fixture, options: fixture.options, source: source)
            for (name, change) in changes {
                var options = fixture.options
                change(&options.limits)
                assertLimitExceeded { try open(fixture, options: options) }
                source.reset()
                XCTAssertThrowsError(try primary.reopen(options: options), "\(fixture.name) \(name)") {
                    XCTAssertEqual($0 as? KaitoError,
                                   .unsupportedMethod("reopen cannot change limits (only parallelDecodeMemory may change)"), fixture.name)
                }
                XCTAssertEqual(source.bytesRead, 0, fixture.name)
            }
        }
    }

    /// これらの形式は暗号を扱わない。現在の password は引き継ぐが、一覧も本文も変わらない。
    func testReopenCarriesTheCurrentPassword() throws {
        for fixture in try fixtures() {
            let primary = try open(fixture, options: fixture.options)
            primary.password = "current"
            let reopened = try primary.reopen()
            XCTAssertEqual(reopened.password, "current", fixture.name)
            var options = fixture.options
            options.password = "current"
            assertSame(reopened, try open(fixture, options: options), fixture.name)
        }
    }

    /// 途中まで読んだ stream は、後から reopen した reader の読み出しに影響されない。
    func testReopenedReadersReadIndependently() throws {
        let bytes = cutCpio(.newc, complete: 2)
        let primary = try ArchiveReader.open(data: bytes, options: ReaderOptions(recoverDamagedArchives: true))
        let active = try primary.stream(primary.entries[2])
        var head = [UInt8](repeating: 0, count: 1)
        XCTAssertEqual(try head.withUnsafeMutableBytes { try active.read(into: $0) }, 1)
        for _ in 0..<3 {
            let reopened = try primary.reopen()
            XCTAssertEqual(try reopened.read(reopened.entries[2]), try primary.read(primary.entries[2]))
        }
        XCTAssertEqual(try head + active.readAll(), try primary.read(primary.entries[2]))
    }

    // MARK: - 展開済みの圧縮 cpio

    /// 展開結果を一時 file に置いた圧縮 cpio は、元の書庫も一時 file も読み直さない。
    func testStagedCpioReopensWithoutReadingTheStagedFile() throws {
        let fixture = Fixture(name: "cpio.gz", bytes: try gzip(cpio(.newc).data), hint: "/archive.cpio.gz")
        let options = ReaderOptions(limits: ReadLimits(inMemorySingleFileLimit: 0))
        let source = CountingByteSource(DataByteSource(data: fixture.bytes))
        let primary = try open(fixture, options: options, source: source)
        let expected = contents(primary)
        let reads = Mutex(0)
        source.reset()
        let reopened = try FileByteSource.$testingDidRead.withValue({ _, _, _ in reads.withLock { $0 += 1 } }) {
            try primary.reopen().reopen()
        }
        XCTAssertEqual(reads.withLock { $0 }, 0)
        XCTAssertEqual(source.bytesRead, 0)
        XCTAssertEqual(reopened.entries, primary.entries)
        XCTAssertEqual(contents(reopened), expected)
        XCTAssertEqual(source.bytesRead, 0)
    }

    /// 展開結果の形式は名前が決めている。単独の file としては cpio と判定しない中身（完全な record が二つ無い欠けた binary cpio）
    /// でも、reopen は新しい open と同じ一覧になる。
    func testStagedCpioReopenDoesNotDetectTheFormatAgain() throws {
        let fixture = Fixture(name: "cpgz", bytes: try gzip(cutCpio(.binLittle, complete: 1)), hint: "/archive.cpgz",
                              options: ReaderOptions(recoverDamagedArchives: true))
        XCTAssertThrowsError(try ArchiveReader.open(data: cutCpio(.binLittle, complete: 1), options: fixture.options)) {
            XCTAssertEqual($0 as? KaitoError, .unsupportedFormat)
        }
        let primary = try open(fixture, options: fixture.options)
        XCTAssertEqual(primary.entries.map(\.isIncomplete), [false, true])
        assertSame(try primary.reopen(), try open(fixture, options: fixture.options), fixture.name)
    }
}
