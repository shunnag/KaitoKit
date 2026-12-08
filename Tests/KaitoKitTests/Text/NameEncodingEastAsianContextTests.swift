import XCTest
@testable import KaitoKit

final class NameEncodingEastAsianContextTests: XCTestCase {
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
