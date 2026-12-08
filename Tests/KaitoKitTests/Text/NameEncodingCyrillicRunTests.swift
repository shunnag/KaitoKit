import Foundation
import XCTest
@testable import KaitoKit

final class NameEncodingCyrillicRunTests: XCTestCase {
    func testCrossWordAlphabetEvidenceDistinguishesCyrillicEncodings() throws {
        for (charset, text) in [
            ("x-mac-cyrillic", "План и синий дом"),
            ("x-mac-cyrillic", "Поле та синій ліс"),
            ("windows-1251", "Љиљана Јовановић")
        ] {
            let encoding = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == charset }?.encoding)
            let bytes = Array(try XCTUnwrap(text.data(using: encoding)))
            XCTAssertEqual(EncodingDetector.detect(bytes: bytes).string, text)
        }
    }
}
