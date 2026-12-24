import CryptoKit
import Foundation
@testable import KaitoKit
import XCTest

/// POSIX 1003.2 の cksum と、その CKS を持つ非圧縮 Apple Archive の header 走査。
///
/// cksum は 1 byte ずつ計算する参照実装と比べる（/usr/bin/cksum との比較は AppleArchiveHardeningTests）。
/// 書庫は header の byte 列から手で組み、切断・破損・上限の結果を走査の読み方に依らず固定する。
final class POSIXCksumTests: XCTestCase {
    /// 表を 1 byte ずつ引き、最後に長さを下位 byte から足す。
    private static func reference(_ bytes: some Sequence<UInt8>) -> UInt32 {
        var crc: UInt32 = 0
        var length = 0
        func step(_ byte: UInt8) { crc = (crc << 8) ^ referenceTable[Int((crc >> 24) ^ UInt32(byte))] }
        for byte in bytes {
            step(byte)
            length += 1
        }
        while length != 0 {
            step(UInt8(truncatingIfNeeded: length))
            length >>= 8
        }
        return ~crc
    }

    private static let referenceTable: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index) << 24) { crc, _ in crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 }
    }

    private func cksum(_ bytes: [UInt8]) -> UInt32 {
        var cksum = POSIXCksum()
        bytes.withUnsafeBytes { cksum.update($0) }
        return cksum.value
    }

    private func random(_ count: Int, _ generator: inout ZipDeterministicRandom) -> [UInt8] {
        (0..<count).map { _ in UInt8(generator.next(256)) }
    }

    func testKnownValues() {
        XCTAssertEqual(cksum([]), 4_294_967_295)
        XCTAssertEqual(cksum(Array("123456789".utf8)), 930_766_865)
        XCTAssertEqual(Self.reference([]), 4_294_967_295)
        XCTAssertEqual(Self.reference(Array("123456789".utf8)), 930_766_865)
    }

    func testEveryShortLengthAndRandomLengthsMatchTheByteLoop() {
        var generator = ZipDeterministicRandom(state: 87)
        let lengths = Array(0...70) + (0..<150).map { _ in generator.next(4_098) } + [255, 256, 257, 4_095, 4_096, 4_097]
        for length in lengths {
            let bytes = random(length, &generator)
            XCTAssertEqual(cksum(bytes), Self.reference(bytes), "\(length)")
        }
        // 長さの付加が 3 byte になる。
        let long = random(70_001, &generator)
        XCTAssertEqual(cksum(long), Self.reference(long))
    }

    /// どの位置のどの byte の値も同じ重みで効く。
    func testEveryByteValueAtEveryPositionOfTwoWords() {
        for position in 0..<16 {
            for value in 0..<256 {
                var bytes = [UInt8](repeating: 0, count: 16)
                bytes[position] = UInt8(value)
                XCTAssertEqual(cksum(bytes), Self.reference(bytes), "\(position) \(value)")
            }
        }
    }

    /// 区切り方と buffer の先頭の位置は結果に影響しない。途中の値を読んでも続けられる。
    func testChunkedAndUnalignedUpdatesMatchOneUpdate() {
        var generator = ZipDeterministicRandom(state: 88)
        for _ in 0..<150 {
            let bytes = random(generator.next(4_098), &generator)
            let start = generator.next(16)
            let padded = [UInt8](repeating: 0xA5, count: start) + bytes
            var cksum = POSIXCksum()
            var position = 0
            while position < bytes.count {
                let longest = generator.next(4) == 0 ? 700 : 20
                let count = min(bytes.count - position, generator.next(longest))
                padded.withUnsafeBytes { cksum.update(UnsafeRawBufferPointer(rebasing: $0[(start + position)..<(start + position + count)])) }
                position += count
                if generator.next(8) == 0 { XCTAssertEqual(cksum.value, Self.reference(bytes.prefix(position))) }
            }
            XCTAssertEqual(cksum.value, Self.reference(bytes))
        }
    }
}

// MARK: - 非圧縮 Apple Archive の header 走査

extension POSIXCksumTests {
    /// 非圧縮の書庫を header の field から組む。整数は little-endian、blob の本文は header の直後に続く。
    private struct RawArchive {
        private(set) var bytes: [UInt8] = []
        /// 誤りにならずに終われる位置（各 entry の終わり）。
        private(set) var boundaries: [Int] = []

        static func integer(_ value: some FixedWidthInteger) -> [UInt8] { withUnsafeBytes(of: value.littleEndian) { Array($0) } }
        static func string(_ key: String, _ value: String) -> [UInt8] {
            Array((key + "P").utf8) + integer(UInt16(value.utf8.count)) + Array(value.utf8)
        }
        static func field(_ key: String, _ value: [UInt8]) -> [UInt8] { Array(key.utf8) + value }

        mutating func append(_ fields: [[UInt8]], blobs: [[UInt8]] = [], magic: String = "AA01") {
            let body = fields.flatMap { $0 }
            bytes += Array(magic.utf8) + Self.integer(UInt16(body.count + 6)) + body + blobs.flatMap { $0 }
            boundaries.append(bytes.count)
        }

        mutating func file(_ name: String, _ payload: [UInt8]?, _ fields: [[UInt8]] = [], magic: String = "AA01") {
            var all = [Self.field("TYP1", Array("F".utf8)), Self.string("PAT", name)] + fields
            if let payload { all.append(Self.field("DATB", Self.integer(UInt32(payload.count)))) }
            append(all, blobs: payload.map { [$0] } ?? [], magic: magic)
        }
    }

    private typealias Raw = RawArchive
    private static let largePayload = (0..<40_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }

    private func open(_ bytes: [UInt8], limits: ReadLimits = ReadLimits()) throws -> AppleArchiveReader {
        try AppleArchiveReader(source: DataByteSource(data: Data(bytes)), options: ReaderOptions(limits: limits))
    }

    /// 公開する field を全て持つ entry。
    private func richArchive() -> RawArchive {
        var archive = RawArchive()
        func number(_ key: String, _ value: some FixedWidthInteger) -> [UInt8] { Raw.field(key, Raw.integer(value)) }
        func type(_ value: String) -> [UInt8] { Raw.field("TYP1", Array(value.utf8)) }
        archive.append([type("D"), Raw.string("PAT", ""), number("MOD2", UInt16(0o755))])
        var fields = [type("F"), Raw.string("PAT", "a/日本.txt")]
        fields += [number("UID4", UInt32(501)), number("GID1", UInt8(20)), number("MOD2", UInt16(0o100751))]
        fields.append(number("MTMT", Int64(1_700_000_000)) + Raw.integer(UInt32(500_000_000)))
        fields += [number("CTMS", Int64(5)), number("ZZZ8", UInt64.max)]
        fields += [number("HLC1", UInt8(7)), number("HLC1", UInt8(9)), number("CLC2", UInt16(300)), number("SLC4", UInt32(70_000))]
        fields += [number("SIZ1", UInt8(9)), number("XATA", UInt16(3)), number("DATC", UInt64(9)), number("ACLB", UInt32(2))]
        fields += [number("CKSF", UInt32(930_766_865)), Raw.field("SH2H", (0..<32).map { UInt8(truncatingIfNeeded: $0 * 9) })]
        archive.append(fields, blobs: [[1, 2, 3], Array("123456789".utf8), [4, 5]])
        // DAT の無い file は、同じ cluster の DAT を共有する。
        archive.file("clone", nil, [number("CLC2", UInt16(300)), number("SIZ1", UInt8(9))], magic: "YAA1")
        archive.append([type("L"), Raw.string("PAT", "/link"), Raw.string("LNK", "a/日本.txt"), number("MTMS", Int64(-1))])
        archive.append([type("D"), Raw.string("PAT", "dir")])
        archive.file("large", Self.largePayload)
        archive.file("empty", [])
        archive.file("last", [42])
        return archive
    }

    func testEveryPublishedFieldKeepsItsValue() throws {
        let reader = try open(richArchive().bytes)
        XCTAssertEqual(reader.entries.map(\.name), ["a/日本.txt", "clone", "link", "dir/", "large", "empty", "last"])
        XCTAssertEqual(reader.entries.map(\.kind), [.file, .file, .symlink, .directory, .file, .file, .file])
        XCTAssertEqual(reader.entries.map(\.uncompressedSize), [9, 9, 0, 0, 40_000, 0, 1])
        XCTAssertEqual(reader.entries.map(\.compressedSize), [9, nil, 0, 0, 40_000, 0, 1])
        XCTAssertEqual(reader.entries.map(\.posixPermissions), [0o751, nil, nil, nil, nil, nil, nil])
        XCTAssertEqual(reader.entries.map { $0.modificationDate?.timeIntervalSince1970 }, [1_700_000_000.5, nil, -1, nil, nil, nil, nil])
        XCTAssertEqual(reader.entries[0].formatSpecific, [
            "uid": "501", "gid": "20", "hasExtendedAttributes": "true", "hasACL": "true", "hardLinkCluster": "7",
            "sha256": "0009121b242d363f48515a636c757e879099a2abb4bdc6cfd8e1eaf3fc050e17",
        ])
        XCTAssertEqual(reader.entries[2].formatSpecific, ["linkPath": "a/日本.txt"])
        for index in [1, 3, 4, 5, 6] { XCTAssertEqual(reader.entries[index].formatSpecific, [:]) }
        // CKS が合っても SH2 が合わなければ失敗する。clone は共有先の値で照合する。
        for index in [0, 1] {
            XCTAssertThrowsError(try reader.stream(for: reader.entries[index], limits: ReadLimits()).readAll()) {
                XCTAssertEqual($0 as? KaitoError, .checksumMismatch(entry: index))
            }
        }
        XCTAssertEqual(try reader.stream(for: reader.entries[4], limits: ReadLimits()).readAll(), Data(Self.largePayload))
        XCTAssertEqual(try reader.stream(for: reader.entries[6], limits: ReadLimits()).readAll(), Data([42]))
    }

    /// entry の境目で終わる書庫だけを受理し、それ以外の切断は全て truncated になる。
    func testCutArchivesKeepTheirOutcomes() throws {
        let archive = richArchive()
        let names = try open(archive.bytes).entries.map(\.name)
        let large = archive.boundaries[4] + 60..<archive.boundaries[5] - 60
        for cut in 0...archive.bytes.count where !large.contains(cut) || cut % 997 == 0 {
            let bytes = Array(archive.bytes.prefix(cut))
            guard let index = archive.boundaries.firstIndex(of: cut) else {
                XCTAssertThrowsError(try open(bytes), "\(cut)") { XCTAssertEqual($0 as? KaitoError, .truncated, "\(cut)") }
                continue
            }
            // 先頭の root directory は一覧に出ない。
            XCTAssertEqual(try open(bytes).entries.map(\.name), Array(names.prefix(index)), "\(cut)")
        }
    }

    /// 署名・header 長の誤りと、残りが足りない誤りの優先順位。
    func testDamagedHeadersKeepTheirErrors() throws {
        let archive = richArchive()
        let signature = KaitoError.malformed("Apple Archive entry header signature is invalid")
        for start in archive.boundaries.dropLast() {
            for (offset, value, error) in [(0, 0x42, signature), (3, 0x32, signature), (5, 0xFF, KaitoError.truncated)] as [(Int, UInt8, KaitoError)] {
                var bytes = Array(archive.bytes)
                bytes[start + offset] = value
                XCTAssertThrowsError(try open(bytes), "\(start) \(offset)") { XCTAssertEqual($0 as? KaitoError, error, "\(start) \(offset)") }
                // 残りが 6 byte に満たなければ署名は見ない。
                XCTAssertThrowsError(try open(Array(bytes.prefix(start + 5)))) { XCTAssertEqual($0 as? KaitoError, .truncated) }
            }
            var short = Array(archive.bytes)
            short.replaceSubrange((start + 4)..<(start + 6), with: [5, 0])
            XCTAssertThrowsError(try open(short)) { XCTAssertEqual($0 as? KaitoError, signature) }
            // field を持たない 6 byte の header の後は、続く field の byte を次の header として読む。
            short[start + 4] = 6
            XCTAssertThrowsError(try open(short))
        }
        // blob が書庫の外へ出る。
        var bytes = Array(archive.bytes)
        let data = try XCTUnwrap(Data(bytes).lastRange(of: Data("DATB".utf8)))
        bytes[data.upperBound] = 2
        XCTAssertThrowsError(try open(bytes)) { XCTAssertEqual($0 as? KaitoError, .truncated) }
    }

    /// 長さの違う多数の header が、どの読取単位の境目にかかっても同じ一覧と本文になる。
    func testHeadersAcrossReadBoundaries() throws {
        var generator = ZipDeterministicRandom(state: 39)
        var archive = RawArchive()
        var expected: [(name: String, payload: [UInt8])] = []
        for index in 0..<900 {
            let name = "entry-\(index)-" + String(repeating: "n", count: generator.next(200))
            let payload = random(generator.next(index % 50 == 0 ? 40_000 : 60), &generator)
            expected.append((name, payload))
            archive.file(name, payload, [Raw.field("CKSF", Raw.integer(Self.reference(payload)))])
        }
        let bytes = Data(archive.bytes)
        let sources: [any ByteSource] = [
            DataByteSource(data: bytes), ShortReadingSource(base: DataByteSource(data: bytes), maximum: 777),
        ]
        for source in sources {
            for limits in [ReadLimits(), ReadLimits(maxMetadataSize: 0), ReadLimits(maxMetadataSize: 100)] {
                let reader = try AppleArchiveReader(source: source, options: ReaderOptions(limits: limits))
                XCTAssertEqual(reader.entries.map(\.name), expected.map(\.name))
                for (entry, item) in zip(reader.entries, expected) {
                    XCTAssertEqual(try reader.stream(for: entry, limits: ReadLimits()).readAll(), Data(item.payload), item.name)
                }
            }
        }
    }

    /// 小さな entry の並びは窓ごとに、大きな本文を挟む header は header ごとに一回だけ読む。先頭の一回は形式の確認。
    func testHeaderWalkReadsThroughAWindow() throws {
        func open(count: Int, payload: Int) throws -> (source: CallCountingByteSource, length: Int) {
            var archive = RawArchive()
            for index in 0..<count { archive.file("entry-\(index)", [UInt8](repeating: 1, count: payload)) }
            let source = CallCountingByteSource(DataByteSource(data: Data(archive.bytes)))
            XCTAssertEqual(try AppleArchiveReader(source: source, options: ReaderOptions()).entries.count, count)
            return (source, archive.bytes.count)
        }
        let small = try open(count: 2_000, payload: 10)
        XCTAssertLessThanOrEqual(small.source.readCount, 2 * (small.length / (16 << 10) + 1) + 1)
        let sparse = try open(count: 50, payload: 64 << 10)
        XCTAssertEqual(sparse.source.readCount, 1 + 50)
        XCTAssertLessThanOrEqual(sparse.source.readBytes, 12 + 50 * (16 << 10))
    }

    /// source の誤りはそのまま届く。
    func testSourceErrorsInsideHeadersPropagate() throws {
        let archive = richArchive()
        for start in [0] + archive.boundaries.dropLast() {
            let source = FailingSource(base: DataByteSource(data: Data(archive.bytes)), offset: UInt64(start + 4))
            XCTAssertThrowsError(try AppleArchiveReader(source: source, options: ReaderOptions())) {
                XCTAssertEqual($0 as? KaitoError, .io(5), "\(start)")
            }
        }
    }

    func testLimitBoundariesAreUnchanged() throws {
        let bytes = richArchive().bytes
        let count = KaitoError.limitExceeded("Apple Archive header count"), entries = KaitoError.limitExceeded("archive entry count")
        // header は 8 個、一覧に出る entry は 7 個。
        for (limits, error) in [
            (ReadLimits(maxEntryCount: 7, maxMetadataRecordCount: 0), count), (ReadLimits(maxEntryCount: 7, maxMetadataRecordCount: 1), nil),
            (ReadLimits(maxEntryCount: 6), entries), (ReadLimits(maxEntryCount: 0), entries), (ReadLimits(maxEntryCount: 0, maxMetadataRecordCount: 0), count),
        ] as [(ReadLimits, KaitoError?)] {
            if let error {
                XCTAssertThrowsError(try open(bytes, limits: limits)) { XCTAssertEqual($0 as? KaitoError, error) }
            } else {
                XCTAssertEqual(try open(bytes, limits: limits).entries.count, 7)
            }
        }
        // 受理する最小の metadata の合計。
        var low: UInt64 = 0, high: UInt64 = 1 << 20
        while low < high {
            let middle = (low + high) / 2
            if (try? open(bytes, limits: ReadLimits(maxTotalMetadataSize: middle))) != nil { high = middle } else { low = middle + 1 }
        }
        XCTAssertEqual(low, 3000)
    }
}

// MARK: - 計測

/// KAITOKIT_APPLE_ARCHIVE_PROBE=1 で、cksum の速さと、非圧縮 Apple Archive の open の時間・読取回数・読取 byte 数を
/// `KAITOKIT-PROBE` 行で出す（無ければ skip）。KAITOKIT_APPLE_ARCHIVE_PROBE_DIR=<dir> は計測に使う書庫を dir へ書くだけで
/// 測らない。`kaito bench` の新旧比較に使う。
extension POSIXCksumTests {
    /// 本文の大きさが同じ `count` 件の書庫を書く。本文は 0 で、大きな本文は sparse file の穴になる。
    private func writeProbeArchive(count: Int, payload: Int, to url: URL) throws {
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let cksum = Raw.integer(Self.reference([UInt8](repeating: 0, count: payload)))
        let sha256 = Array(SHA256.hash(data: Data(count: payload)))
        var chunk = Data()
        var offset: UInt64 = 0
        for index in 0..<count {
            var archive = RawArchive()
            // header の長さを変え、窓の境が header の同じ位置に当たり続けないようにする。
            let name = "folder-\(index / 100)/file-\(index)\(String(repeating: "x", count: index % 17)).txt"
            var fields = [Raw.field("TYP1", Array("F".utf8)), Raw.string("PAT", name)]
            fields += [Raw.field("UID2", Raw.integer(UInt16(501))), Raw.field("GID1", [20]), Raw.field("MOD2", Raw.integer(UInt16(0o644)))]
            fields += [Raw.field("FLG1", [0]), Raw.field("CTMT", Raw.integer(Int64(1_700_000_000)) + Raw.integer(UInt32(5)))]
            fields += [Raw.field("MTMT", Raw.integer(Int64(1_700_000_000)) + Raw.integer(UInt32(5))), Raw.field("CKSF", cksum)]
            fields += [Raw.field("SH2H", sha256)]
            fields += [Raw.field("DATC", Raw.integer(UInt64(payload)))]
            archive.append(fields)
            chunk += archive.bytes
            if payload < 4_096 { chunk += Data(count: payload) }
            if payload >= 4_096 || chunk.count > 1 << 20 || index == count - 1 {
                try handle.write(contentsOf: chunk)
                offset += UInt64(chunk.count)
                chunk.removeAll(keepingCapacity: true)
                if payload >= 4_096 {
                    offset += UInt64(payload)
                    try handle.truncate(atOffset: offset)
                    try handle.seek(toOffset: offset)
                }
            }
        }
    }

    private static let probeArchives = [("aar-small-100000", 100_000, 100), ("aar-sparse-5000", 5_000, 256 << 10)]

    private func report(_ name: String, _ metric: String, _ samples: [Double]) {
        // 最初の一回は暖機として捨てる。
        let sorted = samples.dropFirst().sorted()
        print("KAITOKIT-PROBE\taar\t\(name)\t\(metric)\tmedian=\(sorted[sorted.count / 2])\tmin=\(sorted[0])")
    }

    private func milliseconds(_ operation: () throws -> Void) rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        try operation()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
    }

    func testScaleProbe() throws {
        guard ProcessInfo.processInfo.environment["KAITOKIT_APPLE_ARCHIVE_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_APPLE_ARCHIVE_PROBE=1 to measure the cksum and the raw header walk")
        }
        let bytes = (0..<(64 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 131 &+ $0 >> 8) }
        for size in [512, 64 << 10] {
            var samples: [Double] = []
            var values = Set<UInt32>()
            for _ in 0..<10 {
                var cksum = POSIXCksum()
                samples.append(milliseconds {
                    bytes.withUnsafeBytes { buffer in
                        for start in stride(from: 0, to: buffer.count, by: size) {
                            cksum.update(UnsafeRawBufferPointer(rebasing: buffer[start..<(start + size)]))
                        }
                    }
                })
                values.insert(cksum.value)
            }
            XCTAssertEqual(values.count, 1)
            report("cksum-64MiB-by-\(size)", "ms", samples)
        }
        let directory = try TestFixtures.makeTemporaryDirectory(label: "aar-probe")
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, count, payload) in Self.probeArchives {
            let url = directory.appendingPathComponent(name)
            try writeProbeArchive(count: count, payload: payload, to: url)
            let counting = CallCountingByteSource(try FileByteSource(url: url))
            XCTAssertEqual(try AppleArchiveReader(source: counting, options: ReaderOptions()).entries.count, count)
            print("KAITOKIT-PROBE\taar\t\(name)\topen_reads\t\(counting.readCount)\tbytes=\(counting.readBytes)")
            var samples: [Double] = []
            for _ in 0..<8 {
                samples.append(try milliseconds { XCTAssertEqual(try ArchiveReader.open(url: url).entries.count, count) })
            }
            report(name, "open_ms", samples)
        }
    }

    func testWriteProbeArchives() throws {
        guard let path = ProcessInfo.processInfo.environment["KAITOKIT_APPLE_ARCHIVE_PROBE_DIR"] else {
            throw XCTSkip("set KAITOKIT_APPLE_ARCHIVE_PROBE_DIR to write the Apple Archive probe archives")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, count, payload) in Self.probeArchives {
            let url = directory.appendingPathComponent(name + ".aar")
            try writeProbeArchive(count: count, payload: payload, to: url)
            print("KAITOKIT-PROBE\taar\t\(name)\tarchive\t\(url.path)")
        }
    }
}

/// 一度に `maximum` byte までしか返さない source。
private struct ShortReadingSource: ByteSource {
    let base: DataByteSource
    let maximum: Int
    var length: UInt64 { base.length }
    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        try base.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer.prefix(maximum)), at: offset)
    }
}

/// `offset` の byte を含む読取だけが失敗する source。
private struct FailingSource: ByteSource {
    let base: DataByteSource
    let offset: UInt64
    var length: UInt64 { base.length }
    func read(into buffer: UnsafeMutableRawBufferPointer, at position: UInt64) throws -> Int {
        if (position..<(position + UInt64(buffer.count))).contains(offset) { throw KaitoError.io(5) }
        return try base.read(into: buffer, at: position)
    }
}
