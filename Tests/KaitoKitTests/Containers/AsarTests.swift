import CryptoKit
import Foundation
@testable import KaitoKit
import XCTest

final class AsarTests: XCTestCase {
    private func buildAsar(headerJSON: [String: Any], payload: Data) throws -> Data {
        let jsonData = try JSONSerialization.data(withJSONObject: headerJSON, options: [.sortedKeys])
        let alignedJSON = (jsonData.count + 3) & ~3
        let headerPayloadSize = UInt32(4 + alignedJSON)
        let headerPickleTotalSize = UInt32(4 + headerPayloadSize)

        var out = Data()
        out.appendLittleEndian(UInt32(4))              // sizePickle.payloadSize
        out.appendLittleEndian(headerPickleTotalSize)  // sizePickle.value
        out.appendLittleEndian(headerPayloadSize)      // headerPickle.payloadSize
        out.appendLittleEndian(UInt32(jsonData.count)) // string length
        out.append(jsonData)
        if alignedJSON > jsonData.count {
            out.append(Data(repeating: 0, count: alignedJSON - jsonData.count))
        }
        out.append(payload)
        return out
    }

    func testReadsFilesDirectoriesSymlinksIntegrityAndUnpackedEntries() throws {
        let hello = Data("console.log('hello electron');\n".utf8)
        let script = Data("#!/bin/sh\necho hi\n".utf8)
        let helloSHA = SHA256.hash(data: hello).map { String(format: "%02x", $0) }.joined()
        var payload = Data()
        let helloOffset = payload.count
        payload.append(hello)
        let scriptOffset = payload.count
        payload.append(script)

        let header: [String: Any] = [
            "files": [
                "package.json": [
                    "size": hello.count,
                    "offset": String(helloOffset),
                    "integrity": ["algorithm": "SHA256", "hash": helloSHA]
                ],
                "bin": [
                    "files": [
                        "run.sh": [
                            "size": script.count,
                            "offset": String(scriptOffset),
                            "executable": true
                        ],
                        "empty.txt": [
                            "size": 0,
                            "offset": String(payload.count)
                        ],
                        "native.node": [
                            "size": 4096,
                            "unpacked": true
                        ],
                        "alias.sh": [
                            "link": "bin/run.sh"
                        ]
                    ]
                ]
            ]
        ]

        let archive = try buildAsar(headerJSON: header, payload: payload)
        XCTAssertEqual(try FormatDetector.detect(data: archive), .asar)

        let reader = try ArchiveReader.open(data: archive)
        XCTAssertEqual(reader.format, .asar)
        let byName = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.name, $0) })

        XCTAssertEqual(try reader.read(XCTUnwrap(byName["package.json"])), hello)
        XCTAssertEqual(byName["bin/"]?.kind, .directory)
        XCTAssertEqual(byName["bin/run.sh"]?.posixPermissions, 0o755)
        XCTAssertEqual(try reader.read(XCTUnwrap(byName["bin/run.sh"])), script)
        XCTAssertEqual(try reader.read(XCTUnwrap(byName["bin/empty.txt"])), Data())
        XCTAssertEqual(byName["bin/alias.sh"]?.kind, .symlink)
        // ASAR の link は root 相対（"bin/run.sh"）、linkPath は link の directory からの相対。
        XCTAssertEqual(byName["bin/alias.sh"]?.formatSpecific["linkPath"], "run.sh")

        let unpacked = try XCTUnwrap(byName["bin/native.node"])
        XCTAssertEqual(unpacked.formatSpecific["unpacked"], "true")
        XCTAssertNotNil(unpacked.formatSpecific["unsupported"])
        XCTAssertThrowsError(try reader.read(unpacked)) { error in
            guard case KaitoError.unsupportedMethod = error else { return XCTFail("Expected unsupportedMethod, got \(error)") }
        }

        // reopen works and matches
        let reopened = try reader.reopen()
        XCTAssertEqual(reopened.entries, reader.entries)
        XCTAssertEqual(try reopened.read(XCTUnwrap(byName["package.json"])), hello)

        // Integrity checksum mismatch caught
        var corrupted = archive
        corrupted[corrupted.count - script.count - 1] ^= 0xFF
        let badReader = try ArchiveReader.open(data: corrupted)
        XCTAssertThrowsError(try badReader.read(XCTUnwrap(badReader.entries.first { $0.name == "package.json" }))) { error in
            guard case KaitoError.checksumMismatch = error else { return XCTFail("Expected checksumMismatch, got \(error)") }
        }
    }
    // MARK: - @electron/asar fixtures

    /// @electron/asar 4.3.4 の `asar pack` が書いた書庫を読み、`asar extract` の結果（manifest）と照合する。
    func testReadsAndExtractsElectronAsarFixture() throws {
        let fixture = try manifestEntry("app.asar.b64")
        let archive = try TestFixtures.base64("asar/app.asar")
        XCTAssertEqual(archive.sha256Hex, fixture["sha256"] as? String)
        XCTAssertEqual(try FormatDetector.detect(data: archive), .asar)
        let reader = try ArchiveReader.open(data: archive)
        let byName = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.name, $0) })

        let files = try XCTUnwrap(fixture["files"] as? [String: [String: Any]])
        let unpacked = try XCTUnwrap(fixture["unpacked"] as? [String])
        for (path, info) in files {
            let entry = try XCTUnwrap(byName[path], path)
            XCTAssertEqual(entry.kind, .file, path)
            XCTAssertEqual(entry.uncompressedSize, (info["size"] as? NSNumber)?.uint64Value, path)
            XCTAssertEqual(entry.posixPermissions, (info["executable"] as? Bool) == true ? 0o755 : 0o644, path)
            if unpacked.contains(path) {
                XCTAssertEqual(entry.formatSpecific["unpacked"], "true")
                XCTAssertThrowsError(try reader.read(entry)) { error in
                    guard case KaitoError.unsupportedMethod = error else { return XCTFail("\(path): \(error)") }
                }
            } else {
                XCTAssertEqual(try reader.read(entry).sha256Hex, info["sha256"] as? String, path)
                XCTAssertEqual(entry.formatSpecific["sha256"], info["sha256"] as? String, path)
            }
        }

        // header の link は root 相対、linkPath は asar extract が作る symlink の値と同じ。
        let headerLinks = try XCTUnwrap(fixture["headerLinks"] as? [String: String])
        let extractedLinks = try XCTUnwrap(fixture["extractedLinks"] as? [String: String])
        XCTAssertEqual(headerLinks["node_modules/.bin/foo"], "node_modules/foo/bin/foo.js")
        XCTAssertEqual(Set(headerLinks.keys), Set(extractedLinks.keys))
        for (path, expected) in extractedLinks {
            let entry = try XCTUnwrap(byName[path], path)
            XCTAssertEqual(entry.kind, .symlink, path)
            XCTAssertEqual(entry.formatSpecific["linkPath"], expected, path)
        }

        // Extractor で展開し、symlink の値と link 越しの中身を確かめる。
        let directory = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for entry in reader.entries where !unpacked.contains(entry.name) {
            _ = try reader.extract(entry, to: directory)
        }
        for (path, expected) in extractedLinks {
            let url = directory.appendingPathComponent(path)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: url.path), expected, path)
        }
        let index = try XCTUnwrap(files["index.js"]?["sha256"] as? String)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("node_modules/.bin/foo")).sha256Hex,
                       files["node_modules/foo/bin/foo.js"]?["sha256"] as? String)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("lib/up.js")).sha256Hex, index)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("alias.js")).sha256Hex, index)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("lib/foo-dir/package.json")).sha256Hex,
                       files["node_modules/foo/package.json"]?["sha256"] as? String)
    }

    /// root 自身への link を @electron/asar は空の値で書く（asar extract 自身は展開に失敗する）。
    func testLinkToArchiveRootFromElectronAsar() throws {
        let fixture = try manifestEntry("root-link.asar.b64")
        XCTAssertEqual(fixture["headerLinks"] as? [String: String], ["lib/root": ""])
        let reader = try ArchiveReader.open(data: TestFixtures.base64("asar/root-link.asar"))
        let link = try XCTUnwrap(reader.entries.first { $0.name == "lib/root" })
        XCTAssertEqual(link.formatSpecific["linkPath"], "..")

        let directory = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for entry in reader.entries { _ = try reader.extract(entry, to: directory) }
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("lib/root/lib/x.txt")), Data("x\n".utf8))
    }

    // MARK: - Symbolic links

    func testRootRelativeLinksBecomeLinkRelative() throws {
        let cases: [(parent: [String], link: String, expected: String)] = [
            ([], "index.js", "index.js"),
            ([], "", "."),
            ([], "a/b", "a/b"),
            (["a"], "", ".."),
            (["a", "b"], "a/b/c/x", "c/x"),
            (["a", "b"], "a/x", "../x"),
            (["a", "b"], "z/y", "../../z/y"),
            (["a", "b"], "a/b", "."),
            (["a", "b"], "a", ".."),
            (["a"], "./a//x/", "x"),
            (["node_modules", ".bin"], "node_modules/foo/bin/foo.js", "../foo/bin/foo.js"),
            (["a"], "a\\b", "../a\\b"),
            (["caf\u{E9}"], "cafe\u{301}/x", "../cafe\u{301}/x"),
        ]
        for (parent, link, expected) in cases {
            XCTAssertEqual(try AsarReader.linkTarget(link, parentComponents: parent), expected, "\(parent) \(link)")
        }
    }

    func testLinksOutsideTheArchiveRootAreRejected() throws {
        for link in ["/etc/passwd", "//x", "..", "../outside", "a/../../x", "a/..", "a\u{0}b"] {
            let archive = try buildAsar(headerJSON: ["files": ["dir": ["files": ["l": ["link": link]]]]], payload: Data())
            XCTAssertThrowsError(try ArchiveReader.open(data: archive), link) { error in
                guard case KaitoError.malformed = error else { return XCTFail("\(link): \(error)") }
            }
        }
    }

    // MARK: - Hostile headers

    func testInvalidEntryNamesAreRejected() throws {
        for name in ["..", ".", "", "a/b", "a\u{0}b"] {
            let archive = try buildAsar(headerJSON: ["files": [name: ["size": 0, "offset": "0"]]], payload: Data())
            XCTAssertThrowsError(try ArchiveReader.open(data: archive), name) { error in
                guard case KaitoError.malformed = error else { return XCTFail("\(name): \(error)") }
            }
        }
    }

    /// 区切りは byte で探す。結合文字などと一つの Character になった `/` も区切り。
    func testEntryNamesWithASeparatorInsideACharacterAreRejected() throws {
        for name in ["a/b", "a/\u{301}b", "a/\u{FF9E}b", "a/\u{1F3FB}b", "a\u{600}/b", "a\u{0}\u{301}b"] {
            let archive = try buildAsar(headerJSON: ["files": [name: ["size": 0, "offset": "0"]]], payload: Data())
            XCTAssertThrowsError(try ArchiveReader.open(data: archive), name) { error in
                XCTAssertEqual(error as? KaitoError, .malformed("ASAR entry name is invalid"), name)
            }
        }
    }

    func testInvalidSizesAndOffsetsAreRejected() throws {
        let payload = Data("payload".utf8)
        let malformed: [(String, [String: Any])] = [
            ("missing size", ["offset": "0"]),
            ("negative size", ["size": -1, "offset": "0"]),
            ("fractional size", ["size": 1.5, "offset": "0"]),
            ("boolean size", ["size": true, "offset": "0"]),
            ("string size", ["size": "7", "offset": "0"]),
            ("missing offset", ["size": 7]),
            ("non-numeric offset", ["size": 7, "offset": "abc"]),
            ("negative offset string", ["size": 7, "offset": "-1"]),
            ("negative offset number", ["size": 7, "offset": -1]),
            ("fractional offset", ["size": 7, "offset": 0.5]),
            ("not an object", ["files": 5]),
        ]
        for (label, node) in malformed {
            let archive = try buildAsar(headerJSON: ["files": ["f": node]], payload: payload)
            XCTAssertThrowsError(try ArchiveReader.open(data: archive), label) { error in
                guard case KaitoError.malformed = error else { return XCTFail("\(label): \(error)") }
            }
        }
        // 数値の offset も読める。
        let numeric = try buildAsar(headerJSON: ["files": ["f": ["size": 7, "offset": 0]]], payload: payload)
        let reader = try ArchiveReader.open(data: numeric)
        XCTAssertEqual(try reader.read(reader.entries[0]), payload)

        for (label, node) in [
            ("offset past end", ["size": 7, "offset": "1"]),
            ("size past end", ["size": 8, "offset": "0"]),
            ("huge offset", ["size": 1, "offset": "18446744073709551615"]),
        ] as [(String, [String: Any])] {
            let archive = try buildAsar(headerJSON: ["files": ["f": node]], payload: payload)
            XCTAssertThrowsError(try ArchiveReader.open(data: archive), label) { error in
                switch error {
                case KaitoError.truncated, KaitoError.malformed: break
                default: XCTFail("\(label): \(error)")
                }
            }
        }
    }

    func testHeaderSizesAndLimits() throws {
        let payload = Data("abc".utf8)
        let header: [String: Any] = ["files": ["d": ["files": ["e": ["files": ["f": ["size": 3, "offset": "0"]]]]]]]
        let archive = try buildAsar(headerJSON: header, payload: payload)
        XCTAssertEqual(try ArchiveReader.open(data: archive).entries.map(\.name), ["d/", "d/e/", "d/e/f"])

        func assertLimit(_ limits: ReadLimits, _ label: String) {
            XCTAssertThrowsError(try ArchiveReader.open(data: archive, options: ReaderOptions(limits: limits)), label) { error in
                guard case KaitoError.limitExceeded = error else { return XCTFail("\(label): \(error)") }
            }
        }
        assertLimit(ReadLimits(maxEntryCount: 2), "entry count")
        assertLimit(ReadLimits(maxPathComponentCount: 2), "path depth")
        assertLimit(ReadLimits(maxTotalMetadataSize: 64), "header size")
        assertLimit(ReadLimits(maxEntrySize: 2), "entry size")

        // pickle の大きさの食い違い
        var inconsistent = archive
        inconsistent[8] = 0xFF // header payload size > header pickle size
        XCTAssertThrowsError(try ArchiveReader.open(data: inconsistent)) { error in
            switch error {
            case KaitoError.malformed, KaitoError.unsupportedFormat: break
            default: XCTFail("\(error)")
            }
        }
        // header pickle が書庫より長い
        XCTAssertThrowsError(try AsarReader(source: DataByteSource(data: archive.prefix(40)), options: ReaderOptions())) { error in
            guard case KaitoError.truncated = error else { return XCTFail("\(error)") }
        }
        // JSON が壊れている
        var broken = archive
        broken[16] = 0x5B // '[' instead of '{'
        XCTAssertThrowsError(try AsarReader(source: DataByteSource(data: broken), options: ReaderOptions())) { error in
            guard case KaitoError.malformed = error else { return XCTFail("\(error)") }
        }
    }

    /// 深い入れ子は 512 KiB の stack の thread で開いても落ちない。
    func testDeepNestingOnASmallStack() throws {
        // 入れ子 200 以内（directory 90 段）は読める。
        var nested: [String: Any] = ["leaf.txt": ["size": 0, "offset": "0"]]
        for level in (0..<90).reversed() { nested = ["d\(level)": ["files": nested]] }
        let deep = try buildAsar(headerJSON: ["files": nested], payload: Data())
        let ok = openOnSmallStack(deep)
        XCTAssertNil(ok.error)
        XCTAssertEqual(ok.entryCount, 91)

        // 10 万段は解析の前に limitExceeded。
        let depth = 100_000
        var json = Data("{\"files\":".utf8)
        for _ in 0..<depth { json.append(Data("{\"d\":{\"files\":".utf8)) }
        json.append(Data("{}".utf8))
        json.append(Data(repeating: 0x7D, count: depth * 2 + 1))
        let hostile = buildAsar(json: json, payload: Data())
        XCTAssertEqual(try FormatDetector.detect(data: hostile), .asar)
        let rejected = openOnSmallStack(hostile)
        guard case KaitoError.limitExceeded? = rejected.error else { return XCTFail("\(String(describing: rejected.error))") }
    }

    /// BOM の無い UTF-16 / UTF-32 の header は、入れ子を数える前に malformed にする。JSONSerialization は
    /// これらも受け付けるため、UTF-8 前提の入れ子の数え方を素通りして stack overflow に至っていた。
    func testNonUTF8HeadersAreRejectedBeforeParsing() throws {
        // "files" の各文字を U+6622 などで包み、byte 列としては '"files"' が見える UTF-16LE の header。
        var text = "{\"\u{6622}\u{6C69}\u{7365}\":"
        let depth = 2_000
        text += String(repeating: "{\"d\":{\"files\":", count: depth) + "{}" + String(repeating: "}", count: depth * 2 + 1)
        for (label, encoding) in [("UTF-16LE", String.Encoding.utf16LittleEndian), ("UTF-32LE", .utf32LittleEndian)] {
            let json = try XCTUnwrap(text.data(using: encoding))
            let archive = buildAsar(json: json, payload: Data())
            XCTAssertThrowsError(try FormatDetector.detect(data: archive), label) { error in
                guard case KaitoError.unsupportedFormat = error else { return XCTFail("\(label): \(error)") }
            }
            let direct = openReaderOnSmallStack(archive)
            guard case KaitoError.malformed? = direct else { return XCTFail("\(label): \(String(describing: direct))") }
        }
        // 浅い UTF-16LE の header も同じ。
        let shallow = try XCTUnwrap("{\"files\":{}}".data(using: .utf16LittleEndian))
        XCTAssertThrowsError(try AsarReader(source: DataByteSource(data: buildAsar(json: shallow, payload: Data())), options: ReaderOptions())) { error in
            guard case KaitoError.malformed = error else { return XCTFail("\(error)") }
        }
        // 不正な UTF-8（孤立した継続 byte）も malformed。
        var invalid = Data("{\"files\":{\"a".utf8)
        invalid.append(0x80)
        invalid.append(Data("\":{\"size\":0,\"offset\":\"0\"}}}".utf8))
        XCTAssertThrowsError(try AsarReader(source: DataByteSource(data: buildAsar(json: invalid, payload: Data())), options: ReaderOptions())) { error in
            guard case KaitoError.malformed = error else { return XCTFail("\(error)") }
        }
    }

    private func openReaderOnSmallStack(_ data: Data) -> Error? {
        let result = SmallStackResult()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            do {
                _ = try AsarReader(source: DataByteSource(data: data), options: ReaderOptions())
            } catch {
                result.error = error
            }
            done.signal()
        }
        thread.stackSize = 512 * 1_024
        thread.start()
        done.wait()
        return result.error
    }

    // MARK: - Helpers

    private func manifestEntry(_ file: String) throws -> [String: Any] {
        let data = try Data(contentsOf: TestFixtures.url("asar/manifest.json"))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let fixtures = try XCTUnwrap(manifest["fixtures"] as? [[String: Any]])
        return try XCTUnwrap(fixtures.first { $0["file"] as? String == file })
    }

    private func buildAsar(json: Data, payload: Data) -> Data {
        let alignedJSON = (json.count + 3) & ~3
        var out = Data()
        out.appendLittleEndian(UInt32(4))
        out.appendLittleEndian(UInt32(8 + alignedJSON))
        out.appendLittleEndian(UInt32(4 + alignedJSON))
        out.appendLittleEndian(UInt32(json.count))
        out.append(json)
        if alignedJSON > json.count { out.append(Data(repeating: 0, count: alignedJSON - json.count)) }
        out.append(payload)
        return out
    }

    private final class SmallStackResult: @unchecked Sendable {
        var error: Error?
        var entryCount = 0
    }

    private func openOnSmallStack(_ data: Data) -> SmallStackResult {
        let result = SmallStackResult()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            do {
                result.entryCount = try ArchiveReader.open(data: data).entries.count
            } catch {
                result.error = error
            }
            done.signal()
        }
        thread.stackSize = 512 * 1_024
        thread.start()
        done.wait()
        return result
    }
}
