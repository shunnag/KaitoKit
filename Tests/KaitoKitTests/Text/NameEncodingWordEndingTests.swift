import XCTest
@testable import KaitoKit

final class NameEncodingWordEndingTests: XCTestCase {
    private func verifyUnhinted(_ name: String, codec: String) throws {
        let encoding = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == codec }?.encoding)
        let bytes = Array(try XCTUnwrap(name.data(using: encoding)))
        let policy = EncodingPolicy.automatic(likelyLanguage: nil)
        XCTAssertEqual(EncodingDetector.detect(bytes: bytes, policy: policy).string, name)
        let archive = try XCTUnwrap(EncodingDetector.detectArchiveEncoding(names: [bytes], policy: policy))
        XCTAssertEqual(String(data: Data(bytes), encoding: archive), name)
    }

    func testHebrewWordEndingCanPrecedeFilenameExtension() throws {
        try verifyUnhinted("מפת רכבות.jpg", codec: "windows-1255")
        try verifyUnhinted("Thanksgiving (ταινία)", codec: "windows-1253")
    }

    func testGershayimAndLegacyDoubleQuotePrecedeTheLastHebrewLetter() throws {
        try verifyUnhinted("תשפ״ד", codec: "windows-1255")
        try verifyUnhinted("תשפ\"ד.jpg", codec: "cp862")
        try verifyUnhinted("Греция", codec: "iso-8859-5")
        let plain = NameEncodingScorer.orthography("תה\"ד", language: "he")
        let quoted = NameEncodingScorer.orthography("\"תהד\"", language: "he")
        XCTAssertGreaterThan(plain.positive, quoted.positive)
    }

    func testSimplifiedTownshipEndingWithExtension() throws {
        try verifyUnhinted("西巩驿镇.jpg", codec: "gb18030")
    }
}
