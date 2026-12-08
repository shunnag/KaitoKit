import XCTest
@testable import KaitoKit

final class NameEncodingHebrewDateTests: XCTestCase {
    func testMonthAfterHebrewDayPrefix() {
        func score(_ text: String) -> Double {
            NameEncodingScorer.orthography(text, language: "he").positive
        }
        for month in ["יולי", "תשרי"] {
            XCTAssertGreaterThan(score("12 ב" + month), score("32 ב" + month))
            XCTAssertEqual(score("132 ב" + month), score("32 ב" + month))
            XCTAssertEqual(score("x12 ב" + month), score("32 ב" + month))
        }
        XCTAssertEqual(score("12 ביוליה"), score("32 ביוליה"))
    }
}
