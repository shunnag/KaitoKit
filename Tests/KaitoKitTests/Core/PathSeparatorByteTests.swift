import Foundation
@testable import KaitoKit
import XCTest

/// 書庫内 path の区切りは byte 0x2F（と、復号した DOS 名の `\`）で、Character ではない。区切りは隣の結合文字・半角の濁点・
/// 絵文字の修飾子などと一つの Character になるので、Character で分ける・探す reader は区切りを見落とす。
/// そのような名前も、区切りの見える名前と同じに分かれ、同じ誤りで拒まれることを形式ごとに確かめる。
final class PathSeparatorByteTests: XCTestCase {
    /// 区切りの直前と直後に置く文字。先頭の組は何も置かない比較用で、残りは区切りと一つの Character になる。
    private static let joints: [(before: String, after: String)] = [
        ("", ""), ("", "\u{301}"), ("", "\u{FF9E}"), ("", "\u{1F3FB}"), ("\u{600}", ""),
    ]

    private static func label(_ separator: String, _ joint: (before: String, after: String)) -> String {
        func scalars(_ text: String) -> String { text.unicodeScalars.map { String($0.value, radix: 16) }.joined() }
        return "[\(scalars(joint.before))]\(separator)[\(scalars(joint.after))]"
    }

    /// String の == は正準等価を同じとみなすので、byte で比べる。
    private static func bytes(_ parts: [String]) -> [[UInt8]] { parts.map { Array($0.utf8) } }

    func testJointsHideTheSeparatorFromCharacters() {
        for joint in Self.joints.dropFirst() {
            for separator in ["/", "\\"] {
                XCTAssertEqual((joint.before + separator + joint.after).count, 1, Self.label(separator, joint))
            }
        }
    }

    /// 区切りが隣の文字と結び付かない名前では、`replacingOccurrences` と同じ byte 列になる。
    func testReplacingBackslashesKeepsOrdinaryNames() {
        for name in ["", "a", "/", "\\", "a\\b/c", "\\\\server\\x\\", "a//b/", "日本\\語.txt", "表紙\\ソ.txt", "e\u{301}\\x", "が\\か\u{3099}", "\u{1F468}\u{200D}\u{1F469}\\x"] {
            XCTAssertEqual(Array(ArchivePath.replacingBackslashes(in: name).utf8),
                           Array(name.replacingOccurrences(of: "\\", with: "/").utf8), name)
        }
    }

    // MARK: - entry の名前

    /// component の分け方、`.` / `..` と component 数の上限を確かめる。`refusal` は区切りを `/` にした名前から誤りを作る。
    private func assertSplits(separators: [String], refusal: (String) -> KaitoError, file: StaticString = #filePath, line: UInt = #line,
                              open: (String, ReadLimits) throws -> ArchiveReader) throws {
        for joint in Self.joints {
            for separator in separators {
                let label = Self.label(separator, joint)
                func name(_ separator: String) -> String { ["a", "b", "c"].joined(separator: joint.before + separator + joint.after) }
                let entry = try XCTUnwrap(try open(name(separator), ReadLimits(maxPathComponentCount: 3)).entries.first, label, file: file, line: line)
                XCTAssertEqual(Array(entry.name.utf8), Array(name("/").utf8), label, file: file, line: line)
                XCTAssertEqual(Self.bytes(entry.pathComponents),
                               Self.bytes(["a" + joint.before, joint.after + "b" + joint.before, joint.after + "c"]), label, file: file, line: line)

                XCTAssertThrowsError(try open(name(separator), ReadLimits(maxPathComponentCount: 2)), label, file: file, line: line) {
                    XCTAssertEqual($0 as? KaitoError, refusal(name("/")), label, file: file, line: line)
                }
                for dots in [".", ".."] {
                    func unsafe(_ separator: String) -> String { "a" + joint.before + separator + dots + separator + joint.after + "b" }
                    XCTAssertThrowsError(try open(unsafe(separator), ReadLimits()), "\(label) \(dots)", file: file, line: line) {
                        XCTAssertEqual($0 as? KaitoError, refusal(unsafe("/")), "\(label) \(dots)", file: file, line: line)
                    }
                }
            }
        }
    }

    /// 半角の濁点は CP932 でも 1 byte（0xDE）で書ける。
    private func assertSplitsCP932(file: StaticString = #filePath, line: UInt = #line, open: ([UInt8], ReaderOptions) throws -> ArchiveReader) throws {
        for separator in [UInt8(ascii: "/"), UInt8(ascii: "\\")] {
            let name = Array("DIR".utf8) + [separator, 0xDE] + Array("A.TXT".utf8)
            let reader = try open(name, ReaderOptions(encodingPolicy: .fixed(.shiftJIS)))
            XCTAssertEqual(reader.entries.map { Self.bytes($0.pathComponents) }, [Self.bytes(["DIR", "\u{FF9E}A.TXT"])], "\(separator)", file: file, line: line)
            XCTAssertEqual(reader.entries.map(\.name), ["DIR/\u{FF9E}A.TXT"], "\(separator)", file: file, line: line)
        }
    }

    /// 空の file 一つの RAR 1.3。
    private static func rar13(_ name: [UInt8]) -> Data {
        var bytes = RAR13Reader.signature + [7, 0, 0]
        bytes += [UInt8](repeating: 0, count: 10)           // 圧縮後と元の大きさ、checksum
        bytes.appendLittleEndian(UInt16(21 + name.count))
        bytes += [0, 0, 0, 0, 0x20, 0, 10, UInt8(name.count), 0]
        return Data(bytes + name)
    }

    func testRAR13() throws {
        try assertSplits(separators: ["/", "\\"], refusal: { _ in .malformed("RAR1.3 entry path") }) { name, limits in
            try ArchiveReader.open(data: Self.rar13(Array(name.utf8)), options: ReaderOptions(limits: limits))
        }
        try assertSplitsCP932 { try ArchiveReader.open(data: Self.rar13($0), options: $1) }
    }

    /// 空の file 一つの ARJ。`flags` の 0x10 は名前が `/` 区切りであることを表す。
    private static func arj(_ name: [UInt8], flags: UInt8 = 0) -> Data {
        func header(_ name: [UInt8], fileType: UInt8) -> [UInt8] {
            let basic = [30, 11, 1, 0, flags, 0, fileType] + [UInt8](repeating: 0, count: 23) + name + [0, 0]
            var result: [UInt8] = [0x60, 0xEA]
            result.appendLittleEndian(UInt16(basic.count))
            result += basic
            result.appendLittleEndian(CRC32.checksum(basic))
            return result + [0, 0]
        }
        return Data(header(Array("A.ARJ".utf8), fileType: 2) + header(name, fileType: 0) + [0x60, 0xEA, 0, 0])
    }

    func testARJ() throws {
        let refusal = { (name: String) in KaitoError.malformed("arj file name \(name)") }
        try assertSplits(separators: ["/", "\\"], refusal: refusal) { name, limits in
            try ArchiveReader.open(data: Self.arj(Array(name.utf8)), options: ReaderOptions(limits: limits))
        }
        try assertSplits(separators: ["/"], refusal: refusal) { name, limits in
            try ArchiveReader.open(data: Self.arj(Array(name.utf8), flags: 0x10), options: ReaderOptions(limits: limits))
        }
        try assertSplitsCP932 { try ArchiveReader.open(data: Self.arj($0), options: $1) }
        // PATHSYM_FLAG のある名前の `\` は、隣の文字によらず名前の一部。
        for joint in Self.joints {
            let name = "a" + joint.before + "\\" + joint.after + "b"
            let reader = try ArchiveReader.open(data: Self.arj(Array(name.utf8), flags: 0x10))
            XCTAssertEqual(reader.entries.map { Self.bytes($0.pathComponents) }, [Self.bytes([name])], Self.label("\\", joint))
        }
    }

    /// Windows で作った RAR 5 の名前にある `\` は拒み、他の OS の名前では名前の一部とする。
    func testRAR5RefusesABackslashInWindowsNames() throws {
        for joint in Self.joints {
            let label = Self.label("\\", joint)
            let name = "a" + joint.before + "\\" + joint.after + "b"
            func archive(hostOS: UInt64) -> Data {
                RAR5TestSupport.archive(blocks: [RAR5TestSupport.storedFile(name: name, contents: Data(), hostOS: hostOS)])
            }
            XCTAssertThrowsError(try ArchiveReader.open(data: archive(hostOS: RAR5HostOS.windows)), label) {
                XCTAssertEqual($0 as? KaitoError, .malformed("RAR5 Windows file name contains a backslash"), label)
            }
            let unix = try ArchiveReader.open(data: archive(hostOS: RAR5HostOS.unix)).entries
            XCTAssertEqual(unix.map { Self.bytes($0.pathComponents) }, [Self.bytes([name])], label)
        }
    }

    /// fixture の directory を、`name` という長さ 0 の file 一つに置き換えた CHM。
    private static func chm(_ name: String) throws -> Data {
        var bytes = [UInt8](try TestFixtures.gzipBase64("chm/uncompressed.chm"))
        let directory = Int(try CHMHeader(Array(bytes.prefix(0x60)), sourceLength: UInt64(bytes.count)).directoryOffset)
        let chunk = directory + Int(bytes.littleEndian(at: directory + 8, as: UInt32.self))
        let chunkSize = Int(bytes.littleEndian(at: directory + 0x10, as: UInt32.self))
        let record = [UInt8(name.utf8.count)] + Array(name.utf8) + [0, 0, 0]
        bytes.replaceSubrange((chunk + 20)..<(chunk + 20 + record.count), with: record)
        bytes.putLittleEndian(UInt32(chunkSize - 20 - record.count), at: chunk + 4)
        bytes.putLittleEndian(UInt32.max, at: chunk + 0x10)
        bytes.putLittleEndian(UInt16(1), at: chunk + chunkSize - 2)
        return Data(bytes)
    }

    func testCHM() throws {
        let refusal = { (name: String) in KaitoError.malformed("chm entry name /\(name)") }
        try assertSplits(separators: ["/"], refusal: refusal) { name, limits in
            try ArchiveReader.open(data: Self.chm("/" + name), options: ReaderOptions(limits: limits))
        }
        for joint in Self.joints {
            let label = Self.label("/", joint)
            // 空の component は拒む。
            let empty = "a" + joint.before + "//" + joint.after + "b"
            XCTAssertThrowsError(try ArchiveReader.open(data: Self.chm("/" + empty)), label) {
                XCTAssertEqual($0 as? KaitoError, refusal(empty), label)
            }
            // 先頭の `/` は利用者の file の印、末尾の `/` は directory の印。
            let first = try ArchiveReader.open(data: Self.chm("/" + joint.after + "page.htm")).entries
            XCTAssertEqual(first.map { Self.bytes($0.pathComponents) }, [Self.bytes([joint.after + "page.htm"])], label)
            XCTAssertEqual(first.map(\.kind), [.file], label)
            XCTAssertEqual(first.map(\.rawName.bytes), [Array((joint.after + "page.htm").utf8)], label)
            let last = try ArchiveReader.open(data: Self.chm("/dir" + joint.before + "/")).entries
            XCTAssertEqual(last.map { Self.bytes($0.pathComponents) }, [Self.bytes(["dir" + joint.before])], label)
            XCTAssertEqual(last.map(\.kind), [.directory], label)
        }
    }

    func testHFSPlus() throws {
        for joint in Self.joints {
            let items: [HFSVolumeBuilder.Item] = [.folder("Volume", id: 2, parent: 1), .file("a" + joint.before + "/" + joint.after + "b", id: 16)]
            let volume = try HFSPlusVolume(source: DataByteSource(HFSVolumeBuilder(catalog: [items.map(\.record)]).data()), baseOffset: 0)
            XCTAssertThrowsError(try HFSVolumeListing(volume: volume, options: ReaderOptions()), Self.label("/", joint)) {
                XCTAssertEqual($0 as? KaitoError, .malformed("hfs+ item name"), Self.label("/", joint))
            }
        }
    }

    // MARK: - symlink の行き先

    /// 行き先の component 数の上限だけを確かめる。行き先の文字列は変えない。
    private func assertCountsLinkComponents(refusal: KaitoError, file: StaticString = #filePath, line: UInt = #line,
                                            open: ([String], ReadLimits) throws -> ArchiveReader) throws {
        for joint in Self.joints {
            let label = Self.label("/", joint)
            let parts = ["a" + joint.before, joint.after + "b" + joint.before, joint.after + "c"]
            let entries = try open(parts, ReadLimits(maxPathComponentCount: 3)).entries
            XCTAssertEqual(entries.map(\.kind), [.symlink], label, file: file, line: line)
            XCTAssertEqual(entries.map { Array(($0.formatSpecific["linkPath"] ?? "").utf8) }, [Array(parts.joined(separator: "/").utf8)],
                           label, file: file, line: line)
            XCTAssertThrowsError(try open(parts, ReadLimits(maxPathComponentCount: 2)), label, file: file, line: line) {
                XCTAssertEqual($0 as? KaitoError, refusal, label, file: file, line: line)
            }
        }
    }

    func testISOSymbolicLinkTargets() throws {
        try assertCountsLinkComponents(refusal: .limitExceeded("iso link component count")) { parts, limits in
            var image = ISOImageBuilder()
            let components = parts.flatMap { part -> [UInt8] in [0, UInt8(part.utf8.count)] + Array(part.utf8) }
            let systemUse = ISOImageBuilder.nm("link") + ISOImageBuilder.px(0o120777) + ISOImageBuilder.su("SL", [0] + components)
            image.root([image.file("LINK", payload: [], su: systemUse)], systemUse: ISOImageBuilder.sp())
            return try ArchiveReader.open(data: image.data, options: ReaderOptions(limits: limits))
        }
    }

    func testUDFSymbolicLinkTargets() throws {
        try assertCountsLinkComponents(refusal: .limitExceeded("udf link component count")) { parts, limits in
            let image = UDFImageBuilder(length: 300, items: [.symlink("link", parts.joined(separator: "/"))])
            return try ArchiveReader.open(source: image.source, options: ReaderOptions(limits: limits))
        }
    }
}
