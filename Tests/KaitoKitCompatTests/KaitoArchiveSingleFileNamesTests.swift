import Compression
import Foundation
import KaitoKitCompat
import XCTest

/// 2026-09-20 に追加した単一 stream 形式（lzip / brotli / pbzx）の XADMaster 互換名と size 有無。
final class KaitoArchiveSingleFileNamesTests: XCTestCase {
    private func fixture(_ relativePath: String) throws -> Data {
        try XCTUnwrap(Data(base64Encoded: CompatFixtures.text(relativePath), options: .ignoreUnknownCharacters))
    }

    func testFormatNamesAndSizeAvailability() throws {
        let temporary = try CompatFixtures.makeTemporaryDirectory(label: "single")
        defer { try? FileManager.default.removeItem(at: temporary) }

        // lzip は trailer に展開後サイズを持つので size がある。
        let lzip = try XCTUnwrap(KaitoArchive(data: try fixture("lzip/one.lz.b64")))
        XCTAssertEqual(lzip.formatName(), "Lzip")
        XCTAssertEqual(lzip.numberOfEntries(), 1)
        XCTAssertTrue(lzip.entryHasSize(0))

        // brotli は拡張子でしか判別できず、サイズも持たない。
        let brotliURL = temporary.appendingPathComponent("one.br")
        try fixture("brotli/one.br.b64").write(to: brotliURL)
        let brotli = try XCTUnwrap(KaitoArchive(fileURL: brotliURL))
        XCTAssertEqual(brotli.formatName(), "Brotli")
        XCTAssertEqual(brotli.numberOfEntries(), 1)
        XCTAssertFalse(brotli.entryHasSize(0))
        XCTAssertNil(KaitoArchive(data: try fixture("brotli/one.br.b64")), "brotli needs a file name to be detected")

        // pbzx は chunk header の合計から size が決まる。
        let pbzx = try XCTUnwrap(KaitoArchive(data: try fixture("pbzx/text.pbzx.b64")))
        XCTAssertEqual(pbzx.formatName(), "pbzx")
        XCTAssertEqual(pbzx.numberOfEntries(), 1)
        XCTAssertTrue(pbzx.entryHasSize(0))
    }

    /// 2026-12-01 に加えた形式の XADMaster 互換名と size 有無。
    func testFormatNamesOfTheFormatsAddedOn20261201() throws {
        let temporary = try CompatFixtures.makeTemporaryDirectory(label: "added-20261201")
        defer { try? FileManager.default.removeItem(at: temporary) }

        // framed Snappy は展開後サイズを持たない。
        let snappy = try XCTUnwrap(KaitoArchive(data: try fixture("snappy/text.sz.b64")))
        XCTAssertEqual(snappy.formatName(), "Snappy")
        XCTAssertEqual(snappy.numberOfEntries(), 1)
        XCTAssertFalse(snappy.entryHasSize(0))

        // ASAR は JSON header に各 file の size がある。
        let asar = try XCTUnwrap(KaitoArchive(data: try fixture("asar/app.asar.b64")))
        XCTAssertEqual(asar.formatName(), "ASAR")
        XCTAssertGreaterThan(asar.numberOfEntries(), 10)

        // LZFSE も展開後サイズを持たない。
        let payload = Data(String(repeating: "compat lzfse\n", count: 32).utf8)
        var packed = [UInt8](repeating: 0, count: payload.count + 4_096)
        let count = payload.withUnsafeBytes { input in
            compression_encode_buffer(&packed, packed.count, input.bindMemory(to: UInt8.self).baseAddress!,
                                      payload.count, nil, COMPRESSION_LZFSE)
        }
        XCTAssertGreaterThan(count, 0)
        let lzfse = try XCTUnwrap(KaitoArchive(data: Data(packed[..<count])))
        XCTAssertEqual(lzfse.formatName(), "LZFSE")
        XCTAssertEqual(lzfse.numberOfEntries(), 1)
        XCTAssertFalse(lzfse.entryHasSize(0))

        // Apple Archive は /usr/bin/aa で作る。
        let source = temporary.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try payload.write(to: source.appendingPathComponent("a.txt"))
        let archiveURL = temporary.appendingPathComponent("tree.aar")
        let aa = Process()
        aa.executableURL = URL(fileURLWithPath: "/usr/bin/aa")
        aa.arguments = ["archive", "-d", source.path, "-o", archiveURL.path]
        try aa.run()
        aa.waitUntilExit()
        XCTAssertEqual(aa.terminationStatus, 0)
        let aar = try XCTUnwrap(KaitoArchive(fileURL: archiveURL))
        XCTAssertEqual(aar.formatName(), "Apple Archive")
    }
}
