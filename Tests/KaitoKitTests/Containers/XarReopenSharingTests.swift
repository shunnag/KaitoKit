import CryptoKit
import Foundation
@testable import KaitoKit
import XCTest
import zlib

/// xar を開き直した reader が、同じ options で新しく開いた reader と同じ一覧・本文・誤りになること。
/// TOC の字句解析と予算は、受理する文書・誤りの種類と優先順位・上限の境を書き換え前の動きで固定する。
final class XarReopenSharingTests: XCTestCase {
    private struct Fixture {
        let name: String
        let bytes: Data
    }

    // MARK: - 書庫

    /// 28 byte の header、zlib の TOC、heap の順に並べる。heap の先頭 20 byte は圧縮した TOC の SHA-1。
    private static func archive(toc: String, payload: Data = Data()) throws -> Data {
        let xml = Data(toc.utf8)
        var length = compressBound(uLong(xml.count))
        var packed = Data(count: Int(length))
        let status = packed.withUnsafeMutableBytes { output in
            xml.withUnsafeBytes { input in
                compress2(output.bindMemory(to: UInt8.self).baseAddress, &length,
                          input.bindMemory(to: UInt8.self).baseAddress, uLong(xml.count), Z_DEFAULT_COMPRESSION)
            }
        }
        XCTAssertEqual(status, Z_OK)
        packed.count = Int(length)
        func bigEndian(_ value: Int, _ count: Int) -> [UInt8] {
            (0..<count).map { UInt8(truncatingIfNeeded: value >> ((count - 1 - $0) * 8)) }
        }
        var bytes = Data("xar!".utf8)
        for (value, count) in [(28, 2), (1, 2), (packed.count, 8), (xml.count, 8), (1, 4)] { bytes += bigEndian(value, count) }
        return bytes + packed + Data(Insecure.SHA1.hash(data: packed)) + payload
    }

    private static func member(_ fields: String) -> String {
        "<xar><toc><file id='1'><name>a</name>\(fields)</file></toc></xar>"
    }

    private func fixtures() throws -> [Fixture] {
        var fixtures = try ["xar-plain.xar", "xar-stored.xar", "xar-bzip2.xar", "xar-sha512.xar", "xar-lzma.xar",
                            "xar-xz.xar", "xar-links.xar", "xar-subdoc.xar", "xar-pkg.pkg"].map {
            Fixture(name: $0, bytes: try TestFixtures.base64("container/\($0)"))
        }
        // 本文が宣言した checksum と合わない member と、対応しない encoding の member。
        let data = "<data><offset>20</offset><length>5</length><size>5</size>"
        fixtures.append(Fixture(name: "damaged", bytes: try Self.archive(
            toc: Self.member(data + "<extracted-checksum style='md5'>00</extracted-checksum></data>"), payload: Data("hello".utf8))))
        fixtures.append(Fixture(name: "unsupported", bytes: try Self.archive(
            toc: Self.member(data + "<encoding style='application/x-unknown'/></data>"), payload: Data("hello".utf8))))
        fixtures.append(Fixture(name: "rich", bytes: try Self.archive(toc: Self.richTOC, payload: Data("hello".utf8))))
        return fixtures
    }

    // MARK: - 新しく開いた reader との比較

    /// 全 entry の本文か誤り。
    private func contents(_ reader: ArchiveReader) -> [ZipTestOutcome<Data>] {
        reader.entries.map { entry in ZipTestOutcome { try reader.read(entry) } }
    }

    private func assertSame(_ reopened: ArchiveReader, _ fresh: ArchiveReader, _ label: String) {
        XCTAssertEqual(reopened.format, .xar, label)
        XCTAssertEqual(reopened.entries, fresh.entries, label)
        XCTAssertEqual(reopened.nameCodec, fresh.nameCodec, label)
        XCTAssertEqual(reopened.maximumTotalOutputSize, fresh.maximumTotalOutputSize, label)
        XCTAssertEqual(contents(reopened), contents(fresh), label)
    }

    func testReopenEqualsAFreshOpenForEveryExecutionOption() throws {
        for fixture in try fixtures() {
            let primary = try ArchiveReader.open(data: fixture.bytes)
            let first = contents(primary)
            for (threads, latency, memory) in [(1, InputLatency.low, UInt64(0)), (4, .high, 8 << 20), (4, .automatic, 64 << 20)] {
                let label = "\(fixture.name) threads=\(threads) latency=\(latency)"
                var options = ReaderOptions()
                options.decodeThreads = threads
                options.inputLatency = latency
                options.limits.parallelDecodeMemory = memory
                let reopened = try primary.reopen(options: options)
                assertSame(reopened, try ArchiveReader.open(data: fixture.bytes, options: options), label)
                let again = try reopened.reopen()
                XCTAssertEqual(again.entries, primary.entries, label)
                XCTAssertEqual(contents(again), first, label)
            }
            XCTAssertEqual(contents(primary), first, fixture.name)
        }
    }

    /// 開き直しは source を読まないので、TOC の展開も解析もやり直さない。
    func testReopenDoesNotReadTheSource() throws {
        for fixture in try fixtures() {
            let source = CallCountingByteSource(DataByteSource(data: fixture.bytes))
            let primary = try ArchiveReader.open(source: source)
            XCTAssertGreaterThan(source.readCount, 0, fixture.name)
            var options = ReaderOptions()
            options.decodeThreads = 2
            options.inputLatency = .high
            source.reset()
            let reopened = try primary.reopen().reopen(options: options)
            XCTAssertEqual(source.readCount, 0, fixture.name)
            assertSame(reopened, try ArchiveReader.open(data: fixture.bytes, options: options), fixture.name)
        }
    }

    /// 読み出しで初めて効く上限は、開き直した reader でも同じ誤りになる。
    func testReopenKeepsLimitsThatOnlyReadingCanExceed() throws {
        for fixture in try fixtures() {
            for limits in [ReadLimits(maxInMemorySize: 3), ReadLimits(maxDictionarySize: 1)] {
                var options = ReaderOptions(limits: limits)
                let primary = try ArchiveReader.open(data: fixture.bytes, options: options)
                let expected = contents(try ArchiveReader.open(data: fixture.bytes, options: options))
                if limits.maxInMemorySize == 3 || ["xar-lzma.xar", "xar-xz.xar"].contains(fixture.name) {
                    XCTAssertTrue(expected.contains { if case .failure = $0 { true } else { false } }, fixture.name)
                }
                XCTAssertEqual(contents(try primary.reopen()), expected, fixture.name)
                options.decodeThreads = 2
                XCTAssertEqual(contents(try primary.reopen(options: options)), expected, fixture.name)
            }
        }
    }

    /// TOC の解析で効く上限を書庫の必要量より下げると、新しい open は limitExceeded、reopen は入力を読まずに変更そのものを拒む。
    func testReopenRejectsLimitsBelowTheArchivesNeeds() throws {
        let changes: [(String, (inout ReadLimits) -> Void)] = [
            ("maxEntryCount", { $0.maxEntryCount = 0 }), ("maxEntrySize", { $0.maxEntrySize = 1 }),
            ("maxMetadataSize", { $0.maxMetadataSize = 16 }), ("maxTotalMetadataSize", { $0.maxTotalMetadataSize = 40 }),
            ("maxPathComponentCount", { $0.maxPathComponentCount = 0 }),
            ("maxTotalUncompressedSize", { $0.maxTotalUncompressedSize = 1 }),
        ]
        for fixture in try fixtures() {
            let source = CallCountingByteSource(DataByteSource(data: fixture.bytes))
            let primary = try ArchiveReader.open(source: source)
            for (name, change) in changes {
                var options = ReaderOptions()
                change(&options.limits)
                XCTAssertThrowsError(try ArchiveReader.open(data: fixture.bytes, options: options), "\(fixture.name) \(name)") {
                    guard case KaitoError.limitExceeded = $0 else { return XCTFail("\(fixture.name) \(name): \($0)") }
                }
                source.reset()
                XCTAssertThrowsError(try primary.reopen(options: options), "\(fixture.name) \(name)") {
                    XCTAssertEqual($0 as? KaitoError,
                                   .unsupportedMethod("reopen cannot change limits (only parallelDecodeMemory may change)"), fixture.name)
                }
                XCTAssertEqual(source.readCount, 0, fixture.name)
            }
        }
    }

    /// checksum の照合は共有しない stream ごとの状態で、開き直した reader でも本文を返し終えた所で失敗する。
    func testReopenedReaderVerifiesPayloadChecksums() throws {
        let bytes = try XCTUnwrap(fixtures().first { $0.name == "damaged" }).bytes
        let reader = try ArchiveReader.open(data: bytes).reopen()
        let stream = try reader.stream(reader.entries[0])
        var head = [UInt8](repeating: 0, count: 1)
        XCTAssertEqual(try head.withUnsafeMutableBytes { try stream.read(into: $0) }, 1)
        XCTAssertEqual(head, Array("h".utf8))
        XCTAssertThrowsError(try stream.readAll()) { XCTAssertEqual($0 as? KaitoError, .malformed("xar checksum mismatch")) }
    }

    /// xar は暗号を扱わない。現在の password は引き継ぐが、一覧も本文も変わらない。
    func testReopenCarriesTheCurrentPassword() throws {
        for fixture in try fixtures() {
            let primary = try ArchiveReader.open(data: fixture.bytes)
            primary.password = "current"
            let reopened = try primary.reopen()
            XCTAssertEqual(reopened.password, "current", fixture.name)
            assertSame(reopened, try ArchiveReader.open(data: fixture.bytes, options: ReaderOptions(password: "current")), fixture.name)
        }
    }

    /// 途中まで読んだ stream は、後から開き直した reader の読み出しに影響されない。
    func testReopenedReadersReadIndependently() throws {
        let primary = try ArchiveReader.open(data: TestFixtures.base64("container/xar-plain.xar"))
        let entry = try XCTUnwrap(primary.entries.first { $0.name == "b.bin" })
        let expected = try primary.read(entry)
        let active = try primary.stream(entry)
        var head = [UInt8](repeating: 0, count: 100)
        let count = try head.withUnsafeMutableBytes { try active.read(into: $0) }
        for _ in 0..<3 {
            let reopened = try primary.reopen()
            XCTAssertEqual(try reopened.read(reopened.entries[entry.index]), expected)
        }
        XCTAssertEqual(try Data(head.prefix(count)) + active.readAll(), expected)
    }
}

// MARK: - TOC の字句解析と予算

extension XarReopenSharingTests {
    /// 宣言・処理命令・comment・CDATA・参照・属性・入れ子・未知の要素・ASCII 以外の空白を一つずつ含む TOC。
    private static let richTOC = """
    <?xml version="1.0" encoding="UTF-8"?>
    <?note before the root?>
    <!-- comment -->
    <xar>
     <toc>
      <creation-time>2026-09-09T08:23:30</creation-time>
      <checksum style="sha1">
       <offset>0</offset>
       <size> 20 </size>
      </checksum>
      <file id="1">
       <data>
        <length>5</length>
        <offset> 20
        </offset>
        <size>5</size>
        <extracted-checksum style='MD5'> 5d41402abc4b2a76b9719d911017c592 </extracted-checksum>
        <archived-checksum style="md5">00</archived-checksum>
       </data>
       <FinderCreateTime><nanoseconds>0</nanoseconds><time>1900-01-00T01:12:32</time></FinderCreateTime>
       <mtime>2026-09-09T08:23:30Z</mtime><group>wheel</group><gid>0</gid>
       <user>a&#x65E5;&amp;b</user><uid>501</uid><mode>0644</mode><type>file</type>
       <name enctype="base64">5pel5pys
        6KqeLnR4dA==</name>
      </file>\u{A0}\u{3000}&#32;
      <file id='2&apos;'>\t<type link="original">hardlink</type><name>日本<!-- split -->語 &lt;1&gt;<![CDATA[<raw> & ]] ]]></name></file>
      <file id="3"><type link="2'">hardlink</type><name> </name></file>
      <file id="7"><type link="3">hardlink</type><name>chain</name></file>
      <file id="4"><name>dir</name><type>directory</type>
       <file id="5"><name>link</name><type>symlink</type><link type="file">../a&quot;b</link></file>
       <file id="6"><name>leaf.bin</name><data><offset>1</offset><size>0</size><length>0</length></data></file>
      </file>
      <subdoc subdoc_name="x"><file><name>ghost&#33;</name></file>text ]] &gt;</subdoc>
     </toc>
    </xar>

    """

    /// 解析結果を一行にする。誤りの説明は種類ごとに違う前置きと文からなる。
    private func outcome(_ bytes: [UInt8], limits: ReadLimits = ReadLimits()) -> String {
        do {
            let toc = try XarTOC(bytes: bytes, limits: limits)
            let files = toc.files.map { node -> String in
                let data = node.data.map {
                    "\($0.offset),\($0.length),\($0.size),\($0.encoding ?? "-"),\($0.checksum ?? "-"),\($0.checksumStyle ?? "-")"
                }
                let fields = node.fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
                return ["\(node.parent ?? -1)", String(decoding: node.name, as: UTF8.self), node.type, node.hardlink ?? "-",
                        node.symlink ?? "-", data ?? "-", fields.joined(separator: ",")].joined(separator: "|")
            }
            let checksum = toc.checksum.map { "\($0.style ?? "-"),\($0.offset),\($0.size)" } ?? "-"
            return (["\(toc.metadataSize)", checksum] + files).joined(separator: ";")
        } catch { return String(describing: error) }
    }

    private func outcome(_ xml: String) -> String { outcome(Array(xml.utf8)) }

    private static let tokens = [
        "<", ">", "/", "&", ";", "=", "'", "\"", "-", "]", "!", "?", " ", "\n", "]]>", "]]", "--", "-->", "<!--", "<!---->", "<![CDATA[",
        "<![CDATA[ ]]>", "<!DOCTYPE", "<!doctype", "<!", "<?", "<?xml ", "<?xml?>", "<?p?>", "?>", "</", "/>", "&amp;", "&#32;", "&#x;",
        "&bad;", "\u{A0}", "\u{85}", "\u{3000}", "\u{1}", "\u{FFFE}", "日", "a", "0", " a='1'", "<a/>", "<file>", "</file>", "<name>",
        "</name>", "<toc>", "</toc>", "<xar>", "</xar>", "<name>n</name>",
    ]

    /// 記号の挿入・置換・削除・複製で構文の境目を動かす。8 回に 1 回は任意の byte を変える。
    private func mutate(_ bytes: [UInt8], _ random: inout ZipDeterministicRandom) -> [UInt8] {
        if random.next(8) == 0 { return Array(random.mutate(Data(bytes), operation: random.next(4))) }
        var bytes = bytes
        for _ in 0...random.next(3) {
            let offset = random.next(bytes.count)
            let token = Array(Self.tokens[random.next(Self.tokens.count)].utf8)
            switch random.next(4) {
            case 0: bytes.insert(contentsOf: token, at: offset)
            case 1: bytes.replaceSubrange(offset..<min(bytes.count, offset + 1 + random.next(8)), with: token)
            case 2: bytes.removeSubrange(offset..<min(bytes.count, offset + 1 + random.next(12)))
            default:
                let copy = Array(bytes[offset..<min(bytes.count, offset + 1 + random.next(40))])
                bytes.insert(contentsOf: copy, at: random.next(bytes.count))
            }
        }
        return bytes
    }

    /// 切断と変異の結果を、書き換え前の parser で作った写しと比べる。
    func testOutcomesOfCutAndMutatedTOCsAreUnchanged() {
        let bytes = Array(Self.richTOC.utf8)
        let cuts = (0...bytes.count).map { outcome(Array(bytes.prefix($0))) }
        XCTAssertEqual(Data(cuts.joined(separator: "\n").utf8).sha256Hex, "e2387d851756923186c0f2b8b0c5dec5438b3fb40adfb1208fccc9963fe361c7")
        var random = ZipDeterministicRandom(state: 46)
        let mutated = (0..<3_000).map { _ in outcome(mutate(bytes, &random)) }
        XCTAssertEqual(Data(mutated.joined(separator: "\n").utf8).sha256Hex, "b98c364ccb8ef6688484d0d98fee1a011da0be1ad4f26da560a17c9587c3bf13")
        // 変異が parser の各段に届いていること。
        let errors = Set(mutated.filter { !$0.contains(";") })
        XCTAssertEqual(errors.sorted(), [
            "Malformed archive: xar base64 name", "Malformed archive: xar decimal number", "Malformed archive: xar duplicate file field",
            "Malformed archive: xar file name", "Malformed archive: xar toc UTF-8", "Malformed archive: xar toc doctype",
            "Malformed archive: xar toc entity", "Malformed archive: xar toc markup", "Malformed archive: xar toc root",
            "Malformed archive: xar toc unexpected text", "Unsupported archive format",
        ])
        XCTAssertGreaterThan(mutated.filter { $0.contains(";") }.count, 100)
    }

    /// 要素の間・名前の中・root の外で、空白の扱いはそれぞれ違う。
    func testWhitespaceRunsKeepTheirMeaning() {
        func names(_ text: String) -> String { "256;-;-1|\(text)|file|-|-|-|" }
        func file(_ name: String) -> String { "<xar><toc><file><name>\(name)</name></file></toc></xar>" }
        // 名前の空白は本文。comment や CDATA で分かれた run はつながる。
        XCTAssertEqual(outcome(file(" \t")), names(" \t").replacingOccurrences(of: "256", with: "258"))
        XCTAssertEqual(outcome(file(" <!--c-->\n<![CDATA[ ]]>\r")), names(" \n \r").replacingOccurrences(of: "256", with: "260"))
        XCTAssertEqual(outcome(file(" a ")), names(" a ").replacingOccurrences(of: "256", with: "259"))
        XCTAssertEqual(outcome(file("&#32;")), names(" ").replacingOccurrences(of: "256", with: "257"))
        XCTAssertEqual(outcome(file("")), "Malformed archive: xar file name")
        // 要素の間は Foundation の空白まで受理する。
        let empty = "0;-"
        for text in [" \t\r\n", "\u{A0}", "\u{85}", "\u{2003}\u{3000}", "&#32;", "&#xA0; ", "<![CDATA[ ]]>", "<!---->"] {
            XCTAssertEqual(outcome("<xar>\(text)<toc>\(text)</toc>\(text)</xar>"), empty, text.debugDescription)
        }
        for text in ["a", " a", "&#65;", "]]", "<![CDATA[a]]>"] {
            XCTAssertEqual(outcome("<xar><toc>\(text)</toc></xar>"), "Malformed archive: xar toc unexpected text", text)
        }
        // root の外は復号した後の ASCII の空白だけ。CDATA は空白でも受理しない。
        for text in [" \t\r\n", "&#32;", " &#x9;&#10;"] {
            XCTAssertEqual(outcome("\(text)<xar><toc/></xar>\(text)"), empty, text.debugDescription)
        }
        for text in ["\u{A0}", "\u{3000}", "&#xA0;", "a", "<![CDATA[ ]]>"] {
            XCTAssertEqual(outcome("\(text)<xar><toc/></xar>"), "Malformed archive: xar toc markup", text.debugDescription)
            XCTAssertEqual(outcome("<xar><toc/></xar>\(text)"), "Malformed archive: xar toc markup", text.debugDescription)
        }
        // XML 宣言より前には空白も置けない。
        XCTAssertEqual(outcome("<?xml version='1.0'?><xar><toc/></xar>"), empty)
        for prefix in [" ", "\n", "&#32;", "<!---->", "<?p?>", "<?xml version='1.0'?>"] {
            XCTAssertEqual(outcome("\(prefix)<?xml version='1.0'?><xar><toc/></xar>"), "Malformed archive: xar toc markup", prefix)
        }
        XCTAssertEqual(outcome([0xEF, 0xBB, 0xBF] + Array("<?xml version='1.0'?><xar><toc/></xar>".utf8)), empty)
    }

    /// 一つの run では "]]>" の検査が参照の復号より先。
    func testTextErrorsKeepTheirPrecedence() {
        func inside(_ text: String) -> String { outcome("<xar><toc>\(text)</toc></xar>") }
        let markup = "Malformed archive: xar toc markup", entity = "Malformed archive: xar toc entity"
        let unexpected = "Malformed archive: xar toc unexpected text"
        for text in ["]]>", " ]]>", "]]]>", "a]]>b", "]]>&bad;", "&bad;]]>", "&bad]]>"] { XCTAssertEqual(inside(text), markup, text) }
        for text in ["&bad;", "&amp", "&", "a&;", "&#;", "&#x110000;", "&#0;", "& ;", "&AMP;", "&#X41;"] {
            XCTAssertEqual(inside(text), entity, text)
        }
        // 隣り合う run をまたぐ "]]>" と、参照で書いた ">" は区切りではない。
        for text in ["]]&gt;", "]]&#62;", "]]<!---->&gt;", "]&#93;>", "]>", "] ]>", "]]<!---->>"] { XCTAssertEqual(inside(text), unexpected, text) }
        // root の外でも、復号の誤りが空白以外の文字の誤りより先。
        XCTAssertEqual(outcome("a&bad;<xar/>"), entity)
        XCTAssertEqual(outcome("a]]>&bad;<xar/>"), markup)
        // 読み飛ばす要素の中でも同じ検査をする。
        for (text, error) in [("]]>", markup), ("&bad;", entity), ("<b c='&bad;'/>", entity), ("<b c='<'/>", markup)] {
            XCTAssertEqual(inside("<skipped>\(text)</skipped>"), error, text)
        }
        XCTAssertEqual(inside("<skipped>a &amp; ]] b<c d=']]>'/></skipped>"), "0;-")
    }

    /// "<" の次の byte で分かれる構文。未知の宣言と途中で終わる入力は markup の誤りになる。
    func testMarkupDispatchKeepsEveryRejection() {
        let markup = "Malformed archive: xar toc markup", doctype = "Malformed archive: xar toc doctype"
        for (text, error) in [
            ("<!DOCTYPE xar>", doctype), ("<!DOCTYPE", doctype), ("<!DOCTYPExar", doctype), ("<!doctype xar>", markup), ("<!DOCTYP", markup),
            ("<!ELEMENT a ANY>", markup), ("<!ENTITY a 'b'>", markup), ("<!", markup), ("<!-", markup), ("<!- a -->", markup), ("<!--", markup),
            ("<!--->", markup), ("<!-- a -- b -->", markup), ("<!-- a --->", markup), ("<!-- a", markup), ("<![cdata[ ]]>", markup),
            ("<![CDATA", markup), ("<![CDATA[ ]]", markup), ("<?", markup), ("<??>", markup), ("<? p?>", markup), ("<?p", markup),
            ("<?p ?", markup), ("<?p!?>", markup), ("<?XML?>", markup), ("<?xml?>", markup), ("</", markup), ("</>", markup),
            ("</ toc>", markup), ("</toc", markup), ("</toc a='1'>", markup), ("</xar>", markup), ("<", markup), ("<>", markup),
            ("< a/>", markup), ("<1/>", markup), ("<a", markup), ("<a/", markup), ("<a//>", markup), ("<a b/>", markup), ("<a b=/>", markup),
            ("<a b=''c=''/>", markup), ("<a b='' b=''/>", markup), ("<a ×=''/>", markup), ("<×/>", markup),
        ] {
            XCTAssertEqual(outcome("<xar><toc>\(text)</toc></xar>"), error, text)
            // 入力がその記号で終わる場合。
            XCTAssertEqual(outcome("<xar><toc>\(text)"), error, text)
        }
        for text in ["<!---->", "<!-- - -->", "<!--<!DOCTYPE a>-->", "<![CDATA[]]>", "<?p?>", "<?p <!DOCTYPE a> ?>", "<a/>", "<a />", "<a\n></a\t>",
                     "<a:b.c-d_1 e=\"'\" f='\"'/>", "<日本 語='1'/>", "<a><!DOCTYPE"] {
            let expected = text.hasSuffix("E") ? doctype : "0;-"
            XCTAssertEqual(outcome("<xar><toc>\(text)</toc></xar>"), expected, text)
        }
        XCTAssertEqual(outcome(""), markup)
        XCTAssertEqual(outcome("<"), markup)
        XCTAssertEqual(outcome("<!---->"), markup)
        XCTAssertEqual(outcome("<xar><toc/></xar><xar/>"), markup)
        XCTAssertEqual(outcome("<a/>"), "Malformed archive: xar toc root")
        XCTAssertEqual(outcome("<?xml encoding='UTF-16'?><xar><toc/></xar>"), "Unsupported archive format")
        XCTAssertEqual(outcome("<xar><toc>" + String(repeating: "<a>", count: 254)), markup)
        XCTAssertEqual(outcome("<xar><toc>" + String(repeating: "<a>", count: 255)), "Read limit exceeded: xar toc depth")
    }

    /// 既知の tag は大文字小文字を区別し、一つの file / data に一度だけ現れる。未知の tag は何度でも読み飛ばす。
    func testKnownTagsKeepTheirMeaning() {
        let markup = "Malformed archive: xar toc markup"
        func file(_ fields: String) -> String { outcome("<xar><toc><file><name>a</name>\(fields)</file></toc></xar>") }
        for tag in ["name", "type", "link", "mode", "mtime", "uid", "gid", "user", "group"] {
            XCTAssertEqual(file("<\(tag)>x</\(tag)><\(tag)>y</\(tag)>"), "Malformed archive: xar duplicate file field", tag)
            XCTAssertEqual(file(tag == "name" ? "" : "<\(tag)><a/></\(tag)>"), tag == "name" ? "257;-;-1|a|file|-|-|-|" : markup, tag)
            let upper = tag.uppercased()
            XCTAssertEqual(file("<\(upper)><a/></\(upper)><\(upper)/>"), "257;-;-1|a|file|-|-|-|", tag)
        }
        func data(_ fields: String) -> String { file("<data>\(fields)</data>") }
        let required = "<offset>1</offset><length>2</length><size>3</size>"
        XCTAssertEqual(data(required), "353;-;-1|a|file|-|-|1,2,3,-,-,-|")
        for tag in ["offset", "length", "size", "encoding", "extracted-checksum"] {
            XCTAssertEqual(data(required + "<\(tag)>1</\(tag)><\(tag)>1</\(tag)>"), "Malformed archive: xar duplicate data field", tag)
            XCTAssertEqual(data(required + "<\(tag)s><a/></\(tag)s><\(tag)s/>"), "353;-;-1|a|file|-|-|1,2,3,-,-,-|", tag)
        }
        XCTAssertEqual(file("<data>\(required)</data><data>\(required)</data>"), "Malformed archive: xar duplicate file field")
        XCTAssertEqual(data("<offset>1</offset><size>3</size>"), "Malformed archive: xar missing data field")
    }

    // MARK: - 上限

    /// 開いた結果か誤りを一行にする。
    private func outcome(archive: Data, limits: ReadLimits) -> String {
        do {
            let reader = try XarReader(source: DataByteSource(data: archive), options: ReaderOptions(limits: limits))
            return reader.entries.map { entry in
                let specific = entry.formatSpecific.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
                let fields = [entry.name, "\(entry.rawName.bytes)", "\(entry.pathComponents)", entry.kind.rawValue,
                              "\(entry.uncompressedSize ?? 0)/\(entry.compressedSize ?? 0)",
                              "\(entry.modificationDate?.timeIntervalSince1970 ?? -1)", "\(entry.posixPermissions ?? 0xFFFF)",
                              entry.methodDescription, specific.joined(separator: ",")]
                return fields.joined(separator: "|")
            }.joined(separator: ";")
        } catch { return String(describing: error) }
    }

    /// 上限を一つずつ上げ、どの値で何の誤りから成功に変わるかを固定する。誤りの文は超えた時点の合計を含む。
    func testLimitBoundariesAreUnchanged() throws {
        let archive = try Self.archive(toc: Self.richTOC, payload: Data("hello".utf8))
        var limits: [ReadLimits] = [ReadLimits()]
        limits += (0...8).map { ReadLimits(maxEntryCount: $0) }
        limits += (0...4).map { ReadLimits(maxPathComponentCount: $0) }
        limits += (0...6).map { ReadLimits(maxEntrySize: $0) }
        let size = UInt64(Self.richTOC.utf8.count)
        limits += (size - 2...size + 2).map { ReadLimits(maxMetadataSize: $0) }
        limits += stride(from: UInt64(0), through: 7_000, by: 11).map { ReadLimits(maxTotalMetadataSize: $0) }
        let transcript = limits.map { outcome(archive: archive, limits: $0) }
        XCTAssertEqual(transcript[0], [
            "日本語.txt|[230, 151, 165, 230, 156, 172, 232, 170, 158, 46, 116, 120, 116]|[\"日本語.txt\"]|file|5/5|1788942210.0|420|xar (stored)|extractedChecksum=5d41402abc4b2a76b9719d911017c592,extractedChecksumStyle=MD5,fileID=1,gid=0,group=wheel,uid=501,user=a日&b",
            "日本語 <1><raw> & ]] |[230, 151, 165, 230, 156, 172, 232, 170, 158, 32, 60, 49, 62, 60, 114, 97, 119, 62, 32, 38, 32, 93, 93, 32]|[\"日本語 <1><raw> & ]] \"]|file|0/0|-1.0|65535|xar (stored)|fileID=2'",
            " |[32]|[\" \"]|hardlink|0/0|-1.0|65535|xar (stored)|fileID=3,hardLinkTargetIndex=1,linkPath=日本語 <1><raw> & ]] ",
            "chain|[99, 104, 97, 105, 110]|[\"chain\"]|hardlink|0/0|-1.0|65535|xar (stored)|fileID=7,hardLinkTargetIndex=1,linkPath=日本語 <1><raw> & ]] ",
            "dir|[100, 105, 114]|[\"dir\"]|directory|0/0|-1.0|65535|xar (stored)|fileID=4",
            "dir/link|[100, 105, 114, 47, 108, 105, 110, 107]|[\"dir\", \"link\"]|symlink|0/0|-1.0|65535|xar (stored)|fileID=5,linkPath=../a\"b",
            "dir/leaf.bin|[100, 105, 114, 47, 108, 101, 97, 102, 46, 98, 105, 110]|[\"dir\", \"leaf.bin\"]|file|0/0|-1.0|65535|xar (stored)|fileID=6",
        ].joined(separator: ";"))
        XCTAssertEqual(Data(transcript.joined(separator: "\n").utf8).sha256Hex, "5e3719b0cdd9d933703d0a1f7be238140b01910fd61320446c3c0be2f7ead65b")
        // 受理する最小の合計。
        var low: UInt64 = 0, high: UInt64 = 1 << 20
        while low < high {
            let middle = (low + high) / 2
            if outcome(archive: archive, limits: ReadLimits(maxTotalMetadataSize: middle)) == transcript[0] { high = middle } else { low = middle + 1 }
        }
        XCTAssertEqual(low, 4785)
    }
}

// MARK: - 計測

/// KAITOKIT_XAR_PROBE=1 で、xar(1) と同じ並びの TOC を持つ書庫の解析・open・reopen の時間を `KAITOKIT-PROBE` 行で出す（無ければ skip）。
/// KAITOKIT_XAR_PROBE_DIR=<dir> は、既定の上限で開ける大きさの書庫を dir へ書くだけで測らない。`kaito bench` の新旧比較に使う。
extension XarReopenSharingTests {
    /// 512 byte の file を 1 directory に 50 件ずつ、深さ 3 の木に並べる。本文は全 file が heap の同じ範囲を指す。
    private static func tree(files: Int) throws -> (toc: String, archive: Data) {
        let payload = Data((0..<512).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let digest = Insecure.SHA1.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        var toc = """
        <?xml version="1.0" encoding="UTF-8"?>
        <xar>
         <toc>
          <creation-time>2026-09-09T08:23:30</creation-time>
          <checksum style="sha1">
           <offset>0</offset>
           <size>20</size>
          </checksum>

        """
        var identifier = 0
        func open(_ name: String, isDirectory: Bool, depth: Int) {
            identifier += 1
            let indent = String(repeating: " ", count: depth + 2)
            toc += "\(indent)<file id=\"\(identifier)\">\n"
            if !isDirectory {
                toc += """
                \(indent) <data>
                \(indent)  <length>512</length>
                \(indent)  <offset>20</offset>
                \(indent)  <size>512</size>
                \(indent)  <encoding style="application/octet-stream"/>
                \(indent)  <extracted-checksum style="sha1">\(digest)</extracted-checksum>
                \(indent)  <archived-checksum style="sha1">\(digest)</archived-checksum>
                \(indent) </data>

                """
            }
            toc += """
            \(indent) <FinderCreateTime>
            \(indent)  <nanoseconds>0</nanoseconds>
            \(indent)  <time>1970-01-01T00:00:00</time>
            \(indent) </FinderCreateTime>
            \(indent) <ctime>2026-09-09T08:23:30Z</ctime>
            \(indent) <mtime>2026-09-09T08:23:30Z</mtime>
            \(indent) <atime>2026-09-09T08:23:30Z</atime>
            \(indent) <group>staff</group>
            \(indent) <gid>20</gid>
            \(indent) <user>user</user>
            \(indent) <uid>501</uid>
            \(indent) <mode>0\(isDirectory ? 755 : 644)</mode>
            \(indent) <deviceno>16777231</deviceno>
            \(indent) <inode>\(84_194_118 + identifier)</inode>
            \(indent) <type>\(isDirectory ? "directory" : "file")</type>
            \(indent) <name>\(name)</name>

            """
        }
        func close(depth: Int) { toc += String(repeating: " ", count: depth + 2) + "</file>\n" }
        for index in 0..<files {
            if index % 500 == 0 { open("group-\(index / 500)", isDirectory: true, depth: 0) }
            if index % 50 == 0 { open("folder-\(index / 50)", isDirectory: true, depth: 1) }
            open("file-\(index).txt", isDirectory: false, depth: 2)
            close(depth: 2)
            if index % 50 == 49 || index == files - 1 { close(depth: 1) }
            if index % 500 == 499 || index == files - 1 { close(depth: 0) }
        }
        toc += " </toc>\n</xar>\n"
        return (toc, try archive(toc: toc, payload: payload))
    }

    func testScaleProbe() throws {
        guard ProcessInfo.processInfo.environment["KAITOKIT_XAR_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_XAR_PROBE=1 to measure xar open and reopen")
        }
        // 5 万件の TOC は既定の maxMetadataSize（16 MiB）を超える。
        let options = ReaderOptions(limits: ReadLimits(maxMetadataSize: 1 << 30, maxTotalMetadataSize: 1 << 31))
        for files in [5_000, 50_000, 100_000] {
            let (toc, archive) = try Self.tree(files: files)
            let bytes = Array(toc.utf8)
            var samples: [String: [Double]] = [:]
            func measure<T>(_ metric: String, _ operation: () throws -> T) rethrows -> T {
                let start = DispatchTime.now().uptimeNanoseconds
                let result = try operation()
                samples[metric, default: []].append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                return result
            }
            for _ in 0..<8 {
                XCTAssertGreaterThan(try measure("toc_ms", { try XarTOC(bytes: bytes, limits: options.limits) }).files.count, files)
                let reader = try measure("open_ms") { try ArchiveReader.open(data: archive, options: options) }
                let reopened = try measure("reopen_ms") { try reader.reopen() }
                XCTAssertEqual(reopened.entries.count, reader.entries.count)
            }
            for (metric, values) in samples.sorted(by: { $0.key < $1.key }) {
                // 最初の一回は暖機として捨てる。
                let sorted = values.dropFirst().sorted()
                print("KAITOKIT-PROBE\txar\tfiles=\(files)\t\(metric)\tmedian=\(sorted[sorted.count / 2])\tmin=\(sorted[0])")
            }
        }
    }

    func testWriteProbeArchives() throws {
        guard let path = ProcessInfo.processInfo.environment["KAITOKIT_XAR_PROBE_DIR"] else {
            throw XCTSkip("set KAITOKIT_XAR_PROBE_DIR to write the xar probe archives")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for files in [5_000, 14_000] {
            let url = directory.appendingPathComponent("xar-tree-\(files).xar")
            let archive = try Self.tree(files: files).archive
            XCTAssertGreaterThan(try ArchiveReader.open(data: archive).entries.count, files)
            try archive.write(to: url)
            print("KAITOKIT-PROBE\txar\tfiles=\(files)\tarchive\t\(url.path)")
        }
    }
}
