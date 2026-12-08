import XCTest
@testable import KaitoKit

final class NameEncodingWesternContextTests: XCTestCase {
    func testSpacingAndFractionContext() {
        func score(_ s: String, _ i: Int) -> Double? {
            NameEncodingScorer.symbolScore(s.unicodeScalars.map { NameEncodingScorer.traits($0.value) }, at: i)
        }
        XCTAssertEqual(score("c½ur", 1), -4)
        XCTAssertEqual(score("1½ litres", 1), 0)
        XCTAssertEqual(score("½ tasse", 0), 0)
        XCTAssertEqual(score("¦ab", 0), -4)
        XCTAssertEqual(score("¦ ab", 0), 0)
        XCTAssertEqual(score("A¦12", 1), 0)
        XCTAssertEqual(score("3½m", 1), 0)
        XCTAssertEqual(score("¦", 0), 0)
    }

    func testVietnameseHornAndBreveInSyllableContext() {
        func invalid(_ text: String) -> Bool {
            NameEncodingScorer.orthography(text, language: "vi").violations.contains { $0.rule == "vi-marked-syllable" }
        }
        XCTAssertTrue(invalid("Hươrn"))
        for text in ["tươi", "ăn", "căn", "ơ", "Ư"] { XCTAssertFalse(invalid(text), text) }
        XCTAssertTrue(NameEncodingScorer.vietnameseEvidence("Ơ"))
        XCTAssertFalse(NameEncodingScorer.vietnameseEvidence("Ơ", minimumSyllableLength: 2))
        XCTAssertTrue(NameEncodingScorer.vietnameseEvidence("bơ", minimumSyllableLength: 2))
    }

    func testVietnameseVowelNucleiDistinguishHornOrderAndMedialO() {
        for word in ["hoặc", "ngoằn", "thuở", "mưa", "người", "rượu", "gửi", "ơi"] {
            XCTAssertTrue(NameEncodingScorer.isVietnameseSyllable(word), word)
        }
        for word in ["Săo", "Ơa", "roư"] {
            XCTAssertFalse(NameEncodingScorer.isVietnameseSyllable(word), word)
            XCTAssertFalse(NameEncodingScorer.vietnameseEvidence(word, minimumSyllableLength: 2), word)
        }
    }

    func testFrenchSilentEndingAndItalianElision() {
        func evidence(_ text: String) -> SIMD2<Double> {
            NameEncodingScorer.westernEvidence(text.unicodeScalars.map { NameEncodingScorer.traits($0.value) })
        }
        XCTAssertGreaterThan(evidence("rivière")[1], evidence("rivièrement")[1])
        XCTAssertGreaterThan(evidence("c’è")[0], evidence("c’č")[0])
        XCTAssertEqual(evidence("Jelièke")[1], 0)
    }

    func testMalformedBareVietnameseMarkersAndCombiningTones() {
        func issues(_ word: String) -> [NameEncodingScorer.Violation] {
            NameEncodingScorer.orthography(word, language: "vi").violations.filter { $0.rule == "vi-marked-syllable" }
        }
        XCTAssertEqual(issues("Ơa").count, 1)
        XCTAssertTrue(issues("Ơi").isEmpty)
    }

}
