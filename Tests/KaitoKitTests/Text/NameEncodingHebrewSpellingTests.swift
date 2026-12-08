import XCTest
@testable import KaitoKit

final class NameEncodingHebrewSpellingTests: XCTestCase {
    func testGereshInTransliterationsAndDoubledLetters() {
        func spelling(_ text: String) -> Double {
            NameEncodingScorer.orthography(text, language: "he").positive
        }
        XCTAssertGreaterThan(spelling("ג׳ירפה"), spelling("גירפה"))
        XCTAssertGreaterThan(spelling("ג'ירפה"), spelling("גירפה"))
        XCTAssertGreaterThan(spelling("ג’ירפה"), spelling("גירפה"))
        XCTAssertEqual(spelling("וג׳"), 0)
        XCTAssertGreaterThan(spelling("אוויר"), spelling("אויר"))
        XCTAssertEqual(spelling("דווי"), 0)
    }

    func testConsonantContextForShortI() {
        func rules(_ text: String) -> [String] {
            NameEncodingScorer.orthography(text, language: "ru").violations.map(\.rule)
        }
        XCTAssertTrue(rules("пйк").contains("cyr-short-i-between-consonants"))
        for text in ["райком", "бульйон", "майка"] {
            XCTAssertFalse(rules(text).contains("cyr-short-i-between-consonants"), text)
        }
    }

    func testShortLatinWordDensityRequiresTwoMarkedWords() {
        func score(_ text: String) -> Double {
            NameEncodingScorer.letterRules(text.unicodeScalars.map { NameEncodingScorer.traits($0.value) })
        }
        XCTAssertLessThan(score("áéí òù"), score("áéí où"))
        XCTAssertEqual(score("áéí A òù"), score("áéí A où"))
    }
}
