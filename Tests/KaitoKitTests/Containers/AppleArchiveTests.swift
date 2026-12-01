import Foundation
@testable import KaitoKit
import XCTest

final class AppleArchiveTests: XCTestCase {
    private func runAA(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/aa")
        process.arguments = arguments
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            XCTFail("aa failed (\(process.terminationStatus)): \(text)")
            throw KaitoError.malformed("aa failed")
        }
    }

    func testReadsAllAppleArchiveCompressionAlgorithmsFromOfficialCLI() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src.appendingPathComponent("nested/deep"), withIntermediateDirectories: true)
        let helloBytes = Data("Hello Apple Archive! 日本語テキスト\n".utf8)
        let largeBytes = Data((0..<150_000).map { UInt8(($0 * 17 + 3) & 0xFF) })
        let helloURL = src.appendingPathComponent("hello.txt")
        let emptyURL = src.appendingPathComponent("nested/empty.bin")
        let largeURL = src.appendingPathComponent("nested/deep/large.bin")
        try helloBytes.write(to: helloURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o751], ofItemAtPath: helloURL.path)
        try Data().write(to: emptyURL)
        try largeBytes.write(to: largeURL)
        try FileManager.default.createSymbolicLink(atPath: src.appendingPathComponent("link.txt").path, withDestinationPath: "hello.txt")

        let cases: [(alg: String, label: String)] = [
            ("raw", "Apple Archive (raw)"),
            ("lzfse", "Apple Archive (LZFSE)"),
            ("lz4", "Apple Archive (LZ4)"),
            ("lzma", "Apple Archive (LZMA)"),
            ("zlib", "Apple Archive (Zlib)"),
            ("lzbitmap", "Apple Archive (LZBitmap)")
        ]

        for item in cases {
            let aar = dir.appendingPathComponent("archive-\(item.alg).aar")
            try runAA(["archive", "-d", src.path, "-o", aar.path, "-a", item.alg])
            XCTAssertEqual(try FormatDetector.detect(url: aar), .appleArchive, item.alg)
            let reader = try ArchiveReader.open(url: aar)
            XCTAssertEqual(reader.format, .appleArchive, item.alg)

            let byName = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.name, $0) })
            XCTAssertEqual(byName["hello.txt"]?.kind, .file, item.alg)
            XCTAssertEqual(byName["hello.txt"]?.posixPermissions, 0o751, item.alg)
            XCTAssertEqual(byName["hello.txt"]?.methodDescription, item.label, item.alg)
            XCTAssertEqual(try reader.read(XCTUnwrap(byName["hello.txt"])), helloBytes, item.alg)

            XCTAssertEqual(byName["nested/empty.bin"]?.kind, .file, item.alg)
            XCTAssertEqual(byName["nested/empty.bin"]?.uncompressedSize, 0, item.alg)
            XCTAssertEqual(try reader.read(XCTUnwrap(byName["nested/empty.bin"])), Data(), item.alg)

            XCTAssertEqual(byName["nested/deep/large.bin"]?.kind, .file, item.alg)
            XCTAssertEqual(try reader.read(XCTUnwrap(byName["nested/deep/large.bin"])), largeBytes, item.alg)

            XCTAssertEqual(byName["link.txt"]?.kind, .symlink, item.alg)
            XCTAssertEqual(byName["link.txt"]?.formatSpecific["linkPath"], "hello.txt", item.alg)
            XCTAssertEqual(try reader.read(XCTUnwrap(byName["link.txt"])), Data(), item.alg)

            XCTAssertEqual(byName["nested/"]?.kind, .directory, item.alg)
            XCTAssertEqual(byName["nested/deep/"]?.kind, .directory, item.alg)

            // reopen shares parsed index and produces identical bytes
            let reopened = try reader.reopen()
            XCTAssertEqual(reopened.entries, reader.entries, item.alg)
            XCTAssertEqual(try reopened.read(XCTUnwrap(byName["nested/deep/large.bin"])), largeBytes, item.alg)
        }
    }

    func testReadsLegacyYAA1HeaderAndEnforcesLimits() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        let payload = Data("legacy YAA1 payload".utf8)
        try payload.write(to: src.appendingPathComponent("doc.txt"))

        let raw = dir.appendingPathComponent("raw.aar")
        try runAA(["archive", "-d", src.path, "-o", raw.path, "-a", "raw"])
        var rawBytes = try Data(contentsOf: raw)
        // Replace first AA01 magic with YAA1
        rawBytes[0] = 0x59; rawBytes[1] = 0x41; rawBytes[2] = 0x41; rawBytes[3] = 0x31
        XCTAssertEqual(try FormatDetector.detect(data: rawBytes), .appleArchive)
        let reader = try ArchiveReader.open(data: rawBytes)
        XCTAssertEqual(reader.format, .appleArchive)
        let entry = try XCTUnwrap(reader.entries.first { $0.name == "doc.txt" })
        XCTAssertEqual(try reader.read(entry), payload)

        // Entry count limit
        var tightLimits = ReadLimits()
        tightLimits.maxEntryCount = 0
        XCTAssertThrowsError(try ArchiveReader.open(data: rawBytes, options: ReaderOptions(limits: tightLimits))) { error in
            guard case KaitoError.limitExceeded = error else { return XCTFail("Expected limitExceeded, got \(error)") }
        }

        // Truncated archive rejected cleanly
        let truncated = rawBytes.prefix(rawBytes.count - 5)
        XCTAssertThrowsError(try ArchiveReader.open(data: Data(truncated))) { error in
            guard case KaitoError.truncated = error else { return XCTFail("Expected truncated, got \(error)") }
        }
    }
}
