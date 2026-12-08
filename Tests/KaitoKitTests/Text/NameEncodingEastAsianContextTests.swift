import XCTest
@testable import KaitoKit

final class NameEncodingEastAsianContextTests: XCTestCase {
    func testWordBoundariesInFourHanTitlesWithoutALanguageHint() throws {
        let policy = EncodingPolicy.automatic(likelyLanguage: nil)
        for (title, name) in [("春季水库.jpg", "gb18030"), ("海岛书屋", "gb18030"), ("資料整理.jpg", "euc-jp")] {
            let encoding = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == name }?.encoding)
            let bytes = Array(try XCTUnwrap(title.data(using: encoding)))
            XCTAssertEqual(EncodingDetector.detect(bytes: bytes, policy: policy).string, title)
            let archive = try XCTUnwrap(EncodingDetector.detectArchiveEncoding(names: [Array("index.txt".utf8), bytes], policy: policy))
            XCTAssertEqual(String(data: Data(bytes), encoding: archive), title)
        }
    }

    func testConcurrentWordBreaksKeepEachReadingWithItsOwnName() throws {
        let jp = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == "euc-jp" }?.encoding)
        let gb = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == "gb18030" }?.encoding)
        let examples = try [("資料整理", jp), ("海島書屋", jp), ("春季水库", gb), ("海岛书屋", gb)].map { text, encoding in
            Array(try XCTUnwrap(text.data(using: encoding)))
        }
        let policy = EncodingPolicy.automatic(likelyLanguage: nil)
        let expected = examples.map { EncodingDetector.detect(bytes: $0, policy: policy).string }
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for step in 0..<32 {
                let index = (worker + step) % examples.count
                XCTAssertEqual(EncodingDetector.detect(bytes: examples[index], policy: policy).string, expected[index])
            }
        }
    }

    func testThaiLengthAndPostposedVowels() {
        func rules(_ text: String) -> [String] {
            NameEncodingScorer.orthography(text, language: "th").violations.map(\.rule)
        }
        for text in ["ฤๅ", "ฦๅ", "กา", "ระ"] { XCTAssertTrue(rules(text).isEmpty, text) }
        XCTAssertTrue(rules("กๅ").contains("th-length-mark-base"))
        XCTAssertTrue(rules("า").contains("th-postposed-vowel-initial"))
    }

    func testHanPunctuationDatesAndKoreanScriptRuns() throws {
        func score(_ text: String, _ name: String) throws -> Double {
            let index = try XCTUnwrap(NameEncodingCandidates.all.firstIndex { $0.name == name })
            let encoding = try XCTUnwrap(NameEncodingCandidates.all[index].encoding)
            let data = try XCTUnwrap(text.data(using: encoding))
            return try XCTUnwrap(NameEncodingScorer.score(text, bytes: Array(data), candidateIndex: index,
                                                          fromWindows: false)).score
        }
        XCTAssertGreaterThan(try score("中·文", "gb18030"), try score("中文·", "gb18030"))
        XCTAssertGreaterThan(try score("3月", "gb18030"), try score("月3", "gb18030"))
        XCTAssertGreaterThan(try score("國한말", "cp949"), try score("한國말", "cp949"))
    }

    func testFourByteZoneTracksGB18030CharacterBoundaries() throws {
        let gb = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == "gb18030" })
        let zones = gb.zones([0x41, 0x81, 0x30, 0x81, 0x30, 0xD6, 0xD0])
        XCTAssertEqual(zones.map(\.fourByteSequence), [false, true, false])
    }
}
