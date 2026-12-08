import XCTest
@testable import KaitoKit

final class NameEncodingLocaleIdentifierTests: XCTestCase {
    func testCanonicalAndLegacyLanguageIdentifiersUseTheWrittenScript() {
        for (tag, expected) in [("iw_IL", "he"), ("heb", "he"), ("rus", "ru"), ("ru_RU", "ru"),
                                ("ukr", "uk"), ("zh_MO", "zh-Hant"), ("sr-ME", "sr-Latn"),
                                ("zh-Hans-x-hant", "zh"), ("sr_Cyrl_RS", "sr"), ("no-NO", "nb")] {
            XCTAssertEqual(NameEncodingScorer.language(tag), expected, tag)
        }
        for tag in ["he-Latn", "ru-Latn", "zh-Latn", "und-Cyrl", "x-he", ""] {
            XCTAssertNil(NameEncodingScorer.language(tag), tag)
        }
    }

    func testLegacyHebrewIdentifierWorksWithBothWindowsAndDOSNames() throws {
        for (codec, text) in [("windows-1255", "רוני"), ("cp862", "שער האבן")] {
            let enc = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == codec }?.encoding)
            let bytes = Array(try XCTUnwrap(text.data(using: enc)))
            for tag in ["he", "iw_IL", "heb"] {
                XCTAssertEqual(EncodingDetector.detect(bytes: bytes, policy: .automatic(likelyLanguage: tag)).string, text)
            }
        }
    }
}
