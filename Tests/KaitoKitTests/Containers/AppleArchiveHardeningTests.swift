import AppleArchive
import CryptoKit
import Foundation
@testable import KaitoKit
import System
import XCTest

/// Apple Archive の CKS・DAT の無い entry・上限・検出・敵対的な header（2026-12-01 の review）。
/// 正しい書庫は /usr/bin/aa と AppleArchive.framework（独立した writer）で試験の中で作る。
final class AppleArchiveHardeningTests: XCTestCase {
    // MARK: - CKS

    /// CKS は POSIX cksum。/usr/bin/cksum を独立した oracle にする。
    func testPOSIXCksumMatchesSystemCksum() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var generator = SystemRandomNumberGenerator()
        let payloads: [(String, Data)] = [
            ("empty", Data()),
            ("check", Data("123456789".utf8)),
            ("256", Data((0..<256).map { UInt8($0) })),
            ("random", Data((0..<70_000).map { _ in UInt8.random(in: 0...255, using: &generator) })),
        ]
        for (name, payload) in payloads {
            let url = dir.appendingPathComponent(name)
            try payload.write(to: url)
            let output = try run("/usr/bin/cksum", [url.path])
            let expected = try XCTUnwrap(UInt32(output.split(separator: " ")[0]), output)
            var cksum = POSIXCksum()
            payload.withUnsafeBytes { cksum.update($0) }
            XCTAssertEqual(cksum.value, expected, name)
        }
    }

    /// `aa archive -include-field cks` の書庫を読め、CKS を壊すと checksumMismatch になる。
    func testCKSFieldFromAAIsVerified() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try makeTree(in: dir)
        for algorithm in ["raw", "lzfse"] {
            let archive = dir.appendingPathComponent("cks-\(algorithm).aar")
            try runAA(["archive", "-d", src.path, "-o", archive.path, "-a", algorithm, "-include-field", "cks"])
            let reader = try ArchiveReader.open(url: archive)
            try assertTreeMatches(reader, src, algorithm)
        }
        // one.txt と empty.txt の CKS をそれぞれ 1 bit 壊す（空 file の CKS も照合する）。
        for name in ["one.txt", "empty.txt"] {
            var raw = try Data(contentsOf: dir.appendingPathComponent("cks-raw.aar"))
            let path = try XCTUnwrap(raw.firstRange(of: Data(name.utf8)))
            let marker = try XCTUnwrap(raw.firstRange(of: Data("CKSF".utf8), in: path.upperBound..<raw.endIndex))
            raw[marker.upperBound] ^= 0x01
            let reader = try ArchiveReader.open(data: raw)
            let failures = reader.entries.filter { $0.kind == .file }.filter { entry in
                do { _ = try reader.read(entry); return false } catch KaitoError.checksumMismatch { return true } catch { return false }
            }
            XCTAssertEqual(failures.map(\.name), [name])
        }
    }

    // MARK: - Entries without DAT

    /// AA_FLAG_ARCHIVE_DEDUPLICATE_DAT で書くと cluster の 1 件だけが DAT を持つ。他の file は同じ cluster の
    /// 中身を共有して読める。
    func testDeduplicatedClusterMembersShareData() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try makeTree(in: dir)
        let archive = dir.appendingPathComponent("dedup.aar")
        try writeDirectory(src, to: archive, compression: nil, flags: [.archiveDeduplicateData])
        let reader = try ArchiveReader.open(url: archive)
        try assertTreeMatches(reader, src, "dedup")
        // 中身を共有した（DAT の無い）file は自分の圧縮 byte を持たない。
        let shared = reader.entries.filter { $0.kind == .file && ($0.uncompressedSize ?? 0) > 0 && $0.compressedSize == nil }
        XCTAssertFalse(shared.isEmpty)
        XCTAssertTrue(reader.entries.allSatisfy { $0.formatSpecific["unsupported"] == nil })
        let one = try XCTUnwrap(reader.entries.first { $0.name == "one.txt" })
        let oneLink = try XCTUnwrap(reader.entries.first { $0.name == "one-link.txt" })
        XCTAssertNotNil(one.formatSpecific["hardLinkCluster"])
        XCTAssertEqual(one.formatSpecific["hardLinkCluster"], oneLink.formatSpecific["hardLinkCluster"])

        let compressed = dir.appendingPathComponent("dedup-lzfse.aar")
        try writeDirectory(src, to: compressed, compression: .lzfse, flags: [.archiveDeduplicateData])
        try assertTreeMatches(ArchiveReader.open(url: compressed), src, "dedup lzfse")
    }

    /// 通常の `aa archive` は hard link の両方に DAT を書く。cluster と xattr の印は公開したまま。
    func testHardLinksAndExtendedAttributesFromAA() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try makeTree(in: dir)
        _ = try run("/usr/bin/xattr", ["-w", "com.example.kaito", "value", src.appendingPathComponent("two.txt").path])
        let archive = dir.appendingPathComponent("plain.aar")
        try runAA(["archive", "-d", src.path, "-o", archive.path, "-a", "raw"])
        let reader = try ArchiveReader.open(url: archive)
        try assertTreeMatches(reader, src, "plain")
        let byName = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.name, $0) })
        XCTAssertNotNil(byName["two.txt"]?.formatSpecific["hardLinkCluster"])
        XCTAssertEqual(byName["two.txt"]?.formatSpecific["hardLinkCluster"], byName["two-link.txt"]?.formatSpecific["hardLinkCluster"])
        XCTAssertEqual(byName["two.txt"]?.formatSpecific["hasExtendedAttributes"], "true")
        // hard link の両方が自分の DAT を持つ。
        XCTAssertEqual(byName["two.txt"]?.compressedSize, 4)
        XCTAssertEqual(byName["two-link.txt"]?.compressedSize, 4)
    }

    /// `aa manifest` は SIZ と SH2 だけで DAT を持たない。一覧には SIZ を出し、読取は unsupportedMethod。
    func testManifestEntriesAreListedButNotReadable() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try makeTree(in: dir)
        let manifest = dir.appendingPathComponent("tree.manifest")
        try runAA(["manifest", "-d", src.path, "-o", manifest.path])
        XCTAssertEqual(try FormatDetector.detect(url: manifest), .appleArchive)
        let reader = try ArchiveReader.open(url: manifest)
        let byName = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.name, $0) })
        // 本文を出せない entry は大きさ不明（出力の上限に数えない）とし、SIZ は declaredSize に出す。
        let one = try XCTUnwrap(byName["one.txt"])
        XCTAssertNil(one.uncompressedSize)
        XCTAssertEqual(one.formatSpecific["declaredSize"], "4")
        XCTAssertEqual(one.formatSpecific["unsupported"], "Apple Archive entry without data (DAT)")
        XCTAssertThrowsError(try reader.read(one)) { error in
            guard case KaitoError.unsupportedMethod = error else { return XCTFail("\(error)") }
        }
        let empty = try XCTUnwrap(byName["empty.txt"])
        XCTAssertNil(empty.formatSpecific["unsupported"])
        XCTAssertEqual(try reader.read(empty), Data())

        // SIZ の合計が展開倍率の上限を超えても一覧できる（manifest は本文を持たない）。
        let manifestSize = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: manifest.path)[.size] as? NSNumber).uint64Value
        XCTAssertLessThan(manifestSize * 4, 200_000)
        var options = ReaderOptions()
        options.expansionLimit = ArchiveExpansionLimit(minimumAllowance: 0, maximumRatio: 4)
        XCTAssertEqual(try ArchiveReader.open(url: manifest, options: options).entries.count, reader.entries.count)
        var limits = ReadLimits()
        limits.maxEntrySize = 8
        XCTAssertEqual(try ArchiveReader.open(url: manifest, options: ReaderOptions(limits: limits)).entries.count, reader.entries.count)
    }

    /// DAT の無い file は SIZ と大きさの合う cluster の DAT を共有する。空の DAT の無い file も CKS を照合する。
    func testClusterSelectionAndEmptyFilesWithoutData() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = dir.appendingPathComponent("clusters.aar")
        let key = { (name: String) in ArchiveHeader.FieldKey(name) }
        try writeEntries([
            (.regularFile, "a.txt", nil, Data("ab".utf8)),
            (.regularFile, "b.txt", nil, Data("xyz".utf8)),
            (.regularFile, "c.txt", nil, nil),
            (.regularFile, "empty-good.txt", nil, nil),
            (.regularFile, "empty-bad.txt", nil, nil),
        ], to: archive, extraFields: [
            "a.txt": [.uint(key: key("HLC"), value: 1)],
            "b.txt": [.uint(key: key("SLC"), value: 7)],
            // HLC 1 の DAT は 2 byte で SIZ と合わないので、SLC 7 の DAT を使う。
            "c.txt": [.uint(key: key("HLC"), value: 1), .uint(key: key("SLC"), value: 7), .uint(key: key("SIZ"), value: 3)],
            "empty-good.txt": [.uint(key: key("SIZ"), value: 0), .hash(key: key("CKS"), hashFunction: .crc32, value: [0xFF, 0xFF, 0xFF, 0xFF])],
            "empty-bad.txt": [.uint(key: key("SIZ"), value: 0), .hash(key: key("CKS"), hashFunction: .crc32, value: [1, 2, 3, 4])],
        ])
        let reader = try ArchiveReader.open(url: archive)
        let byName = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.name, $0) })
        XCTAssertEqual(try reader.read(XCTUnwrap(byName["c.txt"])), Data("xyz".utf8))
        XCTAssertEqual(try reader.read(XCTUnwrap(byName["empty-good.txt"])), Data())
        XCTAssertThrowsError(try reader.read(XCTUnwrap(byName["empty-bad.txt"]))) { error in
            guard case KaitoError.checksumMismatch = error else { return XCTFail("\(error)") }
        }
    }

    /// block size が 0・128 MiB 超・辞書上限超の並列圧縮 stream は公開 API でも reader の error になる。
    func testBlockSizeLimitsThroughThePublicAPI() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try makeTree(in: dir)
        let archive = dir.appendingPathComponent("tree.aar")
        try runAA(["archive", "-d", src.path, "-o", archive.path, "-a", "lzfse"])
        let original = try Data(contentsOf: archive)
        func withBlockSize(_ size: UInt64) -> Data {
            var data = original
            data.replaceSubrange(4..<12, with: Data((0..<8).map { UInt8(truncatingIfNeeded: size >> (8 * (7 - $0))) }))
            return data
        }
        XCTAssertThrowsError(try ArchiveReader.open(data: withBlockSize(0))) { error in
            guard case KaitoError.malformed = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try ArchiveReader.open(data: withBlockSize(256 * 1_024 * 1_024))) { error in
            guard case KaitoError.unsupportedMethod = error else { return XCTFail("\(error)") }
        }
        let large = withBlockSize(64 * 1_024 * 1_024)
        XCTAssertEqual(try FormatDetector.detect(data: large), .appleArchive)
        var small = ReadLimits()
        small.maxDictionarySize = 1 * 1_024 * 1_024
        XCTAssertThrowsError(try ArchiveReader.open(data: large, options: ReaderOptions(limits: small))) { error in
            guard case KaitoError.limitExceeded = error else { return XCTFail("\(error)") }
        }
        // reopen(options:) は新しい options の復号並列数で展開 stream を開き直す（上限の変更は ArchiveReader が拒む）。
        let reader = try ArchiveReader.open(data: large)
        XCTAssertGreaterThan(reader.entries.count, 0)
        var serialOptions = ReaderOptions()
        serialOptions.decodeThreads = 1
        let serial = try reader.reopen(options: serialOptions)
        let entry = try XCTUnwrap(serial.entries.first { $0.name == "sub/large.bin" })
        XCTAssertEqual(try serial.read(entry), try Data(contentsOf: src.appendingPathComponent("sub/large.bin")))
    }

    // MARK: - Limits

    func testHeaderCountIsBoundedByTheEntryLimit() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("many", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        for index in 0..<40 { try Data("file \(index)\n".utf8).write(to: src.appendingPathComponent("f\(index).txt")) }
        let archive = dir.appendingPathComponent("many.aar")
        try runAA(["archive", "-d", src.path, "-o", archive.path])

        var limits = ReadLimits()
        limits.maxMetadataRecordCount = 8
        XCTAssertEqual(try ArchiveReader.open(url: archive, options: ReaderOptions(limits: limits)).entries.count, 40)
        limits.maxEntryCount = 10
        XCTAssertThrowsError(try ArchiveReader.open(url: archive, options: ReaderOptions(limits: limits))) { error in
            guard case KaitoError.limitExceeded = error else { return XCTFail("\(error)") }
        }
    }

    /// 展開後の stream の大半が DAT 以外の blob（ここでは 4 MiB の XAT）でも、入力比の上限で open を止める。
    /// entry の大きさは 1 byte なので、entry の宣言サイズを数える書庫共通の出力予算では止まらない。
    func testExpansionLimitBoundsTheDecompressedStream() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = dir.appendingPathComponent("xattr-bulk.aar")
        try writeEntries([(.regularFile, "a.txt", nil, Data("x".utf8))], to: archive, compression: .lzfse,
                         extraBlob: Data(repeating: 0, count: 4 * 1_024 * 1_024))
        XCTAssertEqual(try ArchiveReader.open(url: archive).entries.count, 1)
        var options = ReaderOptions()
        options.expansionLimit = ArchiveExpansionLimit(minimumAllowance: 0, maximumRatio: 4)
        XCTAssertThrowsError(try ArchiveReader.open(url: archive, options: options)) { error in
            guard case KaitoError.limitExceeded = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: - Detection

    func testCompressedStreamsAreProbedWithoutIndexing() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try makeTree(in: dir)
        for algorithm in ["lzfse", "lz4", "lzma", "zlib", "lzbitmap"] {
            let archive = dir.appendingPathComponent("tree-\(algorithm).aar")
            try runAA(["archive", "-d", src.path, "-o", archive.path, "-a", algorithm])
            let data = try Data(contentsOf: archive)
            let prefix = Array(data.prefix(12))
            XCTAssertEqual(
                AppleArchiveReader.probeCompressedStream(source: DataByteSource(data: data), prefix: prefix, limits: ReadLimits()),
                .archive, algorithm
            )
            XCTAssertEqual(try FormatDetector.detect(data: data), .appleArchive, algorithm)
        }

        // 同じ API で圧縮した archive でない payload は Apple Archive にしない（pbzx は従来どおり単一 stream）。
        let payload = Data(String(repeating: "not an archive\n", count: 512).utf8)
        for (compression, expected) in [
            (ArchiveCompression.lzfse, nil), (.lz4, nil), (.zlib, nil), (.lzbitmap, nil), (.lzma, ArchiveFormat.pbzx),
        ] as [(ArchiveCompression, ArchiveFormat?)] {
            let url = dir.appendingPathComponent("payload-\(compression.rawValue)")
            try compressBytes(payload, with: compression, to: url)
            let data = try Data(contentsOf: url)
            XCTAssertEqual(
                AppleArchiveReader.probeCompressedStream(source: DataByteSource(data: data), prefix: Array(data.prefix(12)), limits: ReadLimits()),
                .notArchive, "\(compression.rawValue)"
            )
            if let expected {
                XCTAssertEqual(try FormatDetector.detect(data: data), expected)
            } else {
                XCTAssertThrowsError(try FormatDetector.detect(data: data), "\(compression.rawValue)") { error in
                    guard case KaitoError.unsupportedFormat = error else { return XCTFail("\(error)") }
                }
            }
        }

        // block size 0 と 128 MiB 超
        var lzfse = try Data(contentsOf: dir.appendingPathComponent("tree-lzfse.aar"))
        lzfse.replaceSubrange(4..<12, with: Data(repeating: 0, count: 8))
        XCTAssertThrowsError(try AppleArchiveReader(source: DataByteSource(data: lzfse), options: ReaderOptions())) { error in
            guard case KaitoError.malformed = error else { return XCTFail("\(error)") }
        }
        lzfse.replaceSubrange(4..<12, with: Data([0, 0, 0, 0, 0x08, 0, 0, 1]))
        XCTAssertThrowsError(try AppleArchiveReader(source: DataByteSource(data: lzfse), options: ReaderOptions())) { error in
            guard case KaitoError.unsupportedMethod = error else { return XCTFail("\(error)") }
        }
    }

    func testTextThatStartsWithTheMagicIsNotDetected() {
        for text in ["AA01,AA02,AA03\n", "YAA1 notes\nmore text\n", "AA01\u{10}\u{0}TYP"] {
            XCTAssertThrowsError(try FormatDetector.detect(data: Data(text.utf8)), text) { error in
                guard case KaitoError.unsupportedFormat = error else { return XCTFail("\(text): \(error)") }
            }
        }
    }

    // MARK: - Hostile headers

    func testHostilePathsAndLinksDoNotEscapeOnExtraction() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = dir.appendingPathComponent("hostile.aar")
        try writeEntries([
            (.regularFile, "../../escape.txt", nil, Data("up".utf8)),
            (.regularFile, "/abs/x.txt", nil, Data("abs".utf8)),
            (.regularFile, "dir/../../y.txt", nil, Data("y".utf8)),
            (.directory, "dir", nil, nil),
            (.link, "dir/link", "../../outside", nil),
            (.regularFile, "ok.txt", nil, Data("ok".utf8)),
        ], to: archive)
        let reader = try ArchiveReader.open(url: archive)
        let names = reader.entries.map(\.name)
        XCTAssertTrue(names.contains("abs/x.txt"), "\(names)")
        XCTAssertFalse(names.contains { $0.hasPrefix("/") })

        let destination = dir.appendingPathComponent("out", isDirectory: true)
        var failed: [String] = []
        for entry in reader.entries {
            do { _ = try reader.extract(entry, to: destination) } catch { failed.append(entry.name) }
        }
        XCTAssertEqual(Set(failed), ["../../escape.txt", "dir/../../y.txt", "dir/link"])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("abs/x.txt")), Data("abs".utf8))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("ok.txt")), Data("ok".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("escape.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.deletingLastPathComponent().appendingPathComponent("escape.txt").path))
    }

    func testMalformedRawStreams() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = try makeTree(in: dir)
        let archive = dir.appendingPathComponent("raw.aar")
        try runAA(["archive", "-d", src.path, "-o", archive.path, "-a", "raw"])
        let raw = try Data(contentsOf: archive)

        // header の途中、blob の途中で切れた書庫
        for cut in [5, 20, 80, raw.count - 1] {
            XCTAssertThrowsError(try ArchiveReader.open(data: raw.prefix(cut)), "cut \(cut)") { error in
                switch error {
                case KaitoError.truncated, KaitoError.malformed, KaitoError.unsupportedFormat: break
                default: XCTFail("cut \(cut): \(error)")
                }
            }
        }
        // header 長が残りより長い
        var longHeader = raw
        longHeader[4] = 0xFF
        longHeader[5] = 0xFF
        XCTAssertThrowsError(try AppleArchiveReader(source: DataByteSource(data: longHeader), options: ReaderOptions())) { error in
            switch error {
            case KaitoError.truncated, KaitoError.malformed: break
            default: XCTFail("\(error)")
            }
        }
        // DAT の大きさが書庫の外へ出る
        var bigBlob = raw
        let dat = try XCTUnwrap(bigBlob.firstRange(of: Data("DATA".utf8)))
        bigBlob[dat.upperBound] = 0xFF
        bigBlob[dat.upperBound + 1] = 0xFF
        XCTAssertThrowsError(try ArchiveReader.open(data: bigBlob)) { error in
            switch error {
            case KaitoError.truncated, KaitoError.malformed: break
            default: XCTFail("\(error)")
            }
        }
        // PAT に NUL を入れても展開先の外へ出ない
        var nul = raw
        let name = try XCTUnwrap(nul.firstRange(of: Data("one.txt".utf8)))
        nul[name.lowerBound + 3] = 0
        if let reader = try? ArchiveReader.open(data: nul) {
            let destination = dir.appendingPathComponent("nul-out", isDirectory: true)
            for entry in reader.entries where entry.name.utf8.contains(0) {
                XCTAssertThrowsError(try reader.extract(entry, to: destination))
            }
        }
        // 圧縮 stream の途中を壊しても落ちない
        let lzfseURL = dir.appendingPathComponent("lzfse.aar")
        try runAA(["archive", "-d", src.path, "-o", lzfseURL.path, "-a", "lzfse"])
        var corrupt = try Data(contentsOf: lzfseURL)
        for index in stride(from: 40, to: min(corrupt.count, 120), by: 7) { corrupt[index] ^= 0x5A }
        do {
            let reader = try ArchiveReader.open(data: corrupt)
            for entry in reader.entries { _ = try? reader.read(entry) }
        } catch {
            switch error {
            case KaitoError.truncated, KaitoError.malformed, KaitoError.unsupportedFormat: break
            default: XCTFail("\(error)")
            }
        }
    }

    // MARK: - Damaged headers

    /// framework が書く field の符号化は全種類とも読め、一覧の値も変わらない。大きさが 4 GiB 以上の blob（C）は
    /// 本文を置けないので、2 byte の大きさ（A）を手で 8 byte に広げる。
    func testEveryFieldEncodingIsRead() throws {
        let large = Data(repeating: 0x5A, count: 70_000)
        func fields(data: ArchiveHeader.Field) -> [ArchiveHeader.Field] {
            [
                .uint(key: Self.key("TYP"), value: 0x46),
                .string(key: Self.key("PAT"), value: "a.txt"),
                .flag(key: Self.key("ZZA")),
                .uint(key: Self.key("ZZB"), value: 0x1234),
                .uint(key: Self.key("ZZC"), value: 0x1234_5678),
                .uint(key: Self.key("ZZD"), value: 0x1234_5678_9ABC),
                .timespec(key: Self.key("CTM"), value: timespec(tv_sec: 1_700_000_000, tv_nsec: 0)),
                .timespec(key: Self.key("BTM"), value: timespec(tv_sec: 1_700_000_000, tv_nsec: 5)),
                .hash(key: Self.key("ZZE"), hashFunction: .crc32, value: ContiguousArray(repeating: 1, count: 4)),
                .hash(key: Self.key("SH1"), hashFunction: .sha1, value: ContiguousArray(repeating: 2, count: 20)),
                .hash(key: Self.key("ZZF"), hashFunction: .sha256, value: ContiguousArray(repeating: 3, count: 32)),
                .hash(key: Self.key("SH3"), hashFunction: .sha384, value: ContiguousArray(repeating: 4, count: 48)),
                .hash(key: Self.key("SH5"), hashFunction: .sha512, value: ContiguousArray(repeating: 5, count: 64)),
                .string(key: Self.key("ZZG"), value: ""),
                data,
                .uint(key: Self.key("UID"), value: 501),
            ]
        }
        func check(_ archive: Data, _ expected: Data, _ label: String) throws {
            let reader = try AppleArchiveReader(source: DataByteSource(data: archive), options: ReaderOptions())
            XCTAssertEqual(reader.entries.map(\.name), ["a.txt"], label)
            let entry = try XCTUnwrap(reader.entries.first)
            XCTAssertEqual(entry.formatSpecific, ["uid": "501"], label)
            XCTAssertEqual(try reader.stream(for: entry, limits: ReadLimits()).readAll(), expected, label)
        }
        let small = rawEntry(fields(data: .blob(key: Self.key("DAT"), size: 4)), Data("one\n".utf8))
        for encoding in ["ZZA*", "TYP1", "ZZB2", "ZZC4", "ZZD8", "CTMS", "BTMT", "ZZEF", "SH1G", "ZZFH", "SH3I", "SH5J", "ZZGP", "DATA"] {
            XCTAssertNotNil(small.firstRange(of: Data(encoding.utf8)), encoding)
        }
        try check(small, Data("one\n".utf8), "A")
        let medium = rawEntry(fields(data: .blob(key: Self.key("DAT"), size: UInt64(large.count))), large)
        XCTAssertNotNil(medium.firstRange(of: Data("DATB".utf8)))
        try check(medium, large, "B")
        var wide = small
        wide.replaceSubrange(try XCTUnwrap(wide.firstRange(of: Data("DATA\u{4}\u{0}".utf8))), with: Data("DATC\u{4}\u{0}\u{0}\u{0}\u{0}\u{0}\u{0}\u{0}".utf8))
        let headerLength = Int(wide[4]) + Int(wide[5]) << 8 + 6
        wide[4] = UInt8(truncatingIfNeeded: headerLength)
        wide[5] = UInt8(truncatingIfNeeded: headerLength >> 8)
        try check(wide, Data("one\n".utf8), "C")
    }

    /// 書庫の外へ出る blob の誤りは、その後ろの壊れた key より先に出る。
    func testErrorsBeforeADamagedFieldKeyComeFirst() throws {
        var archive = rawEntry([
            .uint(key: Self.key("TYP"), value: 0x46), .string(key: Self.key("PAT"), value: "a.txt"),
            .blob(key: Self.key("DAT"), size: 1_000), .uint(key: Self.key("UID"), value: 501),
        ], Data())
        archive[try XCTUnwrap(archive.firstRange(of: Data("UID".utf8))).lowerBound] |= 0x80
        XCTAssertThrowsError(try ArchiveReader.open(data: archive)) { XCTAssertEqual($0 as? KaitoError, .truncated) }
    }

    /// framework の parser は key の byte を調べないが、Swift の ArchiveHeader は制御文字か ASCII でない byte を含む
    /// key の field を取り出すと trap し、process ごと落ちていた。
    func testDamagedFieldKeysAreMalformed() throws {
        let archive = rawArchiveWithEveryMetadataBlob()
        for key in ["TYP", "PAT", "MOD", "MTM", "ZZZ", "SH2", "CKS", "XAT", "DAT", "ACL"] {
            let range = try XCTUnwrap(archive.firstRange(of: Data(key.utf8)), key)
            for position in range {
                for value in [0x00, 0x1F, 0x80, archive[position] | 0x80, 0xFF] as [UInt8] {
                    var damaged = archive
                    damaged[position] = value
                    XCTAssertThrowsError(
                        try AppleArchiveReader(source: DataByteSource(data: damaged), options: ReaderOptions()),
                        "\(key) \(position) \(value)"
                    ) { error in
                        XCTAssertEqual(
                            error as? KaitoError, .malformed("Apple Archive entry header field key is invalid"),
                            "\(key) \(position) \(value)"
                        )
                    }
                }
                // 英大文字でなくても framework が受け取る key は、知らない field として読み飛ばす。
                for value in [0x20, 0x7F] as [UInt8] where key == "ZZZ" {
                    var unusual = archive
                    unusual[position] = value
                    XCTAssertEqual(try ArchiveReader.open(data: unusual).entries.count, 3, "\(position) \(value)")
                }
            }
        }

        // 公開 API からも、圧縮 stream の中の header でも、後ろの blob が書庫の外へ出ていても同じ誤りになる。
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var damaged = archive
        damaged[try XCTUnwrap(archive.firstRange(of: Data("XAT".utf8))).lowerBound] |= 0x80
        let compressed = dir.appendingPathComponent("damaged.aar")
        try compressBytes(damaged, with: .lzfse, to: compressed)
        var damagedTwice = damaged
        damagedTwice[try XCTUnwrap(archive.firstRange(of: Data("DATA".utf8))).upperBound + 1] = 0xFF
        for data in [damaged, try Data(contentsOf: compressed), damagedTwice] {
            assertMalformed { try ArchiveReader.open(data: data) }
        }
    }

    /// 小さい書庫のどの 1 byte を変えても、open と読取は値か KaitoError で終わる。
    func testOneByteChangesNeverTrap() throws {
        let plain = rawEntry([
            .uint(key: Self.key("TYP"), value: 0x46), .string(key: Self.key("PAT"), value: "a.txt"),
            .blob(key: Self.key("DAT"), size: 4),
        ], Data("one\n".utf8))
        for (name, archive) in [("plain", plain), ("metadata", rawArchiveWithEveryMetadataBlob())] {
            var opened = 0
            var rejected = 0
            for position in archive.indices {
                let original = archive[position]
                let values: Set<UInt8> = [0x00, 0x1F, 0x20, 0x7F, 0x80, 0xFF, original ^ 0x01, original ^ 0x20, original ^ 0x80]
                for value in values.sorted() where value != original {
                    var damaged = archive
                    damaged[position] = value
                    do {
                        let reader = try AppleArchiveReader(source: DataByteSource(data: damaged), options: ReaderOptions())
                        opened += 1
                        for entry in reader.entries {
                            do {
                                _ = try reader.stream(for: entry, limits: ReadLimits()).readAll()
                            } catch {
                                XCTAssertTrue(error is KaitoError, "\(name) \(position) \(value): \(error)")
                            }
                        }
                    } catch {
                        rejected += 1
                        XCTAssertTrue(error is KaitoError, "\(name) \(position) \(value): \(error)")
                    }
                }
            }
            XCTAssertGreaterThan(opened, 0, name)
            XCTAssertGreaterThan(rejected, 0, name)
        }
    }

    /// `ArchiveHeader.entryType` は 32 bit に収まらない TYP で trap し、process ごと落ちていた。
    func testEntryTypeBeyond32BitsIsMalformed() throws {
        func archive(type: UInt64, dataSize: UInt64 = 4) -> Data {
            rawEntry([
                .uint(key: Self.key("TYP"), value: type), .string(key: Self.key("PAT"), value: "a.txt"),
                .blob(key: Self.key("DAT"), size: dataSize),
            ], Data("one\n".utf8))
        }
        for type in [UInt64(1) << 32, 1 << 32 | 0x46, .max] {
            XCTAssertThrowsError(try ArchiveReader.open(data: archive(type: type)), "\(type)") {
                XCTAssertEqual($0 as? KaitoError, .malformed("Apple Archive entry type is invalid"), "\(type)")
            }
        }
        // 32 bit に収まる知らない種類はこれまでどおり一覧に出す。blob の誤りは種類の誤りより先に出る。
        XCTAssertEqual(try ArchiveReader.open(data: archive(type: UInt64(UInt32.max))).entries.map(\.kind), [.other])
        XCTAssertThrowsError(try ArchiveReader.open(data: archive(type: 1 << 32, dataSize: 1_000))) {
            XCTAssertEqual($0 as? KaitoError, .truncated)
        }
    }

    /// 先頭の `/` は、次の文字と一つの Character になっていても名前に残らない。
    func testLeadingSlashJoinedToTheNextScalarIsDropped() throws {
        for mark in ["", "\u{301}", "\u{FF9E}", "\u{1F3FB}"] {
            for slashes in ["/", "//"] {
                let archive = rawEntry([.uint(key: Self.key("TYP"), value: 0x46), .string(key: Self.key("PAT"), value: slashes + mark + "a/b")], Data())
                let entries = try ArchiveReader.open(data: archive).entries
                XCTAssertEqual(entries.map { Array($0.name.utf8) }, [Array((mark + "a/b").utf8)], mark)
                XCTAssertEqual(entries.map { $0.pathComponents.map { Array($0.utf8) } }, [[Array((mark + "a").utf8), [0x62]]], mark)
            }
        }
    }

    // MARK: - Helpers

    private static func key(_ name: String) -> ArchiveHeader.FieldKey { ArchiveHeader.FieldKey(name) }

    /// framework が符号化した header に blob の中身を続けた、非圧縮の entry 1 件。
    private func rawEntry(_ fields: [ArchiveHeader.Field], _ blobs: Data) -> Data {
        let header = ArchiveHeader()
        for field in fields { header.append(field) }
        return header.withAAEncodedData { Data($0) } + blobs
    }

    /// 中身のある file（XAT・DAT・ACL の blob と CKS・SH2 の hash を持つ）、中身を共有する file、symbolic link。
    private func rawArchiveWithEveryMetadataBlob() -> Data {
        let content = Data("one\n".utf8)
        var cksum = POSIXCksum()
        content.withUnsafeBytes { cksum.update($0) }
        let cksumBytes = ContiguousArray((0..<4).map { UInt8(truncatingIfNeeded: cksum.value >> (8 * $0)) })
        let shared = rawEntry([
            .uint(key: Self.key("TYP"), value: 0x46), .string(key: Self.key("PAT"), value: "a.txt"),
            .uint(key: Self.key("MOD"), value: 0o644), .flag(key: Self.key("ZZZ")),
            .timespec(key: Self.key("MTM"), value: timespec(tv_sec: 1_700_000_000, tv_nsec: 5)),
            .uint(key: Self.key("SLC"), value: 3),
            .hash(key: Self.key("SH2"), hashFunction: .sha256, value: ContiguousArray(SHA256.hash(data: content))),
            .hash(key: Self.key("CKS"), hashFunction: .crc32, value: cksumBytes),
            .blob(key: Self.key("XAT"), size: 3), .blob(key: Self.key("DAT"), size: 4), .blob(key: Self.key("ACL"), size: 5),
        ], Data([1, 2, 3]) + content + Data([1, 2, 3, 4, 5]))
        let sharing = rawEntry([
            .uint(key: Self.key("TYP"), value: 0x46), .string(key: Self.key("PAT"), value: "b.txt"),
            .uint(key: Self.key("SLC"), value: 3), .uint(key: Self.key("SIZ"), value: 4),
        ], Data())
        let link = rawEntry([
            .uint(key: Self.key("TYP"), value: 0x4C), .string(key: Self.key("PAT"), value: "c"),
            .string(key: Self.key("LNK"), value: "a.txt"),
        ], Data())
        return shared + sharing + link
    }

    /// one.txt と hard link、two.txt と hard link・clone・同じ中身の copy、空 file 2 個、大きな file。
    private func makeTree(in dir: URL) throws -> URL {
        let src = dir.appendingPathComponent("src", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: src.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("one\n".utf8).write(to: src.appendingPathComponent("one.txt"))
        try fm.linkItem(at: src.appendingPathComponent("one.txt"), to: src.appendingPathComponent("one-link.txt"))
        try Data("two\n".utf8).write(to: src.appendingPathComponent("two.txt"))
        try fm.linkItem(at: src.appendingPathComponent("two.txt"), to: src.appendingPathComponent("two-link.txt"))
        _ = try run("/bin/cp", ["-c", src.appendingPathComponent("two.txt").path, src.appendingPathComponent("two-clone.txt").path])
        try Data("two\n".utf8).write(to: src.appendingPathComponent("two-copy.txt"))
        try Data().write(to: src.appendingPathComponent("empty.txt"))
        try Data().write(to: src.appendingPathComponent("sub/empty2.txt"))
        try Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) }).write(to: src.appendingPathComponent("sub/large.bin"))
        return src
    }

    private func assertTreeMatches(_ reader: ArchiveReader, _ src: URL, _ label: String, file: StaticString = #filePath, line: UInt = #line) throws {
        var checked = 0
        for entry in reader.entries where entry.kind == .file {
            let expected = try Data(contentsOf: src.appendingPathComponent(entry.name))
            XCTAssertEqual(entry.uncompressedSize, UInt64(expected.count), "\(label) \(entry.name)", file: file, line: line)
            XCTAssertEqual(try reader.read(entry), expected, "\(label) \(entry.name)", file: file, line: line)
            checked += 1
        }
        XCTAssertEqual(checked, 9, label, file: file, line: line)
    }

    @discardableResult
    private func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errors = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            XCTFail("\(tool) failed (\(process.terminationStatus)): \(String(decoding: errors, as: UTF8.self))")
            throw KaitoError.malformed("\(tool) failed")
        }
        return String(decoding: output, as: UTF8.self)
    }

    private func runAA(_ arguments: [String]) throws {
        try run("/usr/bin/aa", arguments)
    }

    private func outputStream(_ url: URL, compression: ArchiveCompression?) throws -> (file: ArchiveByteStream, top: ArchiveByteStream, compressor: ArchiveByteStream?) {
        guard let file = ArchiveByteStream.fileStream(
            path: FilePath(url.path), mode: .writeOnly, options: [.create, .truncate],
            permissions: FilePermissions(rawValue: 0o644)
        ) else { throw KaitoError.io(EIO) }
        guard let compression else { return (file, file, nil) }
        guard let compressor = ArchiveByteStream.compressionStream(using: compression, writingTo: file) else {
            throw KaitoError.io(EIO)
        }
        return (file, compressor, compressor)
    }

    private func writeDirectory(_ src: URL, to url: URL, compression: ArchiveCompression?, flags: ArchiveFlags) throws {
        let streams = try outputStream(url, compression: compression)
        guard let encoder = ArchiveStream.encodeStream(writingTo: streams.top),
              let keys = ArchiveHeader.FieldKeySet("TYP,PAT,LNK,DAT,MOD,MTM,HLC,CLC,SLC,SIZ,SH2,CKS") else {
            throw KaitoError.io(EIO)
        }
        try encoder.writeDirectoryContents(archiveFrom: FilePath(src.path), keySet: keys, flags: flags)
        try encoder.close()
        try streams.compressor?.close()
        try streams.file.close()
    }

    private func writeEntries(
        _ entries: [(ArchiveHeader.EntryType, String, String?, Data?)], to url: URL,
        compression: ArchiveCompression? = nil, extraBlob: Data? = nil,
        extraFields: [String: [ArchiveHeader.Field]] = [:]
    ) throws {
        let streams = try outputStream(url, compression: compression)
        guard let encoder = ArchiveStream.encodeStream(writingTo: streams.top) else { throw KaitoError.io(EIO) }
        for (type, path, link, data) in entries {
            let header = ArchiveHeader()
            header.append(.uint(key: ArchiveHeader.FieldKey("TYP"), value: UInt64(type.rawValue)))
            header.append(.string(key: ArchiveHeader.FieldKey("PAT"), value: path))
            if let link { header.append(.string(key: ArchiveHeader.FieldKey("LNK"), value: link)) }
            header.append(.uint(key: ArchiveHeader.FieldKey("MOD"), value: type == .directory ? 0o755 : 0o644))
            if let data { header.append(.blob(key: ArchiveHeader.FieldKey("DAT"), size: UInt64(data.count))) }
            if let extraBlob { header.append(.blob(key: ArchiveHeader.FieldKey("XAT"), size: UInt64(extraBlob.count))) }
            for field in extraFields[path] ?? [] { header.append(field) }
            try encoder.writeHeader(header)
            if let data {
                try data.withUnsafeBytes { try encoder.writeBlob(key: ArchiveHeader.FieldKey("DAT"), from: $0) }
            }
            if let extraBlob {
                try extraBlob.withUnsafeBytes { try encoder.writeBlob(key: ArchiveHeader.FieldKey("XAT"), from: $0) }
            }
        }
        try encoder.close()
        try streams.compressor?.close()
        try streams.file.close()
    }

    private func compressBytes(_ payload: Data, with compression: ArchiveCompression, to url: URL) throws {
        let streams = try outputStream(url, compression: compression)
        _ = try payload.withUnsafeBytes { try streams.top.write(from: $0) }
        try streams.compressor?.close()
        try streams.file.close()
    }
}
