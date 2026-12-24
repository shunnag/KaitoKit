import Foundation
import Synchronization
@testable import KaitoKit
import XCTest

/// RPM・複合 file（CFB）・Mac の wrapper（MacBinary / AppleSingle / BinHex 4）の `reopen()` が、同じ options で新しく開いた
/// reader と区別できないこと。一覧・本文・誤りを比べ、解析済みの一覧を共有する形式では入力を読まないことも確かめる。
///
/// KAITOKIT_RPM_CFB_MAC_REOPEN_PROBE=1 で、合成した大きな書庫の open と reopen の時間を `KAITOKIT-PROBE` 行で出す（無ければ skip）。
final class RpmCFBMacWrapperReopenSharingTests: XCTestCase {
    private struct Fixture {
        let name: String
        let format: ArchiveFormat
        let bytes: Data
        /// AppleSingle の、file 名から付ける名前に使う。
        var hint: String?
        var options = ReaderOptions()
        /// reopen が入力も展開済みの payload も読み直さない形式。
        let sharesIndex: Bool
    }

    /// 本文か、形式が投げた誤り。
    private enum Outcome: Equatable, Sendable {
        case bytes(Data)
        case failure(KaitoError)

        init(_ body: () throws -> Data) throws {
            do { self = .bytes(try body()) } catch let error as KaitoError { self = .failure(error) }
        }

        var error: KaitoError? {
            if case .failure(let error) = self { error } else { nil }
        }

        var isLimitExceeded: Bool {
            if case .failure(.limitExceeded) = self { true } else { false }
        }
    }

    // MARK: - RPM

    private static let rpmSharesIndex = false

    private static func rpm(_ variant: String) throws -> Data { try TestFixtures.base64("container/rpm-\(variant).rpm") }

    /// `rpm` の header の後ろを `payload` に替えた package。
    private static func replacingPayload(of rpm: Data, with payload: Data) throws -> Data {
        let header = try RpmHeader(source: DataByteSource(data: rpm), limits: ReadLimits())
        return Data(rpm.prefix(Int(header.payloadStart))) + payload
    }

    /// 記録された SHA-256 と本文が一つの entry だけ合わない、圧縮していない 07070X の payload。
    private static func damagedStrippedRpm() throws -> Data {
        let bytes = try rpm("stripped-v6-gzip")
        let header = try RpmHeader(source: DataByteSource(data: bytes), limits: ReadLimits())
        let compressed = try ArchiveReader.open(data: Data(bytes.dropFirst(Int(header.payloadStart))))
        var payload = try compressed.read(compressed.entries[0])
        let reader = try ArchiveReader.open(data: bytes)
        let largest = try XCTUnwrap(reader.entries.max { ($0.uncompressedSize ?? 0) < ($1.uncompressedSize ?? 0) })
        let body = try XCTUnwrap(payload.range(of: reader.read(largest)))
        payload[body.lowerBound] ^= 1
        return try replacingPayload(of: bytes, with: payload)
    }

    /// 宣言の無い名前と、最後の member の本文が途中で切れた cpio。
    private static func cutCpio() throws -> Data {
        var builder = CpioArchiveBuilder()
        let name = try XCTUnwrap("日本語の表紙.txt".data(using: .shiftJIS))
        builder.record(payload: [1, 2, 3, 4, 5], nameBytes: Array(name) + [0])
        builder.record("cut", payload: [3, 4, 5, 6], declaredSize: 100)
        return builder.data
    }

    private static func rpmFixtures() throws -> [Fixture] {
        // 中の cpio を公開する物、07070X を file 一覧と組にする物。
        let variants = ["gzip", "xz", "bzip2", "none", "zstd", "src", "v6", "stripped-v4-gzip", "stripped-v6-gzip", "stripped-v6-zstd"]
        var fixtures: [Fixture] = []
        for variant in variants {
            fixtures.append(Fixture(name: "rpm-\(variant)", format: .rpm, bytes: try rpm(variant), sharesIndex: rpmSharesIndex))
        }
        let blob = Data("not a cpio archive".utf8)
        fixtures += [
            Fixture(name: "rpm-stripped-damaged", format: .rpm, bytes: try damagedStrippedRpm(), sharesIndex: rpmSharesIndex),
            Fixture(name: "rpm-cut", format: .rpm, bytes: try replacingPayload(of: rpm("none"), with: cutCpio()),
                    options: ReaderOptions(recoverDamagedArchives: true), sharesIndex: rpmSharesIndex),
            // payload をそのまま一つの file として公開する物。
            Fixture(name: "rpm-blob", format: .rpm, bytes: try replacingPayload(of: rpm("none"), with: blob), sharesIndex: rpmSharesIndex),
            Fixture(name: "rpm-blob-gzip", format: .rpm,
                    bytes: try replacingPayload(of: rpm("gzip"), with: CompressedTarFramingTestSupport.gzip(blob).data),
                    sharesIndex: rpmSharesIndex),
        ]
        return fixtures
    }

    // MARK: - 複合 file

    private static let cfbSharesIndex = false

    /// 大きい stream の FAT の chain と、小さい stream の mini FAT の chain を、最初の sector で切った v3.cfb。
    /// 一覧は作れるので、誤りは本文を読むときに出る。
    private static func brokenCFB() throws -> Data {
        var bytes = [UInt8](try TestFixtures.gzipBase64("cfb/v3.cfb"))
        let header = try CFBHeader(bytes)
        func offset(_ sector: UInt32) -> Int { (Int(sector) + 1) * header.sectorSize }
        // この fixture の directory の chain は連続している。
        let directory = offset(header.firstDirectorySector)
        func stream(_ sizes: Range<UInt64>) throws -> CFBDirectoryEntry {
            for position in stride(from: directory, to: bytes.count - CFBDirectoryEntry.size, by: CFBDirectoryEntry.size) {
                let entry = try CFBDirectoryEntry(bytes, position, majorVersion: header.majorVersion)
                if entry.type == .stream, sizes.contains(entry.size) { return entry }
            }
            throw KaitoError.notFound("cfb stream")
        }
        func put(_ value: UInt32, at position: Int) {
            for index in 0..<4 { bytes[position + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
        }
        let large = Int(try stream(4_096..<UInt64.max).startSector), small = Int(try stream(65..<4_096).startSector)
        put(CFBHeader.endOfChain, at: offset(header.headerDIFAT[large / 128]) + large % 128 * 4)
        XCTAssertLessThan(small, 128)
        put(CFBHeader.freeSector, at: offset(header.firstMiniFATSector) + small * 4)
        return Data(bytes)
    }

    private static func cfbFixtures() throws -> [Fixture] {
        var fixtures: [Fixture] = []
        for name in ["v3.cfb", "v3-interleaved.cfb", "v4.cfb", "v3-difat.cfb", "msi-names.cfb"] {
            fixtures.append(Fixture(name: name, format: .compoundFile, bytes: try TestFixtures.gzipBase64("cfb/\(name)"),
                                    sharesIndex: cfbSharesIndex))
        }
        fixtures.append(Fixture(name: "cfb-broken", format: .compoundFile, bytes: try brokenCFB(), sharesIndex: cfbSharesIndex))
        return fixtures
    }

    // MARK: - Mac の wrapper

    private static let macWrapperSharesIndex = false

    /// Real Name entry の無い AppleSingle。
    private static func namelessAppleSingle() throws -> Data {
        var bytes = [UInt8](try TestFixtures.base64("macwrappers/readme.txt.as"))
        for offset in stride(from: 26, to: 26 + 12 * 5, by: 12) where bytes[offset..<offset + 4].elementsEqual([0, 0, 0, 3]) {
            bytes[offset + 3] = 0
        }
        return Data(bytes)
    }

    private static func macWrapperFixtures() throws -> [Fixture] {
        let files: [(name: String, format: ArchiveFormat)] = [
            (name: "readme.txt.bin", format: .macBinary), (name: "kanji.bin", format: .macBinary), (name: "noresource.bin", format: .macBinary),
            (name: "readme.txt.as", format: .appleSingle), (name: "readme-le.txt.as", format: .appleSingle),
            (name: "readme.txt.hqx", format: .binHex),
        ]
        var fixtures: [Fixture] = []
        for file in files {
            fixtures.append(Fixture(name: file.name, format: file.format, bytes: try TestFixtures.base64("macwrappers/\(file.name)"),
                                    sharesIndex: macWrapperSharesIndex))
        }
        fixtures.append(Fixture(name: "nameless.as", format: .appleSingle, bytes: try namelessAppleSingle(), hint: "archive.as",
                                sharesIndex: macWrapperSharesIndex))
        return fixtures
    }

    // MARK: - 新しく開いた reader との比較

    private static func fixtures() throws -> [Fixture] { try rpmFixtures() + cfbFixtures() + macWrapperFixtures() }

    private static func open(_ fixture: Fixture, options: ReaderOptions, source: (any ByteSource)? = nil) throws -> ArchiveReader {
        try ArchiveReader.open(source: source ?? DataByteSource(data: fixture.bytes),
                               sourceURL: fixture.hint.map { URL(fileURLWithPath: "/\($0)") }, options: options)
    }

    /// 全 entry の本文か誤り。
    private static func contents(_ reader: ArchiveReader) throws -> [Outcome] {
        try reader.entries.map { entry in try Outcome { try reader.read(entry) } }
    }

    private func assertSame(_ reopened: ArchiveReader, _ fresh: ArchiveReader, _ label: String) throws {
        XCTAssertEqual(reopened.format, fresh.format, label)
        XCTAssertEqual(reopened.entries, fresh.entries, label)
        XCTAssertEqual(reopened.nameCodec, fresh.nameCodec, label)
        XCTAssertEqual(reopened.maximumTotalOutputSize, fresh.maximumTotalOutputSize, label)
        XCTAssertEqual(try Self.contents(reopened), try Self.contents(fresh), label)
    }

    func testFixturesCoverEveryKindOfListingAndTheErrorsOfReading() throws {
        var readers: [String: ArchiveReader] = [:]
        for fixture in try Self.fixtures() {
            let reader = try Self.open(fixture, options: fixture.options)
            XCTAssertEqual(reader.format, fixture.format, fixture.name)
            readers[fixture.name] = reader
        }
        func failures(_ name: String) throws -> [KaitoError] { try Self.contents(XCTUnwrap(readers[name])).compactMap(\.error) }
        let damaged = try XCTUnwrap(readers["rpm-stripped-damaged"])
        let largest = try XCTUnwrap(damaged.entries.max { ($0.uncompressedSize ?? 0) < ($1.uncompressedSize ?? 0) })
        XCTAssertEqual(try failures("rpm-stripped-damaged"), [.checksumMismatch(entry: largest.index)])
        let broken = try failures("cfb-broken")
        XCTAssertEqual(broken.count, 2)
        XCTAssertTrue(broken.contains(.truncated) && broken.contains(.malformed("cfb mini chain")), "\(broken)")
        XCTAssertEqual(readers["rpm-cut"]?.entries.map(\.isIncomplete), [false, true])
        XCTAssertEqual(readers["rpm-cut"]?.nameEncoding, .shiftJIS)
        XCTAssertEqual(readers["rpm-blob"]?.entries.map(\.name), ["kaitotest.cpio"])
        XCTAssertEqual(readers["rpm-blob-gzip"]?.entries.map(\.name), ["kaitotest.cpio.gz"])
        XCTAssertEqual(readers["kanji.bin"]?.nameEncoding, .shiftJIS)
        XCTAssertEqual(readers["nameless.as"]?.entries.first?.name, "archive")
    }

    func testReopenEqualsAFreshOpenForEveryExecutionOption() throws {
        for fixture in try Self.fixtures() {
            let source = CountingByteSource(DataByteSource(data: fixture.bytes))
            let primary = try Self.open(fixture, options: fixture.options, source: source)
            let first = try Self.contents(primary)
            for (threads, latency, memory) in [(1, InputLatency.low, UInt64(0)), (4, .high, 8 << 20), (4, .automatic, 64 << 20)] {
                let label = "\(fixture.name) threads=\(threads) latency=\(latency)"
                var options = fixture.options
                options.decodeThreads = threads
                options.inputLatency = latency
                options.limits.parallelDecodeMemory = memory
                source.reset()
                let reopened = try primary.reopen(options: options)
                XCTAssertEqual(source.bytesRead == 0, fixture.sharesIndex, "\(label): \(source.bytesRead) bytes")
                try assertSame(reopened, Self.open(fixture, options: options), label)
                source.reset()
                let again = try reopened.reopen()
                XCTAssertEqual(source.bytesRead == 0, fixture.sharesIndex, "\(label): \(source.bytesRead) bytes")
                XCTAssertEqual(again.entries, primary.entries, label)
                XCTAssertEqual(try Self.contents(again), first, label)
            }
            XCTAssertEqual(try Self.contents(primary), first, fixture.name)
        }
    }

    /// 読み出しで初めて効く上限は、reopen した reader でも同じ誤りになる。BinHex は同じ上限を open で使うので、次の test で見る。
    func testReopenKeepsLimitsThatOnlyReadingCanExceed() throws {
        for fixture in try Self.fixtures() where fixture.format != .binHex {
            var options = fixture.options
            options.limits.maxInMemorySize = 3
            let primary = try Self.open(fixture, options: options)
            let expected = try Self.contents(Self.open(fixture, options: options))
            XCTAssertTrue(expected.contains(where: \.isLimitExceeded), fixture.name)
            XCTAssertEqual(try Self.contents(primary.reopen()), expected, fixture.name)
            options.decodeThreads = 2
            XCTAssertEqual(try Self.contents(primary.reopen(options: options)), expected, fixture.name)
        }
    }

    /// 形式が解析に使う、共通でない上限。
    private static func parsingLimits(_ format: ArchiveFormat) -> [(String, (inout ReadLimits) -> Void)] {
        switch format {
        case .rpm: [("maxMetadataRecordCount", { $0.maxMetadataRecordCount = 1 }), ("maxTotalMetadataSize", { $0.maxTotalMetadataSize = 1 })]
        case .compoundFile: [("maxMetadataRecordCount", { $0.maxMetadataRecordCount = 1 }), ("maxMetadataSize", { $0.maxMetadataSize = 1_024 })]
        case .appleSingle: [("maxMetadataRecordCount", { $0.maxMetadataRecordCount = 1 })]
        case .binHex: [("maxInMemorySize", { $0.maxInMemorySize = 3 })]
        default: []
        }
    }

    /// 解析の上限を書庫の必要量より下げると、新しい open は limitExceeded、reopen は入力を読まずに変更そのものを拒む。
    func testReopenRejectsLimitsBelowTheArchivesNeeds() throws {
        for fixture in try Self.fixtures() {
            let source = CountingByteSource(DataByteSource(data: fixture.bytes))
            let primary = try Self.open(fixture, options: fixture.options, source: source)
            let sizes = primary.entries.map { $0.uncompressedSize ?? 0 }
            let largest = try XCTUnwrap(sizes.max()), total = sizes.reduce(0, +)
            let changes: [(String, (inout ReadLimits) -> Void)] = [
                ("maxEntryCount", { $0.maxEntryCount = sizes.count - 1 }), ("maxEntrySize", { $0.maxEntrySize = largest - 1 }),
                ("maxTotalUncompressedSize", { $0.maxTotalUncompressedSize = total - 1 }),
            ]
            for (name, change) in changes + Self.parsingLimits(fixture.format) {
                var options = fixture.options
                change(&options.limits)
                XCTAssertThrowsError(try Self.open(fixture, options: options), "\(fixture.name) \(name)") {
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

    /// `ArchiveReader` を通さずに作った形式 reader。
    private static func formatReader(_ fixture: Fixture) throws -> any FormatReader {
        let source = DataByteSource(data: fixture.bytes)
        switch fixture.format {
        case .rpm: return try RpmReader(source: source, options: fixture.options)
        case .compoundFile: return try CFBReader(source: source, options: fixture.options)
        default:
            let prefix = try readByteRange(source: source, offset: 0, count: Int(min(source.length, 512)))
            let envelope = try XCTUnwrap(MacEnvelopeParser.unwrap(source: source, prefix: prefix, limits: fixture.options.limits))
            return try MacWrapperReader(envelope: envelope, format: fixture.format, options: fixture.options, fallbackFileName: fixture.hint)
        }
    }

    /// 共有した一覧からの stream も、呼出しごとの上限と entry の持ち主の検査を、開き直した reader と同じように当てる。
    func testReopenedFormatReaderAppliesTheLimitsOfEachStream() throws {
        var foreign: ArchiveEntry?
        for fixture in try Self.fixtures() {
            let fresh = try Self.formatReader(fixture)
            let shared = try fresh.reopened(options: fixture.options)
            XCTAssertEqual(shared != nil, fixture.sharesIndex, fixture.name)
            guard let shared else { continue }
            XCTAssertEqual(shared.format, fresh.format, fixture.name)
            XCTAssertEqual(shared.entries, fresh.entries, fixture.name)
            XCTAssertEqual(shared.nameCodec, fresh.nameCodec, fixture.name)
            func outcome(_ reader: any FormatReader, _ entry: ArchiveEntry, _ limits: ReadLimits) throws -> Outcome {
                try Outcome { try reader.stream(for: entry, limits: limits).readAll() }
            }
            var rejected = 0
            for entry in fresh.entries {
                let size = entry.uncompressedSize ?? 0
                for limit in [size, max(size, 1) - 1] {
                    let limits = ReadLimits(maxEntrySize: limit)
                    let expected = try outcome(fresh, entry, limits)
                    XCTAssertEqual(try outcome(shared, entry, limits), expected, "\(fixture.name) \(entry.name)")
                    if expected.isLimitExceeded { rejected += 1 }
                }
            }
            XCTAssertGreaterThan(rejected, 0, fixture.name)
            if let foreign {
                XCTAssertEqual(try outcome(shared, foreign, ReadLimits()), try outcome(fresh, foreign, ReadLimits()), fixture.name)
            }
            foreign = fresh.entries.last
        }
    }

    /// これらの形式は暗号を扱わない。現在の password は引き継ぐが、一覧も本文も変わらない。
    func testReopenCarriesTheCurrentPassword() throws {
        for fixture in try Self.fixtures() {
            let primary = try Self.open(fixture, options: fixture.options)
            primary.password = "current"
            let reopened = try primary.reopen()
            XCTAssertEqual(reopened.password, "current", fixture.name)
            var options = fixture.options
            options.password = "current"
            try assertSame(reopened, Self.open(fixture, options: options), fixture.name)
        }
    }

    private actor ReadingSession {
        let reader: ArchiveReader
        init(reader: sending ArchiveReader) { self.reader = reader }
        func contents() throws -> [Outcome] { try RpmCFBMacWrapperReopenSharingTests.contents(reader) }
    }

    /// 共有する状態は不変なので、reopen した reader は元の reader が消えた後も、並行に、同じ本文と誤りを返す。
    func testReopenedReadersOutliveTheOriginalAndReadConcurrently() async throws {
        for fixture in try Self.fixtures() {
            var sessions: [ReadingSession] = []
            let expected: [Outcome]
            do {
                let primary = try Self.open(fixture, options: fixture.options)
                expected = try Self.contents(primary)
                for _ in 0..<4 { sessions.append(ReadingSession(reader: try primary.reopen())) }
            }
            try await withThrowingTaskGroup(of: [Outcome].self) { group in
                for session in sessions { group.addTask { try await session.contents() } }
                for try await outcomes in group { XCTAssertEqual(outcomes, expected, fixture.name) }
            }
        }
    }

    /// 展開した payload を一時 file に置いた RPM。共有する reader は、元の書庫も一時 file も読まずに開き直す。
    func testStagedRpmPayloadIsReopenedWithoutReadingTheStagedFile() throws {
        for fixture in try Self.rpmFixtures() where ["rpm-gzip", "rpm-stripped-v6-gzip", "rpm-stripped-v6-zstd"].contains(fixture.name) {
            let options = ReaderOptions(limits: ReadLimits(inMemorySingleFileLimit: 0))
            let source = CountingByteSource(DataByteSource(data: fixture.bytes))
            let primary = try Self.open(fixture, options: options, source: source)
            let expected = try Self.contents(primary)
            let reads = Mutex(0)
            source.reset()
            let reopened = try FileByteSource.$testingDidRead.withValue({ _, _, _ in reads.withLock { $0 += 1 } }) {
                try primary.reopen().reopen()
            }
            XCTAssertEqual(reads.withLock { $0 } == 0, fixture.sharesIndex, fixture.name)
            XCTAssertEqual(source.bytesRead == 0, fixture.sharesIndex, fixture.name)
            XCTAssertEqual(reopened.entries, primary.entries, fixture.name)
            XCTAssertEqual(try Self.contents(reopened), expected, fixture.name)
        }
    }

    // MARK: - 計測

    /// 2 KiB の file を `count` 個持つ cpio を gzip で包んだ RPM。
    private static func largeRpm(_ count: Int) throws -> Data {
        var builder = CpioArchiveBuilder()
        var seed: UInt64 = 1
        for index in 0..<count {
            var body = [UInt8](repeating: 0, count: 2_048)
            for position in body.indices {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                body[position] = UInt8(seed >> 58) + 32
            }
            builder.record("./usr/share/probe/file\(index)", payload: body)
        }
        builder.record("TRAILER!!!", mode: 0)
        return try replacingPayload(of: rpm("gzip"), with: CompressedTarFramingTestSupport.gzip(builder.data).data)
    }

    /// 64 byte の stream を `count` 個、mini stream に置いた version 3 の複合 file。
    private static func largeCFB(_ count: Int) -> Data {
        let directory = (count + 4) / 4, mini = (count + 7) / 8, miniFAT = (count + 127) / 128
        let used = directory + mini + miniFAT, fat = (used + 126) / 127
        precondition(fat <= CFBHeader.headerDIFATEntries)
        var bytes = [UInt8](repeating: 0, count: (1 + used + fat) * 512)
        func put(_ value: UInt32, at offset: Int, width: Int = 4) {
            for index in 0..<width { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
        }
        bytes.replaceSubrange(0..<8, with: CFBHeader.signature)
        put(3, at: 26, width: 2); put(0xFFFE, at: 28, width: 2); put(9, at: 30, width: 2); put(6, at: 32, width: 2)
        put(UInt32(fat), at: 44); put(0, at: 48); put(4_096, at: 56)
        put(UInt32(directory + mini), at: 60); put(UInt32(miniFAT), at: 64); put(CFBHeader.endOfChain, at: 68)
        for index in 0..<CFBHeader.headerDIFATEntries {
            put(index < fat ? UInt32(used + index) : CFBHeader.freeSector, at: 76 + index * 4)
        }
        // directory、mini stream、mini FAT、FAT の順に置き、前の三つは連続した chain にする。
        let ends: Set<Int> = [directory - 1, directory + mini - 1, used - 1]
        for sector in 0..<(fat * 128) {
            let next: UInt32 = sector >= used + fat ? CFBHeader.freeSector
                : sector >= used ? CFBHeader.fatSector : ends.contains(sector) ? CFBHeader.endOfChain : UInt32(sector + 1)
            put(next, at: (1 + used) * 512 + sector * 4)
        }
        for index in 0..<(miniFAT * 128) {
            put(index < count ? CFBHeader.endOfChain : CFBHeader.freeSector, at: (1 + directory + mini) * 512 + index * 4)
        }
        for id in 0...count {
            let base = 512 + id * CFBDirectoryEntry.size
            let name = Array((id == 0 ? "Root Entry" : "stream\(id)").utf16)
            for (index, unit) in name.enumerated() { put(UInt32(unit), at: base + index * 2, width: 2) }
            put(UInt32((name.count + 1) * 2), at: base + 64, width: 2)
            bytes[base + 66] = id == 0 ? 5 : 2
            put(id > 0 && id < count ? UInt32(id + 1) : CFBHeader.noStream, at: base + 68)
            put(CFBHeader.noStream, at: base + 72)
            put(id == 0 ? 1 : CFBHeader.noStream, at: base + 76)
            put(id == 0 ? UInt32(directory) : UInt32(id - 1), at: base + 116)
            put(id == 0 ? UInt32(count * 64) : 64, at: base + 120)
            if id > 0 {
                let body = (1 + directory) * 512 + (id - 1) * 64
                for index in 0..<64 { bytes[body + index] = UInt8(truncatingIfNeeded: id &+ index) }
            }
        }
        return Data(bytes)
    }

    /// `repeats` は、短い reopen を一つの標本で繰り返す回数。
    private static func probeArchives() throws -> [(name: String, bytes: Data, entries: Int, repeats: Int)] {
        let fork = Data((0..<(8 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) })
        return [
            (name: "rpm_gzip_20k", bytes: try largeRpm(20_000), entries: 20_000, repeats: 1),
            (name: "cfb_30k", bytes: largeCFB(30_000), entries: 30_000, repeats: 1),
            (name: "cfb_300", bytes: largeCFB(300), entries: 300, repeats: 20),
            (name: "cfb_difat", bytes: try TestFixtures.gzipBase64("cfb/v3-difat.cfb"), entries: 0, repeats: 20),
            (name: "binhex_8m", bytes: StuffItWrapperTests.binHex(fork), entries: 2, repeats: 1),
            (name: "macbinary_8m", bytes: StuffItWrapperTests.macBinary(fork), entries: 2, repeats: 100),
        ]
    }

    func testScaleProbe() throws {
        guard ProcessInfo.processInfo.environment["KAITOKIT_RPM_CFB_MAC_REOPEN_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_RPM_CFB_MAC_REOPEN_PROBE=1 to measure RPM, CFB and Mac wrapper open and reopen; run in release")
        }
        func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1e3 + Double(duration.components.attoseconds) / 1e15
        }
        for archive in try Self.probeArchives() {
            let counting = CountingByteSource(DataByteSource(data: archive.bytes))
            let primary = try ArchiveReader.open(source: counting)
            if archive.entries > 0 { XCTAssertEqual(primary.entries.count, archive.entries, archive.name) }
            counting.reset()
            let shared = try primary.reopen()
            let reopenBytes = counting.bytesRead
            for entry in [primary.entries.first, primary.entries.last].compactMap({ $0 }) {
                XCTAssertEqual(try shared.read(entry), try primary.read(entry), archive.name)
            }
            print("KAITOKIT-PROBE\treopen\t\(archive.name)\tentries\t\(primary.entries.count)\tarchive_bytes\t\(archive.bytes.count)\treopen_bytes\t\(reopenBytes)")
            let source = DataByteSource(data: archive.bytes)
            var samples: [String: [Double]] = [:]
            // 最初の一回は暖機として捨てる。
            for round in 0..<10 {
                let start = ContinuousClock.now
                let reader = try ArchiveReader.open(source: source)
                let opened = ContinuousClock.now
                for _ in 0..<archive.repeats { XCTAssertEqual(try reader.reopen().format, reader.format) }
                let end = ContinuousClock.now
                guard round > 0 else { continue }
                samples["open", default: []].append(milliseconds(start.duration(to: opened)))
                samples["reopen", default: []].append(milliseconds(opened.duration(to: end)) / Double(archive.repeats))
            }
            for metric in ["open", "reopen"] {
                let values = try XCTUnwrap(samples[metric]).sorted()
                let result = String(format: "%.4f\tmin\t%.4f", values[values.count / 2], values[0])
                print("KAITOKIT-PROBE\treopen\t\(archive.name)\t\(metric)\tms\t\(result)")
            }
        }
    }
}
