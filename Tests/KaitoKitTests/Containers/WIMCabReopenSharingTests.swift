import Foundation
@testable import KaitoKit
import XCTest

/// WIM と CAB の reopen が解析済みの一覧を共有し、それでも同じ options で新しく開いた reader と一覧・本文・誤りで区別できないこと。
/// KAITOKIT_WIM_CAB_SCALE_PROBE=1 で、30,000 entry の WIM と CAB の open（読む回数と byte 数も）と reopen の時間を `KAITOKIT-PROBE` 行で出す。
/// KAITOKIT_WIM_CAB_SCALE_PROBE_DIR=<dir> は、同じ書庫を外の道具で測るために書き出す（どちらも無ければ skip）。
final class WIMCabReopenSharingTests: XCTestCase {
    private struct Fixture {
        let name: String
        let bytes: Data
        var options = ReaderOptions()
        var isCab: Bool { name.hasPrefix("cab") }
    }

    // MARK: - 書庫

    /// 読めない entry を含む WIM。resource の無い file、空の file、lookup table に無い hash を指す file、directory。
    private static func brokenWIM() throws -> Data {
        var builder = WIMImageBuilder(compression: .xpress, chunkSize: 4_096)
        builder.compressesMetadata = true
        let plain = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 13) })
        let chunks = stride(from: 0, to: plain.count, by: 4_096).map {
            WIMImageBuilder.xpressLiterals(plain[$0..<min(plain.count, $0 + 4_096)])
        }
        let packed = builder.add(WIMImageBuilder.Resource(chunks: chunks, plain: plain))
        let missing = builder.add(WIMImageBuilder.Resource(stored: Data("missing".utf8)))
        let damaged = builder.add(WIMImageBuilder.Resource(chunks: chunks, plain: Data(plain.reversed())))
        builder.file("packed.bin", resource: packed)
        builder.file("empty.txt", resource: nil)
        builder.directory("dir", files: [("missing.txt", missing), ("damaged.bin", damaged), ("packed.bin", packed)])
        var bytes = builder.build()
        // lookup table の二番目の hash を変え、"missing.txt" の resource を引けなくする。
        let header = try WIMHeader([UInt8](bytes.prefix(WIMHeader.size)))
        bytes[Int(header.lookupTable.offset) + WIMLookupEntry.size + 30] ^= 1
        return bytes
    }

    /// CFFOLDER の圧縮方式か最初の CFFILE の folder を書き換えた CAB。
    private static func patchedCab(_ variant: String, at field: Int, _ value: [UInt8]) throws -> Data {
        var bytes = try TestFixtures.base64("container/cab-\(variant).cab")
        let files = Int(LittleEndian.uint32([UInt8](bytes), at: 16))
        let offset = field < 0 ? 42 : files + field
        bytes.replaceSubrange(offset..<(offset + value.count), with: value)
        return bytes
    }

    private static func fixtures() throws -> [Fixture] {
        var fixtures: [Fixture] = []
        for name in ["stored", "xpress", "xpress-4k", "xpress-64k", "lzx", "lzx-raw", "two-images", "sevenzip-copy"] {
            fixtures.append(Fixture(name: "wim-\(name)", bytes: try TestFixtures.base64("wim/\(name).wim")))
        }
        fixtures.append(Fixture(name: "wim-broken", bytes: try brokenWIM()))
        for name in ["stored", "mszip", "reserve", "next", "multiblock", "utf8", "quantum"] {
            fixtures.append(Fixture(name: "cab-\(name)", bytes: try TestFixtures.base64("container/cab-\(name).cab")))
        }
        for name in ["verbatim-w15", "aligned-w16", "raw-w17", "raw-alignment", "mixed-blocks", "multi-folder", "e8-12345678"] {
            fixtures.append(Fixture(name: "cab-lzx-\(name)", bytes: try TestFixtures.base64("cab-lzx/\(name).cab")))
        }
        // 読めない方式、次の cabinet へ続く file、壊れた最後の block。
        fixtures.append(Fixture(name: "cab-method4", bytes: try patchedCab("mszip", at: -1, [4, 0])))
        fixtures.append(Fixture(name: "cab-continued", bytes: try patchedCab("mszip", at: 8, [0xFE, 0xFF])))
        var damaged = try TestFixtures.base64("container/cab-multiblock.cab")
        damaged[damaged.count - 1] ^= 1
        fixtures.append(Fixture(name: "cab-damaged", bytes: damaged))
        fixtures.append(Fixture(name: "cab-sfx", bytes: ZipTestSupport.makePEPrefix(count: 1_024) + (try TestFixtures.base64("container/cab-next.cab")),
                                options: ReaderOptions(scanForSFXInData: true)))
        return fixtures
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
        for fixture in try Self.fixtures() {
            let source = CountingByteSource(DataByteSource(data: fixture.bytes))
            let primary = try ArchiveReader.open(source: source, options: fixture.options)
            XCTAssertEqual(primary.format, fixture.isCab ? .cab : .wim, fixture.name)
            let first = contents(primary)
            for (threads, latency, memory) in [(1, InputLatency.low, UInt64(0)), (4, .high, 8 << 20), (4, .automatic, 64 << 20)] {
                let label = "\(fixture.name) threads=\(threads) latency=\(latency)"
                var options = fixture.options
                options.decodeThreads = threads
                options.inputLatency = latency
                options.limits.parallelDecodeMemory = memory
                source.reset()
                let reopened = try primary.reopen(options: options)
                XCTAssertEqual(source.bytesRead, 0, label)
                assertSame(reopened, try ArchiveReader.open(data: fixture.bytes, options: options), label)
                source.reset()
                let again = try reopened.reopen()
                XCTAssertEqual(source.bytesRead, 0, label)
                XCTAssertEqual(again.entries, primary.entries, label)
                XCTAssertEqual(contents(again), first, label)
            }
            XCTAssertEqual(contents(primary), first, fixture.name)
        }
    }

    /// 読み出しで初めて効く上限は、reopen した reader でも新しく開いた reader と同じ誤りになる。
    func testReopenKeepsLimitsThatOnlyReadingCanExceed() throws {
        let changes: [(name: String, change: (inout ReadLimits) -> Void)] = [
            ("maxInMemorySize", { $0.maxInMemorySize = 3 }), ("maxDictionarySize", { $0.maxDictionarySize = 4_095 }),
        ]
        for fixture in try Self.fixtures() {
            for (name, change) in changes {
                let label = "\(fixture.name) \(name)"
                var options = fixture.options
                change(&options.limits)
                let fresh: ArchiveReader
                do { fresh = try ArchiveReader.open(data: fixture.bytes, options: options) } catch {
                    // 圧縮した metadata は open で読む。
                    XCTAssertEqual(name, "maxDictionarySize", label)
                    XCTAssertFalse(fixture.isCab, label)
                    continue
                }
                let expected = contents(fresh)
                if name == "maxInMemorySize" {
                    XCTAssertTrue(expected.contains { if case .failure = $0 { true } else { false } }, label)
                }
                let primary = try ArchiveReader.open(data: fixture.bytes, options: options)
                XCTAssertEqual(contents(try primary.reopen()), expected, label)
                options.decodeThreads = 2
                XCTAssertEqual(contents(try primary.reopen(options: options)), expected, label)
            }
        }
    }

    /// 解析の上限を書庫の必要量より下げると、新しい open は limitExceeded、reopen は入力を読まずに変更そのものを拒む。
    func testReopenRejectsLimitsBelowTheArchivesNeeds() throws {
        let changes: [(name: String, change: (inout ReadLimits) -> Void)] = [
            ("maxEntryCount", { $0.maxEntryCount = 0 }), ("maxPathComponentCount", { $0.maxPathComponentCount = 0 }),
            ("maxMetadataSize", { $0.maxMetadataSize = 1 }), ("maxTotalMetadataSize", { $0.maxTotalMetadataSize = 40 }),
        ]
        for fixture in try Self.fixtures() {
            let source = CountingByteSource(DataByteSource(data: fixture.bytes))
            let primary = try ArchiveReader.open(source: source, options: fixture.options)
            for (name, change) in changes {
                var options = fixture.options
                change(&options.limits)
                XCTAssertThrowsError(try ArchiveReader.open(data: fixture.bytes, options: options), "\(fixture.name) \(name)") {
                    guard case .limitExceeded = $0 as? KaitoError else { return XCTFail("\(fixture.name) \(name): \($0)") }
                }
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
        for fixture in try Self.fixtures() where ["wim-lzx", "cab-mszip"].contains(fixture.name) {
            let primary = try ArchiveReader.open(data: fixture.bytes, options: fixture.options)
            primary.password = "current"
            let reopened = try primary.reopen()
            XCTAssertEqual(reopened.password, "current", fixture.name)
            var options = fixture.options
            options.password = "current"
            assertSame(reopened, try ArchiveReader.open(data: fixture.bytes, options: options), fixture.name)
        }
    }

    /// CAB の folder の復号器は reader ごとに持つ。途中まで読んだ stream は、reopen した reader の読み出しで無効にならない。
    func testReopenedReadersReadIndependently() throws {
        for fixture in try Self.fixtures() {
            let primary = try ArchiveReader.open(data: fixture.bytes, options: fixture.options)
            let expected = contents(primary)
            for (index, entry) in primary.entries.enumerated() {
                guard case .success(let whole) = expected[index], whole.count > 1 else { continue }
                let active = try primary.stream(entry)
                var head = [UInt8](repeating: 0, count: 1)
                XCTAssertEqual(try head.withUnsafeMutableBytes { try active.read(into: $0) }, 1)
                let reopened = try primary.reopen()
                XCTAssertEqual(contents(reopened), expected, fixture.name)
                XCTAssertEqual(Data(head) + (try active.readAll()), whole, "\(fixture.name) \(entry.name)")
            }
        }
    }

    // MARK: - 読む回数

    /// CFFILE の表は 16 KiB の窓を通して読み、file ごとには読まない。名前の先読みが窓の終わりを越えると、次の file のために
    /// 少し戻って読み直すので、回数は表の大きさを窓で割った数の二、三倍になる。
    func testCabFileTableIsReadThroughAWindow() throws {
        let counting = CallCountingByteSource(DataByteSource(Self.largeCab()))
        let reader = try CabReader(source: counting, options: ReaderOptions())
        XCTAssertEqual(reader.entries.count, 30_000)
        XCTAssertLessThan(counting.readCount, 30_000 / 100)
    }

    // MARK: - 計測

    /// 300 directory × 100 file。file ごとに一つの小さい resource を持つ。
    private static func largeWIM(compressesMetadata: Bool) -> Data {
        var builder = WIMImageBuilder(compression: compressesMetadata ? .xpress : .none)
        builder.compressesMetadata = compressesMetadata
        for directory in 0..<300 {
            var files: [(name: String, resource: Int?)] = []
            for file in 0..<100 {
                files.append((name: "file-\(file).txt",
                              resource: builder.add(WIMImageBuilder.Resource(stored: Data("\(directory)/\(file)".utf8)))))
            }
            builder.directory("directory-\(directory)", files: files)
        }
        return builder.build()
    }

    /// 32 KiB の stored block 一つを 30,000 個の file が分け合う。
    private static func largeCab() -> Data {
        var bytes = Array("MSCF".utf8) + [UInt8](repeating: 0, count: 32)
        bytes[24] = 3; bytes[25] = 1; bytes[26] = 1
        var files: [UInt8] = []
        for index in 0..<30_000 {
            files.appendLittleEndian(UInt32(1))
            files.appendLittleEndian(UInt32(index))
            files.appendLittleEndian(UInt16(0))
            files.appendLittleEndian(UInt16(0x5A21))
            files.appendLittleEndian(UInt16(0x6000))
            files.appendLittleEndian(UInt16(0x20))
            files += "directory-\(index / 100)\\file-\(index).txt".utf8
            files.append(0)
        }
        var folder: [UInt8] = []
        folder.appendLittleEndian(UInt32(44 + files.count))
        folder.appendLittleEndian(UInt16(1))
        folder.appendLittleEndian(UInt16(0))
        var block: [UInt8] = []
        block.appendLittleEndian(UInt32(0))
        block.appendLittleEndian(UInt16(32_768))
        block.appendLittleEndian(UInt16(32_768))
        block += (0..<32_768).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        var size: [UInt8] = [], offset: [UInt8] = [], count: [UInt8] = []
        size.appendLittleEndian(UInt32(44 + files.count + block.count))
        offset.appendLittleEndian(UInt32(44))
        count.appendLittleEndian(UInt16(30_000))
        bytes.replaceSubrange(8..<12, with: size)
        bytes.replaceSubrange(16..<20, with: offset)
        bytes.replaceSubrange(28..<30, with: count)
        return Data(bytes + folder + files + block)
    }

    private static func probeArchives() -> [(name: String, entries: Int, bytes: Data)] {
        [("wim_30k", 30_300, largeWIM(compressesMetadata: false)), ("wim_30k_xpress", 30_300, largeWIM(compressesMetadata: true)),
         ("cab_30k", 30_000, largeCab())]
    }

    func testScaleProbe() throws {
        guard ProcessInfo.processInfo.environment["KAITOKIT_WIM_CAB_SCALE_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_WIM_CAB_SCALE_PROBE=1 to measure WIM and CAB open and reopen; run in release")
        }
        func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1e3 + Double(duration.components.attoseconds) / 1e15
        }
        for archive in Self.probeArchives() {
            let counting = CallCountingByteSource(DataByteSource(archive.bytes))
            let primary = try ArchiveReader.open(source: counting)
            XCTAssertEqual(primary.entries.count, archive.entries, archive.name)
            print("KAITOKIT-PROBE\twim-cab\t\(archive.name)\topen_reads\t\(counting.readCount)\tbytes\t\(counting.readBytes)\tentries\t\(archive.entries)")
            counting.reset()
            XCTAssertEqual(try primary.reopen().entries.count, archive.entries, archive.name)
            print("KAITOKIT-PROBE\twim-cab\t\(archive.name)\treopen_reads\t\(counting.readCount)\tbytes\t\(counting.readBytes)")
            for threads in [1, 8] {
                var samples: [String: [Double]] = [:]
                // 最初の一回は暖機として捨てる。
                for round in 0..<12 {
                    let start = ContinuousClock.now
                    let reader = try ArchiveReader.open(data: archive.bytes, options: ReaderOptions(decodeThreads: threads))
                    let opened = ContinuousClock.now
                    let reopened = try reader.reopen()
                    let end = ContinuousClock.now
                    XCTAssertEqual(reopened.entries.count, archive.entries, archive.name)
                    guard round > 0 else { continue }
                    samples["open", default: []].append(milliseconds(start.duration(to: opened)))
                    samples["reopen", default: []].append(milliseconds(opened.duration(to: end)))
                }
                for metric in ["open", "reopen"] {
                    let values = try XCTUnwrap(samples[metric]).sorted()
                    let result = String(format: "%.3f\tmin\t%.3f", values[values.count / 2], values[0])
                    print("KAITOKIT-PROBE\twim-cab\t\(archive.name)\t\(metric)\tthreads\t\(threads)\tms\t\(result)")
                }
            }
        }
    }

    func testWriteProbeArchives() throws {
        guard let path = ProcessInfo.processInfo.environment["KAITOKIT_WIM_CAB_SCALE_PROBE_DIR"] else {
            throw XCTSkip("set KAITOKIT_WIM_CAB_SCALE_PROBE_DIR to write the probe archives")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for archive in Self.probeArchives() {
            let url = directory.appendingPathComponent(archive.name + (archive.name.hasPrefix("cab") ? ".cab" : ".wim"))
            try archive.bytes.write(to: url)
            print("KAITOKIT-PROBE\twim-cab\tarchive\t\(url.path)")
        }
    }
}
