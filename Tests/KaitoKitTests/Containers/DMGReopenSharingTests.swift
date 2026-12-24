import Foundation
import Synchronization
@testable import KaitoKit
import XCTest

/// DMG / HFS+ の reopen() が、同じ option で開き直した reader と同じ一覧・本文・誤りを返すことを確かめる。
///
/// KAITOKIT_DMG_SCALE_PROBE に HFS+ の disk image の path を入れると、その open と reopen の時間を KAITOKIT-PROBE 行で
/// 出す（無ければ skip）。
final class DMGReopenSharingTests: XCTestCase {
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

    private typealias Image = (name: String, data: Data)

    private static let udifNames = ["hfs-zlib.dmg", "hfs-bzip2.dmg", "hfs-lzfse.dmg", "hfs-lzma.dmg", "hfs-raw.dmg", "hfs-apm-zlib.dmg",
                                    "hfs-bare-zlib.dmg", "hfs-decmpfs.dmg"]

    /// UDIF の各圧縮形式、UDIF でない disk image、partition 表の無い volume。
    private static func hfsImages() throws -> [Image] {
        var images = try udifNames.map { (name: $0, data: try TestFixtures.gzipBase64("dmg/\($0)")) }
        let disk = try DMGReader.diskSource(for: DataByteSource(images[0].data), limits: ReadLimits())
        images.append((name: "raw disk", data: Data(try readByteRange(source: disk, offset: 0, count: Checked.toInt(disk.length)))))
        let items: [HFSVolumeBuilder.Item] = [.folder("Volume", id: 2, parent: 1), .folder("d", id: 16), .file("a", id: 17, parent: 16, size: 300),
                                              .file("b", id: 18, type: 0x5445_5854, size: 7, resource: 5)]
        images.append((name: "bare volume", data: HFSVolumeBuilder(catalog: [items.map(\.record)]).data()))
        return images
    }

    private static func outcomes(_ reader: ArchiveReader) throws -> [Outcome] {
        try reader.entries.map { entry in try Outcome { try reader.read(entry) } }
    }

    private static func options(threads: Int?, memory: UInt64?) -> ReaderOptions {
        var options = ReaderOptions(decodeThreads: threads)
        options.limits.parallelDecodeMemory = memory
        return options
    }

    // MARK: - 一致

    func testReopenMatchesAFreshOpen() throws {
        for image in try Self.hfsImages() {
            let primary = try ArchiveReader.open(data: image.data, options: Self.options(threads: 2, memory: nil))
            XCTAssertEqual(primary.format, .dmg, image.name)
            let expected = try Self.outcomes(primary)
            for (threads, memory) in [(1, nil), (16, nil), (16, 0), (4, 3 << 20), (nil, 8 << 20)] as [(Int?, UInt64?)] {
                let label = "\(image.name) threads \(String(describing: threads)) memory \(String(describing: memory))"
                let options = Self.options(threads: threads, memory: memory)
                let reopened = try primary.reopen(options: options)
                let fresh = try ArchiveReader.open(data: image.data, options: options)
                for reader in [reopened, fresh] {
                    XCTAssertEqual(reader.format, primary.format, label)
                    XCTAssertEqual(reader.entries, primary.entries, label)
                    XCTAssertEqual(reader.nameEncoding, primary.nameEncoding, label)
                    XCTAssertEqual(try Self.outcomes(reader), expected, label)
                }
                let again = try reopened.reopen()
                XCTAssertEqual(again.entries, primary.entries, label)
                XCTAssertEqual(try Self.outcomes(again), expected, label)
            }
            XCTAssertEqual(try Self.outcomes(primary), expected, image.name)
        }
    }

    /// ISO 9660 を包む UDIF は、中の reader が chunk cache を持つ disk を保持しているので、source から開き直す。
    func testReopenOfAnISOImageInsideUDIFMatchesAFreshOpen() throws {
        let primary = try ArchiveReader.open(data: TestFixtures.gzipBase64("dmg/iso-zlib.dmg"), options: Self.options(threads: 1, memory: nil))
        let expected = try Self.outcomes(primary)
        let reopened = try primary.reopen(options: Self.options(threads: 4, memory: 4 << 20))
        XCTAssertEqual(reopened.format, .dmg)
        XCTAssertEqual(reopened.entries, primary.entries)
        XCTAssertEqual(try Self.outcomes(reopened), expected)
    }

    // MARK: - 復号の状態

    /// 並列に復号するかは、開いた時でなく reopen の option で決まる。一覧を読み直すかどうかに依らないよう、reopen と本文の両方を数える。
    func testReopenUsesTheNewThreadCountAndMemory() throws {
        let data = try TestFixtures.gzipBase64("dmg/hfs-zlib.dmg")
        func submissions(_ reopen: () throws -> ArchiveReader) throws -> Int {
            let count = Mutex(0)
            try LeafDecodePool.$testingSubmission.withValue({ count.withLock { $0 += 1 } }) { _ = try Self.outcomes(reopen()) }
            return count.withLock { $0 }
        }
        for threads in [1, 16] {
            let primary = try ArchiveReader.open(data: data, options: Self.options(threads: threads, memory: nil))
            XCTAssertEqual(try submissions { try primary.reopen(options: Self.options(threads: 1, memory: nil)) }, 0)
            XCTAssertGreaterThan(try submissions { try primary.reopen(options: Self.options(threads: 16, memory: nil)) }, 0)
            XCTAssertEqual(try submissions { try primary.reopen(options: Self.options(threads: 16, memory: 0)) }, 0)
            XCTAssertEqual(try submissions { try primary.reopen(parallelDecodeMemory: 0) }, 0)
        }
        // 共有の予算は reopen した範囲のものを使う。
        let primary = try ArchiveReader.open(data: data, options: Self.options(threads: 16, memory: nil))
        XCTAssertEqual(try submissions {
            try ParallelDecodeMemoryBudget.$active.withValue(ParallelDecodeMemoryBudget(capacity: 0)) { try primary.reopen() }
        }, 0)
        XCTAssertGreaterThan(try submissions { try primary.reopen() }, 0)
    }

    // MARK: - 上限

    func testReopenAppliesTheLimitsOfAFreshOpen() throws {
        for image in try Self.hfsImages() {
            let source = CountingByteSource(DataByteSource(image.data))
            let primary = try ArchiveReader.open(source: source)
            let sizes = primary.entries.map { $0.uncompressedSize ?? 0 }
            let largest = try XCTUnwrap(sizes.max()), total = sizes.reduce(0, +)

            // 一覧は作れるが、最大の entry を memory へ読めない上限。
            let readable = ReaderOptions(limits: ReadLimits(maxInMemorySize: largest - 1))
            let expected = try Self.outcomes(ArchiveReader.open(data: image.data, options: readable))
            XCTAssertEqual(try Self.outcomes(ArchiveReader.open(data: image.data, options: readable).reopen()), expected, image.name)
            XCTAssertTrue(expected.contains(where: \.isLimitExceeded), image.name)

            // 一覧を作れない上限。開き直しでは limitExceeded、reopen では上限を変えられない。
            let rejecting: [ReadLimits] = [ReadLimits(maxEntryCount: sizes.count - 1), ReadLimits(maxEntrySize: largest - 1),
                                           ReadLimits(maxTotalUncompressedSize: total - 1), ReadLimits(maxMetadataSize: 1)]
            for limits in rejecting {
                let options = ReaderOptions(limits: limits)
                XCTAssertThrowsError(try ArchiveReader.open(data: image.data, options: options), image.name) {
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

    // MARK: - 独立

    /// 元の reader の読みかけの stream と、元の reader が無くなった後の reader。
    func testReopenedReaderIsIndependentOfThePrimary() throws {
        for image in try Self.hfsImages() where image.name != "bare volume" {
            var primary: ArchiveReader? = try ArchiveReader.open(data: image.data, options: Self.options(threads: 4, memory: nil))
            let expected = try Self.outcomes(XCTUnwrap(primary))
            let entries = try XCTUnwrap(primary).entries
            let index = try XCTUnwrap(entries.indices.first { entries[$0].kind == .file && (entries[$0].uncompressedSize ?? 0) > 10 })
            guard case .bytes(let whole) = expected[index] else { return XCTFail(image.name) }
            let active = try XCTUnwrap(primary).stream(entries[index])
            var head = [UInt8](repeating: 0, count: 5)
            XCTAssertEqual(try head.withUnsafeMutableBytes { try active.read(into: $0) }, 5, image.name)
            let reopened = try XCTUnwrap(primary).reopen()
            XCTAssertEqual(try Self.outcomes(reopened), expected, image.name)
            XCTAssertEqual(Data(head) + (try active.readAll()), whole, image.name)
            primary = nil
            XCTAssertEqual(try Self.outcomes(reopened), expected, image.name)
        }
    }

    func testReopenedReadersDecodeConcurrently() async throws {
        for image in try Self.hfsImages() {
            let primary = try ArchiveReader.open(data: image.data)
            let expected = try Self.outcomes(primary)
            var sessions: [ReadingSession] = []
            for index in 0..<6 { sessions.append(ReadingSession(reader: try primary.reopen(options: Self.options(threads: 1 + index, memory: nil)))) }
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
        func outcomes() throws -> [Outcome] { try DMGReopenSharingTests.outcomes(reader) }
    }

    // MARK: - 計測

    func testScaleProbe() throws {
        guard let path = ProcessInfo.processInfo.environment["KAITOKIT_DMG_SCALE_PROBE"], !path.isEmpty else {
            throw XCTSkip("set KAITOKIT_DMG_SCALE_PROBE to the path of an HFS+ disk image to measure open and reopen")
        }
        func milliseconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1e3 + Double(duration.components.attoseconds) / 1e15
        }
        // catalog は 10 万 file で既定の maxMetadataSize（16 MiB）を超える。
        let options = ReaderOptions(limits: ReadLimits(maxMetadataSize: 1 << 30))
        let source = CallCountingByteSource(try FileByteSource(url: URL(fileURLWithPath: path)))
        let reader = try ArchiveReader.open(source: source, options: options)
        print("KAITOKIT-PROBE\tdmg\topen\treads\t\(source.readCount)\tbytes\t\(source.readBytes)\tentries\t\(reader.entries.count)")
        source.reset()
        let reopened = try reader.reopen()
        XCTAssertEqual(reopened.entries, reader.entries)
        print("KAITOKIT-PROBE\tdmg\treopen\treads\t\(source.readCount)\tbytes\t\(source.readBytes)\tentries\t\(reopened.entries.count)")
        var opens: [Double] = [], reopens: [Double] = []
        // 最初の一回は暖機として捨てる。
        for round in 0..<10 {
            let start = ContinuousClock.now
            let reader = try ArchiveReader.open(source: source, options: options)
            let opened = ContinuousClock.now
            let reopened = try reader.reopen()
            let end = ContinuousClock.now
            XCTAssertEqual(reopened.entries.count, reader.entries.count)
            guard round > 0 else { continue }
            opens.append(milliseconds(start.duration(to: opened)))
            reopens.append(milliseconds(opened.duration(to: end)))
        }
        for (metric, samples) in [("open", opens.sorted()), ("reopen", reopens.sorted())] {
            print("KAITOKIT-PROBE\tdmg\t\(metric)\tms\t" + String(format: "%.3f\tmin\t%.3f", samples[samples.count / 2], samples[0]))
        }
    }
}
