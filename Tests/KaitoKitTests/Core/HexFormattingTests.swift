import CryptoKit
import Foundation
@testable import KaitoKit
import XCTest

/// 公開する 16 進表記: decoder の digest、CLI の `sha` と `list --raw`、表示名の制御文字。
final class HexFormattingTests: XCTestCase {
    // MARK: - 公開する文字列

    func testDecompressorDigestsAreLowercaseHex() throws {
        let sha1 = HashingDecompressor<Insecure.SHA1>(try Self.copy("abc"))
        let sha256 = HashingDecompressor<SHA256>(try Self.copy("abc"))
        for hash in [sha1, sha256] as [any DigestDecompressor] {
            XCTAssertEqual(try drain(hash), Data("abc".utf8))
        }
        XCTAssertEqual(sha1.hexDigest, "a9993e364706816aba3e25717850c26c9cd0d89d")
        XCTAssertEqual(sha256.hexDigest, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        let everyByte = FixedDigest(digest: Array(0...255))
        XCTAssertEqual(everyByte.hexDigest, everyByte.digest.map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(FixedDigest(digest: []).hexDigest, "")
    }

    func testCommandLineHashesRawNamesAndEscapesAreLowercaseHex() throws {
        let temporary = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let archive = temporary.appendingPathComponent("hex.tar")
        let name = "tab\t\u{01}\u{1B}\u{7F}\u{2028}日本.txt"
        try TarTestSupport.makeTar(entries: [HandTarEntry(name: name, contents: Data("abc".utf8))]).write(to: archive)
        let visible = #"tab\t\u{01}\u{1b}\u{7f}\u{2028}日本.txt"#

        XCTAssertEqual(
            try KaitoCLI.run(["list", archive.path, "--raw"]),
            "0\t3\tfile\ttar (stored)\tplain\t\(visible)\t74616209011b7fe280a8e697a5e69cac2e747874\n"
        )
        // 最終行は、entry の digest の表記を順に連結した文字列の SHA-256。
        XCTAssertEqual(try KaitoCLI.run(["sha", archive.path]), """
        0\t3\tba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\t\(visible)
        total\t1\tdfe7a23fefeea519e9bbfdd1a6be94c4b2e4529dd6b7cbea83f9959c2621b13c\t

        """)
    }

    private static func copy(_ text: String) throws -> CopyDecompressor {
        try CopyDecompressor(source: DataByteSource(data: Data(text.utf8)), offset: 0, compressedSize: UInt64(text.utf8.count))
    }

    private final class FixedDigest: DigestDecompressor {
        let digest: [UInt8]
        let isFinished = true
        init(digest: [UInt8]) { self.digest = digest }
        func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int { 0 }
    }
}
