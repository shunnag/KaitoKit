import XCTest
@testable import KaitoKit

final class NameEncodingThaiChineseTests: XCTestCase {
    func testUnhintedThaiAndChineseCompetitionInNamesAndArchives() throws {
        let automatic = EncodingPolicy.automatic(likelyLanguage: nil)
        for (title, codec) in [("北方夜蛾", "gb18030"), ("สถานีอวกาศ", "cp874")] {
            let encoding = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == codec }?.encoding)
            let bytes = Array(try XCTUnwrap(title.data(using: encoding)))
            XCTAssertEqual(EncodingDetector.detect(bytes: bytes, policy: automatic).string, title)
            let archive = try XCTUnwrap(EncodingDetector.detectArchiveEncoding(names: [bytes], policy: automatic))
            XCTAssertEqual(String(data: Data(bytes), encoding: archive), title)
        }
    }

    func testThaiHintKeepsTheThaiReadingOfTheSameBytes() throws {
        let gb = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == "gb18030" }?.encoding)
        let thai = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == "cp874" }?.encoding)
        let data = try XCTUnwrap("北方夜蛾".data(using: gb))
        let hinted = EncodingDetector.detect(bytes: Array(data), policy: .automatic(likelyLanguage: "th"))
        XCTAssertEqual(hinted.string, String(data: data, encoding: thai))
    }
}
