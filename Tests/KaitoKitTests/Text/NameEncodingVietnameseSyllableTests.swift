import XCTest
@testable import KaitoKit

final class NameEncodingVietnameseSyllableTests: XCTestCase {
    func testMarkedVowelsNeedASyllableToSupportVietnamese() {
        let rule = "vi-marked-syllable"
        func found(_ text: String) -> [NameEncodingScorer.Violation] {
            NameEncodingScorer.orthography(text, language: "vi").violations.filter { $0.rule == rule }
        }
        let marks = found("Nủrnberg")
        XCTAssertEqual(marks.map(\.offset), [1])
        XCTAssertEqual(marks.map(\.scalar), [0x1EE7])
        for text in ["đường", "Phượng", "bạn", "Berlin", "ở Berlin", "Sắ"] {
            XCTAssertTrue(found(text).isEmpty, text)
        }
    }
}
