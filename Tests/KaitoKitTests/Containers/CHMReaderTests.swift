import CryptoKit
import Foundation
@testable import KaitoKit
import XCTest

/// HTML Help（CHM / ITSF）。fixture は Tests/Fixtures/chm（自作 writer + CAB LZX encoder、7-Zip が同じ内容に展開）。
final class CHMReaderTests: XCTestCase {
    func testR4SectionIDBeyondIntIsRejected() throws {
        var bytes = try Self.fixture("uncompressed.chm")
        let header = try CHMHeader([UInt8](bytes.prefix(0x60)), sourceLength: UInt64(bytes.count))
        let directory = Int(header.directoryOffset)
        let base = directory + Int(CHMBytes.u32([UInt8](bytes), directory + 8))
        let chunkSize = Int(CHMBytes.u32([UInt8](bytes), directory + 0x10))
        // /x、section = 2^63（10 byte ENCINT）、offset = length = 0。
        let record: [UInt8] = [2, 0x2F, 0x78, 0x81] + Array(repeating: 0x80, count: 8) + [0, 0, 0]
        bytes.replaceSubrange((base + 20)..<(base + 20 + record.count), with: record)
        withUnsafeBytes(of: UInt32(chunkSize - 20 - record.count).littleEndian) {
            bytes.replaceSubrange((base + 4)..<(base + 8), with: $0)
        }
        bytes[base + chunkSize - 2] = 1; bytes[base + chunkSize - 1] = 0
        let entries = try CHMReader.directory(source: DataByteSource(bytes), header: header, limits: ReadLimits())
        XCTAssertEqual(entries.first?.section, 1 << 63)
        XCTAssertThrowsError(try ArchiveReader.open(data: bytes)) {
            guard case .malformed = $0 as? KaitoError else { return XCTFail("予期しないエラー: \($0)") }
        }
    }

    private struct Payload: Decodable { let size: UInt64; let sha256: String }
    private struct Archive: Decodable { let size: UInt64; let sha256: String; let files: [String] }
    private static func manifest() throws -> (payload: [String: Payload], archives: [String: Archive]) {
        let data = try Data(contentsOf: TestFixtures.url("chm/manifest.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var payload: [String: Payload] = [:], archives: [String: Archive] = [:]
        for (key, value) in object {
            let encoded = try JSONSerialization.data(withJSONObject: value)
            if key == "payload" { payload = try JSONDecoder().decode([String: Payload].self, from: encoded) }
            else { archives[key] = try JSONDecoder().decode(Archive.self, from: encoded) }
        }
        return (payload, archives)
    }
    private static func fixture(_ name: String) throws -> Data { try TestFixtures.gzipBase64("chm/\(name)") }

    func testFixturesMatchSevenZipAndTheManifest() throws {
        let manifest = try Self.manifest()
        for name in ["basic.chm", "reset1-w17.chm", "mixed-blocks.chm", "e8.chm",
                     "multi-chunk.chm", "uncompressed.chm", "navigation.chm", "wide-reset.chm"] {
            let bytes = try Self.fixture(name)
            let source = CountingByteSource(DataByteSource(bytes))
            XCTAssertEqual(bytes.sha256Hex, manifest.archives[name]?.sha256, name)
            XCTAssertEqual(try FormatDetector.detect(data: bytes), .chm, name)
            let reader = try ArchiveReader.open(source: source)
            XCTAssertEqual(reader.format, .chm, name)
            let files = try XCTUnwrap(manifest.archives[name]).files          // "/index.htm" の形
            let published = Set(files.map { String($0.dropFirst()) })
            XCTAssertEqual(Set(reader.entries.filter { $0.kind == .file }.map(\.name)), published, name)
            // directory は path から導かれる（"/topics/sub/deep.htm" → topics、topics/sub）。
            var directories = Set<String>()
            for file in files {
                let parts = file.dropFirst().split(separator: "/").map(String.init)
                for depth in 1..<max(parts.count, 1) { directories.insert(parts[..<depth].joined(separator: "/")) }
            }
            XCTAssertEqual(Set(reader.entries.filter { $0.kind == .directory }.map(\.name)), directories, name)
            // 後ろの file から読んでも（group の切り替え）、小さな buffer でも同じ内容。
            for entry in reader.entries.filter({ $0.kind == .file }).reversed() {
                let want = try XCTUnwrap(manifest.payload["/" + entry.name], entry.name)
                XCTAssertEqual(entry.uncompressedSize, want.size, "\(name): \(entry.name)")
                XCTAssertEqual(try reader.read(entry).sha256Hex, want.sha256, "\(name): \(entry.name)")
                let expectedMethod = entry.name.hasPrefix("#") || name == "uncompressed.chm" ? "stored" : "LZX"
                XCTAssertEqual(entry.methodDescription, expectedMethod, "\(name): \(entry.name)")
                let compressed = expectedMethod == "LZX"
                XCTAssertEqual(entry.solidGroup, compressed ? 1 : -1)
                XCTAssertEqual(entry.formatSpecific, compressed ? ["section": "1", "sectionName": "MSCompressed"] : ["section": "0"])
            }
            if let logo = reader.entries.first(where: { $0.name == "images/logo.bin" }) {
                let stream = try reader.stream(logo)
                var result = Data(), buffer = [UInt8](repeating: 0, count: 1_000)
                while true {
                    let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
                    if count == 0 { break }
                    result.append(contentsOf: buffer.prefix(count))
                }
                XCTAssertEqual(result.sha256Hex, manifest.payload["/images/logo.bin"]?.sha256, name)
            }
            source.reset()
            let reopened = try reader.reopen()
            XCTAssertEqual(source.bytesRead, 0, name)
            XCTAssertEqual(reopened.entries, reader.entries, name)
            XCTAssertEqual(reopened.nameEncoding, .utf8, name)
        }
        let short = try ArchiveReader.open(source: ShortSource(try Self.fixture("basic.chm")))
        let logo = try XCTUnwrap(short.entries.first { $0.name == "images/logo.bin" })
        XCTAssertEqual(try short.read(logo).sha256Hex, manifest.payload["/images/logo.bin"]?.sha256)
    }

    func testReopenKeepsDecodedGroupsIndependentAndPreservesAnActiveStream() throws {
        let source = CountingByteSource(DataByteSource(try Self.fixture("reset1-w17.chm")))
        let reader = try ArchiveReader.open(source: source)
        let logo = try XCTUnwrap(reader.entries.first { $0.name == "images/logo.bin" })
        let page = try XCTUnwrap(reader.entries.first { $0.name == "index.htm" })
        let style = try XCTUnwrap(reader.entries.first { $0.name == "style.css" })
        let stream = try reader.stream(logo)
        var prefix = Data(count: 257)
        XCTAssertEqual(try prefix.withUnsafeMutableBytes { try stream.read(into: $0) }, 257)
        let html = try reader.read(page)
        let css = try reader.read(style)

        source.reset()
        let other = try reader.reopen(parallelDecodeMemory: 0)
        XCTAssertEqual(source.bytesRead, 0)
        XCTAssertEqual(try other.read(page), html)
        XCTAssertGreaterThan(source.bytesRead, 0, "a new reader must decode its own first group")
        source.reset()
        XCTAssertEqual(try reader.read(page), html)
        XCTAssertEqual(try reader.read(style), css)
        XCTAssertEqual(source.bytesRead, 0, "navigation must keep both groups warm")
        prefix.append(try stream.readAll())
        XCTAssertEqual(prefix.sha256Hex, try Self.manifest().payload["/images/logo.bin"]?.sha256)
        source.reset()
        XCTAssertEqual(try other.read(style), css)
        XCTAssertGreaterThan(source.bytesRead, 0, "the original stream must not populate the new reader's cache")
    }

    func testNavigationEvictsTheLeastRecentlyUsedResetInterval() throws {
        let source = CountingByteSource(DataByteSource(try Self.fixture("navigation.chm")))
        let reader = try ArchiveReader.open(source: source)
        let pages = reader.entries.filter { $0.name.hasPrefix("page") }
        guard pages.count == 5 else { return XCTFail("expected five pages") }
        func read(_ index: Int) throws {
            let bytes = try reader.read(pages[index])
            XCTAssertEqual(bytes, Data(repeating: UInt8(65 + index), count: index == 4 ? 16384 : 65536))
        }
        for index in 0..<4 { try read(index) }
        source.reset()
        try read(0)
        XCTAssertEqual(source.bytesRead, 0)
        try read(4)
        XCTAssertGreaterThan(source.bytesRead, 0)
        source.reset()
        for index in [0, 2, 3, 4] { try read(index) }
        XCTAssertEqual(source.bytesRead, 0)
        try read(1)
        XCTAssertGreaterThan(source.bytesRead, 0, "a ninth 32 KiB block must evict the oldest interval")
    }

    func testLargeResetIntervalIsCachedAlone() throws {
        let source = CountingByteSource(DataByteSource(try Self.fixture("wide-reset.chm")))
        let reader = try ArchiveReader.open(source: source)
        let wide = try XCTUnwrap(reader.entries.first { $0.name == "wide.txt" })
        let tail = try XCTUnwrap(reader.entries.first { $0.name == "tail.txt" })
        let large = try reader.read(wide)
        source.reset()
        XCTAssertEqual(try reader.read(wide), large)
        XCTAssertEqual(source.bytesRead, 0)
        let small = try reader.read(tail)
        source.reset()
        XCTAssertEqual(try reader.read(wide), large)
        XCTAssertGreaterThan(source.bytesRead, 0)
        source.reset()
        XCTAssertEqual(try reader.read(tail), small)
        XCTAssertGreaterThan(source.bytesRead, 0)
    }

    func testDamagedFilesAreRejected() throws {
        let original = try Self.fixture("basic.chm")
        // version 4 / 署名違いは unsupportedFormat（検出も外れる）。
        var version = original; version[4] = 4
        XCTAssertThrowsError(try ArchiveReader.open(data: version)) { XCTAssertEqual($0 as? KaitoError, .unsupportedFormat) }
        // directory の署名。
        var itsp = original; itsp[0x78] = UInt8(ascii: "X")
        assertMalformed(itsp, "ITSP signature")
        var pmgl = original; pmgl[0x78 + 0x54] = UInt8(ascii: "X")
        assertMalformed(pmgl, "PMGL signature")
        // content を途中で切る: 圧縮 section の file は truncated、section 0 の file は読める範囲なら通る。
        let header = try CHMHeader([UInt8](original.prefix(0x60)), sourceLength: UInt64(original.count))
        let directory = try CHMReader.directory(source: DataByteSource(data: original), header: header, limits: ReadLimits())
        let content = try XCTUnwrap(directory.first { $0.name == "::DataSpace/Storage/MSCompressed/Content" })
        let cut = original.prefix(Int(header.contentOffset + content.offset + content.length / 2))
        XCTAssertThrowsError(try ArchiveReader.open(data: cut)) { XCTAssertEqual($0 as? KaitoError, .truncated) }
        // ControlData の識別子を変えると圧縮 section の file は unsupportedMethod、section 0 の file は読める。
        let control = try XCTUnwrap(directory.first { $0.name == "::DataSpace/Storage/MSCompressed/ControlData" })
        var other = original
        other[Int(header.contentOffset + control.offset) + 4] = UInt8(ascii: "Q")
        let reader = try ArchiveReader.open(data: other)
        let index = try XCTUnwrap(reader.entries.first { $0.name == "index.htm" })
        XCTAssertEqual(index.methodDescription, "unknown")
        XCTAssertThrowsError(try reader.read(index)) {
            guard case .unsupportedMethod = $0 as? KaitoError else { return XCTFail("Unexpected error: \($0)") }
        }
        let system = try XCTUnwrap(reader.entries.first { $0.name == "#SYSTEM" })
        XCTAssertEqual(try reader.read(system).count, 68)
        let reopened = try reader.reopen()
        XCTAssertEqual(try reopened.read(system).count, 68)
        XCTAssertThrowsError(try reopened.read(index)) {
            guard case .unsupportedMethod = $0 as? KaitoError else { return XCTFail("Unexpected error: \($0)") }
        }
        // reset table の entry 数を減らすと section の大きさに足りず malformed。
        let table = try XCTUnwrap(directory.first { $0.name.hasSuffix("/ResetTable") })
        var shortTable = original
        shortTable[Int(header.contentOffset + table.offset) + 4] = 1
        assertMalformed(shortTable, "reset table")
        // 上限: entry 数、辞書（window 64 KiB）、metadata。
        for (limits, label) in [(ReadLimits(maxEntryCount: 3), "entry count"), (ReadLimits(maxDictionarySize: 32_768), "dictionary"),
                                (ReadLimits(maxMetadataSize: 1_024), "metadata")] {
            XCTAssertThrowsError(try ArchiveReader.open(data: original, options: ReaderOptions(limits: limits)), label) {
                guard case .limitExceeded = $0 as? KaitoError else { return XCTFail("\(label): \($0)") }
            }
        }
    }

    func testEncodedIntegers() throws {
        var index = 0
        XCTAssertEqual(try CHMBytes.encint([0xEA, 0x15], &index, end: 2), 0x3515)
        XCTAssertEqual(index, 2)
        index = 0
        XCTAssertEqual(try CHMBytes.encint([0x7F], &index, end: 1), 0x7F)
        index = 0
        XCTAssertThrowsError(try CHMBytes.encint([0x80, 0x80], &index, end: 2))
        let maximum: [UInt8] = [0x81] + Array(repeating: 0xFF, count: 8) + [0x7F]
        index = 0
        XCTAssertEqual(try CHMBytes.encint(maximum, &index, end: 10), .max)
        let tooLarge: [UInt8] = [0x82] + Array(repeating: 0x80, count: 8) + [0]
        index = 0
        XCTAssertThrowsError(try CHMBytes.encint(tooLarge, &index, end: 10)) {
            guard case .malformed = $0 as? KaitoError else { return XCTFail("Unexpected error: \($0)") }
        }
    }

    private func assertMalformed(_ bytes: Data, _ label: String) {
        XCTAssertThrowsError(try ArchiveReader.open(data: bytes), label) {
            guard case .malformed = $0 as? KaitoError else { return XCTFail("\(label): unexpected error \($0)") }
        }
    }

    private final class ShortSource: ByteSource {
        let data: Data
        init(_ data: Data) { self.data = data }
        var length: UInt64 { UInt64(data.count) }
        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            guard offset < length, !buffer.isEmpty else { return 0 }
            buffer[0] = data[Int(offset)]; return 1
        }
    }
}
