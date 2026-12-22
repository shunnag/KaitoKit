import Darwin
import Foundation
@testable import KaitoKit
import XCTest

/// resource fork の metadata は、同じ reader がこの root に作った data inode にだけ復元する。その判定が entry の数・順序・
/// 上書き・root の切り替えで変わらないことを、fork entry だけが持つ mode と更新時刻で見分ける。
final class ResourceForkIdentityScaleTests: XCTestCase {
    private static let dataMode: UInt64 = 0o640
    private static let forkMode: UInt64 = 0o750
    private static let dataTime: UInt64 = 1_500_000_000
    private static let forkTime: UInt64 = 1_600_000_000

    func testEveryForkRestoresMetadataOnItsOwnDataFile() throws {
        let count = 1_000
        let names = (0..<count).map { "d\($0 / 100)/f\($0 % 100)" }
        let archive = try TarTestSupport.makeTar(entries: names.enumerated().flatMap { index, name in
            [data(name, "data \(index)"), fork(name, "resource \(index)")]
        })
        // 書庫の順と、`kaito extract` と同じく fork を全 data file の後に回す順。
        for forksLast in [false, true] {
            let root = try temporaryRoot()
            let reader = try ArchiveReader.open(data: archive)
            let entries = forksLast
                ? reader.entries.filter { $0.index % 2 == 0 } + reader.entries.filter { $0.index % 2 == 1 }
                : reader.entries
            for entry in entries { _ = try reader.extract(entry, to: root) }
            for (index, name) in names.enumerated() {
                let url = root.appendingPathComponent(name)
                XCTAssertEqual(try Data(contentsOf: url), Data("data \(index)".utf8), name)
                XCTAssertEqual(try forkContents(url), Data("resource \(index)".utf8), name)
                XCTAssertTrue(try hasForkMetadata(url), name)
            }
        }
    }

    func testForkOnForeignFileIsNotTrustedAmongManyExtractedFiles() throws {
        let root = try temporaryRoot()
        let names = (0..<300).map { "f\($0)" }
        let reader = try ArchiveReader.open(data: TarTestSupport.makeTar(entries: names.map { data($0, $0) } + [
            fork("victim", "resource"),
            HandTarEntry(name: "alias", type: 0x31, linkName: "victim/..namedfork/rsrc"),
        ]))
        let victim = root.appendingPathComponent("victim")
        try Data("foreign".utf8).write(to: victim)
        let before = try status(victim)
        for entry in reader.entries.dropLast() { _ = try reader.extract(entry, to: root) }
        let after = try status(victim)
        XCTAssertEqual(after.st_ino, before.st_ino)
        XCTAssertEqual(after.st_mode, before.st_mode)
        XCTAssertFalse(try hasForkMetadata(victim))
        XCTAssertEqual(try Data(contentsOf: victim), Data("foreign".utf8))
        XCTAssertEqual(try forkContents(victim), Data("resource".utf8))
        // 信用しない data inode は hard link の target にもならない。
        XCTAssertThrowsError(try reader.extract(reader.entries[names.count + 1], to: root)) {
            XCTAssertEqual($0 as? KaitoError,
                           .malformed("hard-link target was not materialized by this archive reader"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("alias").path))
    }

    /// 上書きで置き換えられた inode は、別の名前で残っていても信用しない。
    func testReplacedDataInodeIsNoLongerTrusted() throws {
        let root = try temporaryRoot()
        let reader = try ArchiveReader.open(data: TarTestSupport.makeTar(entries: [
            data("image", "data"), fork("kept", "resource"), fork("image", "resource"),
        ]))
        let image = try reader.extract(reader.entries[0], to: root)
        let kept = root.appendingPathComponent("kept")
        try FileManager.default.linkItem(at: image, to: kept)
        let original = try status(image).st_ino
        _ = try reader.extract(reader.entries[0], to: root)
        XCTAssertNotEqual(try status(image).st_ino, original)
        XCTAssertEqual(try status(kept).st_ino, original)

        _ = try reader.extract(reader.entries[1], to: root)
        XCTAssertEqual(try forkContents(kept), Data("resource".utf8))
        XCTAssertFalse(try hasForkMetadata(kept))
        _ = try reader.extract(reader.entries[2], to: root)
        XCTAssertTrue(try hasForkMetadata(image))
    }

    /// 一つの inode を複数の entry が展開していれば、その一つを上書きしても残りの entry の分は信用し続ける。
    func testSharedInodeStaysTrustedWhileAnotherEntryStillNamesIt() throws {
        let root = try temporaryRoot()
        let reader = try ArchiveReader.open(data: TarTestSupport.makeTar(entries: [
            data("image", "data"),
            HandTarEntry(name: "alias", type: 0x31, linkName: "image"),
            fork("alias", "resource"),
        ]))
        for entry in reader.entries.prefix(2) { _ = try reader.extract(entry, to: root) }
        let image = root.appendingPathComponent("image"), alias = root.appendingPathComponent("alias")
        let original = try status(alias).st_ino
        XCTAssertEqual(try status(image).st_ino, original)
        _ = try reader.extract(reader.entries[0], to: root)
        XCTAssertNotEqual(try status(image).st_ino, original)

        _ = try reader.extract(reader.entries[2], to: root)
        XCTAssertEqual(try status(alias).st_ino, original)
        XCTAssertTrue(try hasForkMetadata(alias))
        XCTAssertFalse(try hasForkMetadata(image))
    }

    func testSwitchingRootsForgetsExtractedFiles() throws {
        let first = try temporaryRoot(), second = try temporaryRoot()
        let reader = try ArchiveReader.open(data: TarTestSupport.makeTar(entries: [
            data("image", "data"), fork("image", "resource"),
        ]))
        for root in [first, second] { _ = try reader.extract(reader.entries[0], to: root) }
        _ = try reader.extract(reader.entries[1], to: first)
        XCTAssertFalse(try hasForkMetadata(first.appendingPathComponent("image")))
        XCTAssertEqual(try forkContents(first.appendingPathComponent("image")), Data("resource".utf8))
    }

    private func data(_ name: String, _ contents: String) -> HandTarEntry {
        HandTarEntry(name: name, contents: Data(contents.utf8), mode: Self.dataMode, modificationTime: Self.dataTime)
    }

    private func fork(_ name: String, _ contents: String) -> HandTarEntry {
        HandTarEntry(name: name + "/..namedfork/rsrc", contents: Data(contents.utf8),
                     mode: Self.forkMode, modificationTime: Self.forkTime)
    }

    private func temporaryRoot() throws -> URL {
        let root = try TarTestSupport.temporaryDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func hasForkMetadata(_ url: URL) throws -> Bool {
        let information = try status(url)
        return UInt64(information.st_mode & 0o7777) == Self.forkMode
            && information.st_mtimespec.tv_sec == Int(Self.forkTime)
    }

    private func forkContents(_ url: URL) throws -> Data {
        try Data(contentsOf: url.appendingPathComponent("..namedfork/rsrc"))
    }

    private func status(_ url: URL) throws -> stat {
        var information = stat()
        guard Darwin.lstat(url.path, &information) == 0 else { throw KaitoError.io(errno) }
        return information
    }
}
