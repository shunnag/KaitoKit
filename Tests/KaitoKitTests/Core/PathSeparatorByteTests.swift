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
            for separator in ["/", "\\", "|"] {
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
    /// `refusesDots` が false の形式は `.` と `..` も component としてそのまま公開する（拒むのは Extractor）。
    private func assertSplits(separators: [String], refusesDots: Bool = true, refusal: (String) -> KaitoError,
                              file: StaticString = #filePath, line: UInt = #line,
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
                    guard refusesDots else {
                        let entry = try open(unsafe(separator), ReadLimits()).entries.first
                        XCTAssertEqual(entry.map { Self.bytes($0.pathComponents) }, Self.bytes(["a" + joint.before, dots, joint.after + "b"]),
                                       "\(label) \(dots)", file: file, line: line)
                        continue
                    }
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

    /// 空の file 一つの RAR 4。`unicode` は FHD_UNICODE（NUL の無い欄は UTF-8、あれば UTF-16 の詰めた形が続く）。
    private static func rar4(_ field: [UInt8], unicode: Bool) -> Data {
        RAR4BuilderTestCase().makeArchive(files: [.init(name: field, contents: Data(), flags: unicode ? RAR4FileFlag.unicode : 0)])
    }

    /// 仮の名前と NUL の後ろに、UTF-16 の code unit を 2 byte ずつそのまま（方式 2）並べた名前の欄。
    private static func rar4UTF16(_ name: String) -> [UInt8] {
        let units = Array(name.utf16)
        var field = [UInt8](repeating: UInt8(ascii: "_"), count: units.count) + [0, 0]
        for start in stride(from: 0, to: units.count, by: 4) {
            field.append(0b10_10_10_10)
            for unit in units[start..<min(start + 4, units.count)] { field.appendLittleEndian(unit) }
        }
        return field
    }

    func testRAR4() throws {
        let refusal = { (_: String) in KaitoError.limitExceeded("RAR4 path component count") }
        for encode in [{ Array($0.utf8) }, Self.rar4UTF16] as [(String) -> [UInt8]] {
            try assertSplits(separators: ["/", "\\"], refusesDots: false, refusal: refusal) { name, limits in
                try ArchiveReader.open(data: Self.rar4(encode(name), unicode: true), options: ReaderOptions(limits: limits))
            }
        }
        try assertSplitsCP932 { try ArchiveReader.open(data: Self.rar4($0, unicode: false), options: $1) }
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

    /// 1 byte の file 一つの、圧縮しない CAB。属性の 0x80 は名前が UTF-8 であることを表す。
    private static func cab(_ name: [UInt8], utf8: Bool) -> Data {
        var file: [UInt8] = []
        file.appendLittleEndian(UInt32(1))                  // 大きさ
        file += [UInt8](repeating: 0, count: 6)             // folder 内の位置、folder の番号
        file.appendLittleEndian(UInt16(0x5A21))
        file.appendLittleEndian(UInt16(0x6000))
        file.appendLittleEndian(UInt16(utf8 ? 0xA0 : 0x20))
        file += name + [0]
        var folder: [UInt8] = []
        folder.appendLittleEndian(UInt32(44 + file.count))
        folder += [1, 0, 0, 0]
        let block: [UInt8] = [0, 0, 0, 0, 1, 0, 1, 0, 7]    // checksum 無し、圧縮後と元の大きさ、本体
        var bytes = Array("MSCF".utf8) + [UInt8](repeating: 0, count: 32)
        bytes.putLittleEndian(UInt32(44 + file.count + block.count), at: 8)
        bytes.putLittleEndian(UInt32(44), at: 16)
        bytes.replaceSubrange(24..<30, with: [3, 1, 1, 0, 1, 0])
        return Data(bytes + folder + file + block)
    }

    func testCAB() throws {
        try assertSplits(separators: ["/", "\\"], refusesDots: false, refusal: { _ in .limitExceeded("cab path component count") }) { name, limits in
            try ArchiveReader.open(data: Self.cab(Array(name.utf8), utf8: true), options: ReaderOptions(limits: limits))
        }
        try assertSplitsCP932 { try ArchiveReader.open(data: Self.cab($0, utf8: false), options: $1) }
    }

    /// 空の member 一つの LHA。`codepage` が nil なら名前の文字 code を宣言しない。
    private static func lha(_ name: [UInt8], codepage: UInt32? = 65001, symlink: Bool = false) throws -> Data {
        try LHATestSupport.makeArchive(entries: [
            HandLHAEntry(rawName: name, method: symlink ? "-lhd-" : "-lh0-", headerLevel: 2, codepage: codepage,
                         permissions: symlink ? 0o120777 : 0o100644),
        ])
    }

    func testLHA() throws {
        try assertSplits(separators: ["/", "\\"], refusesDots: false, refusal: { _ in .limitExceeded("LHA path component count") }) { name, limits in
            try ArchiveReader.open(data: Self.lha(Array(name.utf8)), options: ReaderOptions(limits: limits))
        }
        try assertSplitsCP932 { try ArchiveReader.open(data: Self.lha($0, codepage: nil), options: $1) }
    }

    /// symlink は `名前|行き先` を一つの名前として持つ。
    func testLHASymbolicLinkTargets() throws {
        func assertLink(_ data: Data, options: ReaderOptions = ReaderOptions(), name: String, target: String, _ label: String, line: UInt = #line) throws {
            let entries = try ArchiveReader.open(data: data, options: options).entries
            XCTAssertEqual(entries.map(\.kind), [.symlink], label, line: line)
            XCTAssertEqual(entries.map { Self.bytes($0.pathComponents) }, [Self.bytes([name])], label, line: line)
            XCTAssertEqual(entries.map { $0.formatSpecific["linkPath"].map { Array($0.utf8) } }, [Array(target.utf8)], label, line: line)
        }
        for joint in Self.joints {
            let stored = "link" + joint.before + "|" + joint.after + "a" + joint.before + "\\" + joint.after + "b"
            try assertLink(Self.lha(Array(stored.utf8), symlink: true), name: "link" + joint.before,
                           target: joint.after + "a" + joint.before + "/" + joint.after + "b", Self.label("|", joint))
        }
        try assertLink(Self.lha(Array("link|".utf8) + [0xDE] + Array("a".utf8), codepage: nil, symlink: true),
                       options: ReaderOptions(encodingPolicy: .fixed(.shiftJIS)), name: "link", target: "\u{FF9E}a", "CP932")
    }

    // MARK: - 名前の末尾の区切り

    /// 末尾の区切りは直後に文字が無いので、直前の文字とだけ結び付く。
    private static let trailingJoints = joints.filter(\.after.isEmpty)

    func testLHATrailingSeparatorMarksADirectory() throws {
        for joint in Self.trailingJoints {
            for separator in ["/", "\\"] {
                let label = Self.label(separator, joint)
                let entries = try ArchiveReader.open(data: Self.lha(Array(("dir" + joint.before + separator).utf8))).entries
                XCTAssertEqual(entries.map(\.kind), [.directory], label)
                XCTAssertEqual(entries.map(\.rawName.isDirectoryHint), [true], label)
                XCTAssertEqual(entries.map { Array($0.name.utf8) }, [Array(("dir" + joint.before + "/").utf8)], label)
                XCTAssertEqual(entries.map { Self.bytes($0.pathComponents) }, [Self.bytes(["dir" + joint.before])], label)
            }
        }
    }

    /// DOS の directory 属性も Unix の mode も無い entry は、末尾の `/` だけが directory の印。
    func testZIPTrailingSlashMarksADirectory() throws {
        for joint in Self.trailingJoints {
            let label = Self.label("/", joint), name = "dir" + joint.before + "/"
            let entries = try ArchiveReader.open(data: ZipTestSupport.makeArchive(entries: [HandZipEntry(name: name)])).entries
            XCTAssertEqual(entries.map(\.kind), [.directory], label)
            XCTAssertEqual(entries.map(\.rawName.isDirectoryHint), [true], label)
            XCTAssertEqual(entries.map { Array($0.name.utf8) }, [Array(name.utf8)], label)
            XCTAssertEqual(entries.map { Self.bytes($0.pathComponents) }, [Self.bytes(["dir" + joint.before])], label)
        }
    }

    /// tar の種類は type flag で決まり、末尾の `/` は `isDirectoryHint` にだけ現れる。
    func testTarTrailingSlashSetsTheDirectoryHint() throws {
        for joint in Self.trailingJoints {
            let label = Self.label("/", joint), name = "dir" + joint.before + "/"
            let entries = try ArchiveReader.open(data: TarTestSupport.makeTar(entries: [HandTarEntry(name: name)])).entries
            XCTAssertEqual(entries.map(\.rawName.isDirectoryHint), [true], label)
            XCTAssertEqual(entries.map(\.kind), [.file], label)
            XCTAssertEqual(entries.map { Array($0.name.utf8) }, [Array(name.utf8)], label)
        }
    }

    // MARK: - 形式ごとの規則

    /// fixture の名前を `name` に替えた、resource fork のある MacBinary。
    private static func macBinary(_ name: [UInt8]) throws -> Data {
        var bytes = [UInt8](try TestFixtures.base64("macwrappers/readme.txt.bin"))
        bytes[MacBinaryHeader.filenameLengthOffset] = UInt8(name.count)
        let field = MacBinaryHeader.filenameOffset..<(MacBinaryHeader.filenameOffset + MacBinaryHeader.maximumFilenameLength)
        bytes.replaceSubrange(field, with: name + [UInt8](repeating: 0, count: field.count - name.count))
        let crc = MacBinaryHeader.computedCRC(bytes)
        bytes[MacBinaryHeader.crcOffset] = UInt8(crc >> 8)
        bytes[MacBinaryHeader.crcOffset + 1] = UInt8(truncatingIfNeeded: crc)
        return Data(bytes)
    }

    /// Mac の名前の `/` は区切りではなく、`:` に替えて一つの component にする。
    func testMacWrapperNamesReplaceTheSlash() throws {
        func assertName(_ stored: [UInt8], _ encoding: String.Encoding, _ name: String, _ label: String, line: UInt = #line) throws {
            let entries = try ArchiveReader.open(data: Self.macBinary(stored), options: ReaderOptions(encodingPolicy: .fixed(encoding))).entries
            XCTAssertEqual(entries.map { Self.bytes($0.pathComponents) }, [Self.bytes([name]), Self.bytes([name, "..namedfork", "rsrc"])], label, line: line)
            XCTAssertEqual(entries.map { Array($0.name.utf8) }, [Array(name.utf8), Array((name + "/..namedfork/rsrc").utf8)], label, line: line)
        }
        for joint in Self.joints {
            func name(_ separator: String) -> String { "a" + joint.before + separator + joint.after + "b" }
            try assertName(Array(name("/").utf8), .utf8, name(":"), Self.label("/", joint))
        }
        try assertName(Array("DIR/".utf8) + [0xDE] + Array("A.TXT".utf8), .shiftJIS, "DIR:\u{FF9E}A.TXT", "CP932")
    }

    /// 07070X の payload は名前を持たず、header の絶対 path の先頭に `.` を付けて公開する。
    func testRPMAbsoluteNamesGetALeadingDot() throws {
        let rpm = [UInt8](try TestFixtures.base64("container/rpm-stripped-v6-gzip.rpm"))
        let headerEnd = Int(try RpmHeader(source: DataByteSource(data: Data(rpm)), limits: ReadLimits()).payloadStart)
        let directory = Array("/usr/share/".utf8)
        let original = try ArchiveReader.open(data: Data(rpm)).entries.map { Array($0.name.utf8) }
        XCTAssertFalse(original.isEmpty)
        XCTAssertTrue(original.allSatisfy { $0.starts(with: [0x2E] + directory) })
        for joint in Self.joints where joint.before.isEmpty {
            let label = Self.label("/", joint), mark = Array(joint.after.utf8)
            // 先頭の `/` の直後を、長さを変えずに書き換える。
            var bytes = rpm
            for start in 0..<(headerEnd - directory.count) where rpm[start..<(start + directory.count)].elementsEqual(directory) {
                bytes.replaceSubrange((start + 1)..<(start + 1 + mark.count), with: mark)
            }
            let names = original.map { Array($0[..<2]) + mark + Array($0[(2 + mark.count)...]) }
            let entries = try ArchiveReader.open(data: Data(bytes)).entries
            XCTAssertEqual(entries.map { Array($0.name.utf8) }, names, label)
            XCTAssertEqual(entries.map(\.rawName.bytes), names, label)
            XCTAssertEqual(entries.map { Self.bytes($0.pathComponents) }, names.map { $0.split(separator: 0x2F).map(Array.init) }, label)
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

    /// `target` を行き先とする symbolic link 一つの WIM。
    private static func wim(target: String) throws -> Data {
        let tag: UInt32 = 0xA000_000C
        let name = target.utf16.flatMap(\.littleEndianBytes)
        // REPARSE_DATA_BUFFER。print name を空にし、substitute name だけを書く。
        var reparse = tag.littleEndianBytes
        for value in [12 + name.count, 0, 0, name.count, 0, 0, 0, 0] { reparse.appendLittleEndian(UInt16(value)) }
        var builder = WIMImageBuilder()
        let resource = builder.add(WIMImageBuilder.Resource(stored: Data(reparse + name)))
        builder.file("link", resource: resource)
        // builder は通常の file だけを書くので、DIRENTRY の属性と reparse tag を書き換える。
        var bytes = [UInt8](builder.build())
        let entry = try XCTUnwrap(bytes.firstRange(of: "link".utf16.flatMap(\.littleEndianBytes))).lowerBound - 102
        bytes.putLittleEndian(UInt32(0x420), at: entry + 8)
        bytes.putLittleEndian(tag, at: entry + 84)
        return Data(bytes)
    }

    /// 先頭の `\??\` を外し、`\` を `/` にする。
    func testWIMSymbolicLinkTargets() throws {
        for joint in Self.joints {
            func path(_ separator: String) -> String { "a" + joint.before + separator + joint.after + "b" }
            for (stored, target) in [(path("\\"), path("/")), ("\\??\\" + joint.after + "C:\\x", joint.after + "C:/x")] {
                let entries = try ArchiveReader.open(data: Self.wim(target: stored)).entries
                XCTAssertEqual(entries.map(\.kind), [.symlink], Self.label(stored, joint))
                XCTAssertEqual(entries.map { $0.formatSpecific["linkPath"].map { Array($0.utf8) } }, [Array(target.utf8)], Self.label(stored, joint))
            }
        }
    }

    func testUDFSymbolicLinkTargets() throws {
        try assertCountsLinkComponents(refusal: .limitExceeded("udf link component count")) { parts, limits in
            let image = UDFImageBuilder(length: 300, items: [.symlink("link", parts.joined(separator: "/"))])
            return try ArchiveReader.open(source: image.source, options: ReaderOptions(limits: limits))
        }
    }
}
