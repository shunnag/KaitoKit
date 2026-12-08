import Foundation
import XCTest
@testable import KaitoKit

final class NameEncodingGreekPunctuationTests: XCTestCase {
    func testGreekWordPunctuationAndElision() {
        func rules(_ text: String) -> [String] {
            NameEncodingScorer.orthography(text, language: "el").violations.map(\.rule)
        }
        XCTAssertTrue(rules("Δ’ΣΟΣ").contains("el-apostrophe-between-capitals"))
        XCTAssertTrue(rules("Δ¶ΣΟΣ").contains("el-paragraph-in-word"))
        XCTAssertTrue(rules("¶λφα").contains("el-paragraph-in-word"))
        for text in ["ΑΠ’ ΟΛΑ", "¶ 12", "ΔΆΣΟΣ"] {
            XCTAssertTrue(rules(text).isEmpty, text)
        }
    }

    func testUppercaseAccentsRoundTripFromBothGreekArchives() throws {
        let names = ["ΤΑ ΔΆΣΗ", "ΤΟ ΓΆΛΑ", "ΘΆΛΑΣΣΑ", "ΕΛΛΆΔΑ", "ένα πράσινο φύλλο", "μια μικρή θάλασσα",
                     "ψηλά βουνά", "ήσυχες πόλεις", "νέες εικόνες", "φωτεινή μέρα"]
        for charset in ["windows-1253", "iso-8859-7"] {
            let encoding = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == charset }?.encoding)
            let bytes = try names.map { Array(try XCTUnwrap($0.data(using: encoding))) }
            let detected = try XCTUnwrap(EncodingDetector.detectArchiveEncoding(names: bytes))
            XCTAssertEqual(bytes.map { EncodingDetector.decode(bytes: $0, as: detected) }, names)
        }
    }
}
