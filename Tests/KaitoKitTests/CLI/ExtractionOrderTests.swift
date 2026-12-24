import Darwin
import Foundation
@testable import KaitoKit
import XCTest
import zlib

/// 書庫全体を安全に展開する順序。directory の日付と権限、後ろの entry を指す hard link、resource fork が最後まで残ること。
/// `kaito extract` の順序は、失敗の報告順と展開結果という外から見える形で固定する。
final class ExtractionOrderTests: XCTestCase {
    // MARK: - 比較の基準

    /// `kaito extract` が自分で組み立てていた順序の写し。実装に合わせて変えない。
    private func commandOrder(_ entries: [ArchiveEntry]) -> [Int] {
        var order: [Int] = []
        func extract(_ entry: ArchiveEntry) { order.append(entry.index) }
        var deferred: [ArchiveEntry] = []
        func isResourceFork(_ entry: ArchiveEntry) -> Bool {
            entry.kind == .file && entry.pathComponents.suffix(2).elementsEqual(["..namedfork", "rsrc"])
        }
        for entry in entries where entry.kind != .directory {
            if isResourceFork(entry) {
                deferred.append(entry)
            } else if entry.kind == .hardlink,
               let targetText = entry.formatSpecific["hardLinkTargetIndex"],
               let targetIndex = Int(targetText), targetIndex > entry.index {
                deferred.append(entry)
            } else { extract(entry) }
        }
        for entry in deferred where !isResourceFork(entry) { extract(entry) }
        for entry in deferred where isResourceFork(entry) { extract(entry) }
        let directories = entries
            .filter { $0.kind == .directory }
            .sorted {
                if $0.pathComponents.count != $1.pathComponents.count {
                    return $0.pathComponents.count > $1.pathComponents.count
                }
                return $0.index < $1.index
            }
        for entry in directories { extract(entry) }
        return order
    }

    // MARK: - 書庫

    private struct Fixture {
        let name: String
        let bytes: Data
    }

    /// 0 と 2 と 3 は入れ子の directory、1 は data file より前に置いた、名前だけが resource fork の member。
    private func forkTar() throws -> Data {
        try TarTestSupport.makeTar(entries: [
            HandTarEntry(name: "a/", type: 0x35, mode: 0o500, modificationTime: 1_000_000_000),
            HandTarEntry(name: "a/x/..namedfork/rsrc", contents: Data([3, 4])),
            HandTarEntry(name: "a/b/", type: 0x35, mode: 0o750, modificationTime: 1_100_000_000),
            HandTarEntry(name: "a/b/c/", type: 0x35, mode: 0o555, modificationTime: 1_200_000_000),
            HandTarEntry(name: "a/b/c/file", contents: Data([5])),
            HandTarEntry(name: "a/x", contents: Data([1, 2])),
            HandTarEntry(name: "a/b/alias", type: 0x31, linkName: "a/x"),
            HandTarEntry(name: "z/", type: 0x35, mode: 0o755, modificationTime: 1_300_000_000),
        ])
    }

    private struct XarMember {
        let name: String
        var type = "file"
        /// hard link は参照先の番号、symlink は path。
        var link = ""
        var data: Data?
        var mode = "0644"
        var date = "2005-01-01T00:00:00Z"
    }

    /// 2 は後ろの 8 を指す hard link、3 はその resource fork、9 は data file の無い resource fork。
    private let linkedMembers = [
        XarMember(name: "top", type: "directory", mode: "0500", date: "2001-01-01T00:00:00Z"),
        XarMember(name: "top/inner", type: "directory", mode: "0750", date: "2002-01-01T00:00:00Z"),
        XarMember(name: "top/inner/alias", type: "hardlink", link: "8"),
        XarMember(name: "top/inner/alias/..namedfork/rsrc", data: Data("fork".utf8)),
        XarMember(name: "top/inner/leaf", data: Data("leaf".utf8)),
        XarMember(name: "top/back", type: "hardlink", link: "4"),
        XarMember(name: "top/pointer", type: "symlink", link: "inner/leaf"),
        XarMember(name: "top/inner/deepest", type: "directory", mode: "0555", date: "2003-01-01T00:00:00Z"),
        XarMember(name: "target", data: Data("target".utf8)),
        XarMember(name: "only/..namedfork/rsrc", data: Data("only".utf8)),
    ]

    private func xar(_ members: [XarMember]) throws -> Data {
        var toc = "<xar><toc>"
        var heap = Data()
        for (index, member) in members.enumerated() {
            let target = member.type == "hardlink" ? " link='\(member.link)'" : ""
            toc += "<file id='\(index)'><name>\(member.name)</name><type\(target)>\(member.type)</type>"
            toc += "<mode>\(member.mode)</mode><mtime>\(member.date)</mtime>"
            if member.type == "symlink" { toc += "<link type='file'>\(member.link)</link>" }
            if let data = member.data {
                toc += "<data><offset>\(heap.count)</offset><length>\(data.count)</length><size>\(data.count)</size></data>"
                heap.append(data)
            }
            toc += "</file>"
        }
        let plain = Array((toc + "</toc></xar>").utf8)
        var length = compressBound(uLong(plain.count))
        var packed = [UInt8](repeating: 0, count: Int(length))
        let packing = compress2(&packed, &length, plain, uLong(plain.count), Z_BEST_COMPRESSION)
        XCTAssertEqual(packing, Z_OK)
        var bytes = Data("xar!".utf8)
        func append(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.bigEndian) { bytes.append(contentsOf: $0) }
        }
        append(UInt16(28)); append(UInt16(1)); append(UInt64(length)); append(UInt64(plain.count)); append(UInt32(0))
        bytes.append(contentsOf: packed.prefix(Int(length)))
        bytes.append(heap)
        return bytes
    }

    private func fixtures() throws -> [Fixture] {
        [
            Fixture(name: "forks.tar", bytes: try forkTar()),
            Fixture(name: "links.xar", bytes: try xar(linkedMembers + [XarMember(name: "fifo", type: "fifo")])),
            Fixture(name: "xar-plain.xar", bytes: try TestFixtures.base64("container/xar-plain.xar")),
            Fixture(name: "xar-links.xar", bytes: try TestFixtures.base64("container/xar-links.xar")),
            Fixture(name: "newc.cpio", bytes: try TestFixtures.base64("container/newc.cpio")),
            Fixture(name: "finder.zip", bytes: try TestFixtures.base64("appledouble/finder.zip")),
            Fixture(name: "mac.tar", bytes: try TestFixtures.base64("appledouble/mac.tar")),
            Fixture(name: "hfs.dmg", bytes: try TestFixtures.gzipBase64("dmg/hfs-zlib.dmg")),
            Fixture(name: "udf.img", bytes: try TestFixtures.gzipBase64("udf/udf201-512.img")),
            Fixture(name: "jp-sjis.sit", bytes: try Data(contentsOf: TestFixtures.url("stuffit/jp-sjis.sit"))),
        ]
    }

    // MARK: - 展開結果

    private func status(_ url: URL) throws -> stat {
        var information = stat()
        guard Darwin.lstat(url.path, &information) == 0 else { throw KaitoError.io(errno) }
        return information
    }

    private func assertDirectory(_ url: URL, mode: mode_t, date: Int, line: UInt = #line) throws {
        let information = try status(url)
        XCTAssertEqual(information.st_mode, S_IFDIR | mode, url.path, line: line)
        XCTAssertEqual(information.st_mtimespec.tv_sec, date, url.path, line: line)
        XCTAssertEqual(information.st_mtimespec.tv_nsec, 0, url.path, line: line)
    }

    private func resourceFork(_ url: URL) throws -> Data {
        try Data(contentsOf: url.appendingPathComponent("..namedfork/rsrc"))
    }

    private func assertForkTree(_ root: URL) throws {
        let a = root.appendingPathComponent("a")
        try assertDirectory(a, mode: 0o500, date: 1_000_000_000)
        try assertDirectory(a.appendingPathComponent("b"), mode: 0o750, date: 1_100_000_000)
        try assertDirectory(a.appendingPathComponent("b/c"), mode: 0o555, date: 1_200_000_000)
        try assertDirectory(root.appendingPathComponent("z"), mode: 0o755, date: 1_300_000_000)
        XCTAssertEqual(try Data(contentsOf: a.appendingPathComponent("b/c/file")), Data([5]))
        let data = a.appendingPathComponent("x"), alias = a.appendingPathComponent("b/alias")
        XCTAssertEqual(try status(data).st_ino, try status(alias).st_ino)
        for url in [data, alias] {
            XCTAssertEqual(try Data(contentsOf: url), Data([1, 2]))
            XCTAssertEqual(try resourceFork(url), Data([3, 4]))
        }
    }

    private func assertLinkedTree(_ root: URL) throws {
        let top = root.appendingPathComponent("top"), inner = top.appendingPathComponent("inner")
        try assertDirectory(top, mode: 0o500, date: 978_307_200)
        try assertDirectory(inner, mode: 0o750, date: 1_009_843_200)
        try assertDirectory(inner.appendingPathComponent("deepest"), mode: 0o555, date: 1_041_379_200)
        let target = root.appendingPathComponent("target"), alias = inner.appendingPathComponent("alias")
        XCTAssertEqual(try status(target).st_ino, try status(alias).st_ino)
        XCTAssertEqual(try Data(contentsOf: alias), Data("target".utf8))
        XCTAssertEqual(try resourceFork(target), Data("fork".utf8))
        let leaf = inner.appendingPathComponent("leaf"), back = top.appendingPathComponent("back")
        XCTAssertEqual(try status(leaf).st_ino, try status(back).st_ino)
        XCTAssertEqual(try Data(contentsOf: back), Data("leaf".utf8))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: top.appendingPathComponent("pointer").path), "inner/leaf")
        let only = root.appendingPathComponent("only")
        XCTAssertEqual(try Data(contentsOf: only), Data())
        XCTAssertEqual(try resourceFork(only), Data("only".utf8))
    }

    /// 書込み権の無い directory を含む一時 directory を消す。
    private func remove(_ temporary: URL) {
        for path in ["a", "top"] {
            for output in (try? FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil)) ?? [] {
                _ = Darwin.chmod(output.appendingPathComponent(path).path, 0o700)
                _ = Darwin.chmod(output.appendingPathComponent(path + "/b/c").path, 0o700)
            }
        }
        try? FileManager.default.removeItem(at: temporary)
    }

    // MARK: - kaito extract

    /// 失敗した entry の番号を報告順に並べたものと、最後の行。
    private func failures(extracting archive: URL, to output: URL) throws -> (indices: [Int], summary: String) {
        let result = try ZipTestSupport.run(try KaitoCLI.executableURL().path,
                                            arguments: ["extract", archive.path, "-o", output.path])
        XCTAssertEqual(result.terminationStatus, 1, archive.lastPathComponent)
        XCTAssertEqual(result.standardOutput, Data(), archive.lastPathComponent)
        let lines = String(decoding: result.standardError, as: UTF8.self).split(separator: "\n")
        let heading = "error: failed entry "
        let indices = try lines.dropLast().map { line in
            XCTAssertTrue(line.hasPrefix(heading), String(line))
            return try XCTUnwrap(Int(line.dropFirst(heading.count).prefix { $0 != " " }), String(line))
        }
        return (indices, String(lines.last ?? ""))
    }

    /// 展開先を通常 file で塞ぐと全 entry が失敗するので、報告に全体の順序が現れる。
    func testCommandAttemptsEveryEntryInTheSafeOrder() throws {
        let temporary = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let blocked = temporary.appendingPathComponent("blocked")
        try Data().write(to: blocked)
        for fixture in try fixtures() {
            let archive = temporary.appendingPathComponent(fixture.name)
            try fixture.bytes.write(to: archive)
            let entries = try ArchiveReader.open(url: archive).entries
            let failed = try failures(extracting: archive, to: blocked)
            XCTAssertEqual(failed.indices, commandOrder(entries), fixture.name)
            XCTAssertEqual(failed.summary, "error: \(entries.count) archive entries failed", fixture.name)
            switch fixture.name {
            case "forks.tar": XCTAssertEqual(failed.indices, [4, 5, 6, 1, 3, 2, 0, 7])
            case "links.xar": XCTAssertEqual(failed.indices, [4, 5, 6, 8, 10, 2, 3, 9, 7, 1, 0])
            default: break
            }
        }
    }

    /// 実体の展開が失敗した後の前方参照も、実体より後に報告する。
    func testCommandReportsAFailedTargetBeforeItsForwardLink() throws {
        let temporary = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let archive = temporary.appendingPathComponent("xar-plain.xar")
        try TestFixtures.base64("container/xar-plain.xar").write(to: archive)
        let output = temporary.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: output.appendingPathComponent("hard.txt"), withIntermediateDirectories: true)
        let failed = try failures(extracting: archive, to: output)
        XCTAssertEqual(failed.indices, [7, 1])
        XCTAssertEqual(failed.summary, "error: 2 archive entries failed")
    }

    func testCommandKeepsDirectoryMetadataLinksAndForks() throws {
        let temporary = try TarTestSupport.temporaryDirectory()
        defer { remove(temporary) }
        func extract(_ name: String, _ bytes: Data) throws -> URL {
            let archive = temporary.appendingPathComponent(name)
            try bytes.write(to: archive)
            let output = temporary.appendingPathComponent(name + "-out")
            try KaitoCLI.run(["extract", archive.path, "-o", output.path])
            return output
        }
        try assertForkTree(extract("forks.tar", forkTar()))
        try assertLinkedTree(extract("links.xar", xar(linkedMembers)))
    }

    // MARK: - extractionOrder()

    func testOrderEqualsTheCommandOrder() throws {
        for fixture in try fixtures() {
            let reader = try ArchiveReader.open(data: fixture.bytes)
            let order = reader.extractionOrder()
            XCTAssertEqual(order, commandOrder(reader.entries), fixture.name)
            XCTAssertEqual(order.sorted(), Array(reader.entries.indices), fixture.name)
            XCTAssertEqual(try reader.reopen().extractionOrder(), order, fixture.name)
        }
    }

    /// resource fork は path の末尾だけで見分ける。形式が fork と示さない普通の member も後に回る。
    func testPlainMemberNamedLikeAResourceForkIsDeferred() throws {
        let reader = try ArchiveReader.open(data: forkTar())
        XCTAssertEqual(reader.entries[1].pathComponents, ["a", "x", "..namedfork", "rsrc"])
        XCTAssertNil(reader.entries[1].formatSpecific["fork"])
        XCTAssertEqual(reader.extractionOrder(), [4, 5, 6, 1, 3, 2, 0, 7])
    }

    func testExtractingInOrderRestoresDirectoryMetadataLinksAndForks() throws {
        let temporary = try TarTestSupport.temporaryDirectory()
        defer { remove(temporary) }
        func extract(_ name: String, _ bytes: Data) throws -> URL {
            let reader = try ArchiveReader.open(data: bytes)
            let output = temporary.appendingPathComponent(name)
            for index in reader.extractionOrder() { _ = try reader.extract(reader.entries[index], to: output) }
            return output
        }
        try assertForkTree(extract("tar", forkTar()))
        try assertLinkedTree(extract("xar", xar(linkedMembers)))
    }

    private func entry(_ index: Int, _ kind: EntryKind, _ components: [String], target: String? = nil) -> ArchiveEntry {
        let name = components.joined(separator: "/")
        return ArchiveEntry(index: index, rawName: RawName(bytes: Array(name.utf8), declaredEncoding: .utf8, isDirectoryHint: kind == .directory),
                            name: name, pathComponents: components, kind: kind, uncompressedSize: 0, compressedSize: 0,
                            modificationDate: nil, posixPermissions: nil, isEncrypted: false, solidGroup: -1, crc32: nil,
                            methodDescription: "", formatSpecific: target.map { ["hardLinkTargetIndex": $0] } ?? [:])
    }

    /// 一つの形式では揃わない組合せ。自分自身や後ろの番号を指す link、読めない番号、file 以外の fork の名前、root の directory。
    func testOrderOfUnusualEntries() {
        let fork = ["a", "..namedfork", "rsrc"]
        let entries = [
            entry(0, .hardlink, ["self"], target: "0"), entry(1, .hardlink, ["forward"], target: "3"),
            entry(2, .hardlink, ["unreadable"], target: "x3"), entry(3, .file, ["a"], target: "9"),
            entry(4, .hardlink, fork, target: "9"), entry(5, .directory, fork), entry(6, .symlink, fork, target: "9"),
            entry(7, .file, ["..namedfork", "rsrc"]), entry(8, .file, fork + ["tail"]), entry(9, .file, ["a", "..namedfork", "RSRC"]),
            entry(10, .other, fork), entry(11, .directory, []), entry(12, .directory, ["d"]),
            entry(13, .hardlink, ["unresolved"]), entry(14, .hardlink, ["backward"], target: "3"), entry(15, .directory, ["e"]),
        ]
        let order = ArchiveReader.extractionOrder(of: entries)
        XCTAssertEqual(order, [0, 2, 3, 6, 8, 9, 10, 13, 14, 1, 4, 7, 5, 12, 15, 11])
        XCTAssertEqual(order, commandOrder(entries))
        XCTAssertEqual(ArchiveReader.extractionOrder(of: []), [])
    }

    func testOrderEqualsTheCommandOrderForGeneratedEntries() {
        var random = ZipDeterministicRandom(state: 0x4B41_4954_4F)
        let kinds: [EntryKind] = [.file, .file, .directory, .symlink, .hardlink, .hardlink, .other]
        for round in 0..<500 {
            let entries = (0..<random.next(40)).map { index in
                let parents = (0..<random.next(4)).map { _ in "d\(random.next(3))" }
                let name = random.next(3) == 0 ? ["..namedfork", "rsrc"] : ["f\(random.next(5))"]
                return entry(index, kinds[random.next(kinds.count)], parents + name,
                             target: random.next(4) == 0 ? nil : String(random.next(40)))
            }
            XCTAssertEqual(ArchiveReader.extractionOrder(of: entries), commandOrder(entries), "round \(round)")
        }
    }

    // MARK: - 圧縮 cpio の reopen

    /// 展開済みの image を持つ cpio（cpgz と pbzx）は、入力を読み直さず、出力の上限も引き継いで開き直す。
    func testStagedCpioReopenKeepsTheImageAndTheOutputLimit() throws {
        var cpio = CpioArchiveBuilder()
        cpio.record("dir", mode: 0o040755)
        cpio.record("dir/file", payload: Array("payload".utf8))
        cpio.trailer()
        for (name, bytes) in [("Payload.cpgz", try CompressedTarFramingTestSupport.gzip(cpio.data).data),
                              ("Payload", try TestFixtures.base64("pbzx/payload-xz.pbzx"))] {
            for inMemory: UInt64 in [.max, 0] {
                let label = "\(name) inMemory=\(inMemory)"
                var options = ReaderOptions(limits: ReadLimits(inMemorySingleFileLimit: inMemory))
                options.expansionLimit = .init(minimumAllowance: 0, maximumRatio: 100)
                let source = CountingByteSource(DataByteSource(data: bytes))
                let primary = try ArchiveReader.open(source: source, sourceURL: URL(fileURLWithPath: "/" + name), options: options)
                XCTAssertEqual(primary.format, .cpio, label)
                let contents = try primary.entries.map { try primary.read($0) }
                source.reset()
                let reopened = try primary.reopen().reopen(options: options)
                XCTAssertEqual(reopened.format, .cpio, label)
                XCTAssertEqual(reopened.entries, primary.entries, label)
                XCTAssertEqual(reopened.nameCodec, primary.nameCodec, label)
                XCTAssertEqual(reopened.maximumTotalOutputSize, UInt64(bytes.count) * 100, label)
                XCTAssertEqual(try reopened.entries.map { try reopened.read($0) }, contents, label)
                XCTAssertEqual(source.bytesRead, 0, label)
            }
        }
    }
}
