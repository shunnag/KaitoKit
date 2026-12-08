import XCTest
@testable import KaitoKit

final class NameEncodingHebrewLanguageModelTests: XCTestCase {
    func testAmbiguousLegacyBytesWithWordBoundaryEvidence() throws {
        let hebrew = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == "windows-1255" }?.encoding)
        let cyrillic = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == "windows-1251" }?.encoding)
        let bytes = Array(try XCTUnwrap("תחבורה".data(using: hebrew)))
        for language in [nil, "ja"] as [String?] {
            let detected = EncodingDetector.detect(bytes: bytes, policy: .automatic(likelyLanguage: language))
            XCTAssertEqual(detected.string, "תחבורה")
        }
        let russian = EncodingDetector.detect(bytes: bytes, policy: .automatic(likelyLanguage: "ru"))
        XCTAssertEqual(russian.string, String(data: Data(bytes), encoding: cyrillic))
        let realCyrillic = Array(try XCTUnwrap("дорога".data(using: cyrillic)))
        XCTAssertEqual(EncodingDetector.detect(bytes: realCyrillic, policy: .automatic(likelyLanguage: nil)).string, "дорога")
    }

    func testIndependentEvidenceAndScoreLimit() {
        XCTAssertTrue(NameEncodingHebrewLanguageModel.stronglyFavorsHebrew("תחבורה"))
        XCTAssertFalse(NameEncodingHebrewLanguageModel.stronglyFavorsHebrew("לב"))
        XCTAssertFalse(NameEncodingHebrewLanguageModel.stronglyFavorsHebrew("לב-כפר"))
        XCTAssertFalse(NameEncodingHebrewLanguageModel.stronglyFavorsHebrew("תחבורה-я"))
        XCTAssertFalse(NameEncodingHebrewLanguageModel.stronglyFavorsHebrew(String(repeating: "תחבורה", count: 45)))
    }
}
