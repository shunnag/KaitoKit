import XCTest
@testable import KaitoKit

final class NameEncodingCyrillicAlphabetTests: XCTestCase {
    private func bytes(_ name: String, codec: String) throws -> [UInt8] {
        let encoding = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == codec }?.encoding)
        return Array(try XCTUnwrap(name.data(using: encoding)))
    }

    func testCyrillicOpeningPairUsesIndependentEvidenceOrTheLanguageHint() throws {
        let ambiguous = try bytes("Плато", codec: "x-mac-cyrillic")
        XCTAssertEqual(ambiguous, try bytes("Џлато", codec: "windows-1251"))
        XCTAssertEqual(EncodingDetector.detect(bytes: ambiguous, policy: .automatic(likelyLanguage: "ru_RU")).string, "Плато")
        XCTAssertEqual(EncodingDetector.detect(bytes: ambiguous, policy: .automatic(likelyLanguage: "sr")).string, "Џлато")
        XCTAssertEqual(EncodingDetector.detect(bytes: ambiguous, policy: .automatic(likelyLanguage: nil)).string, "Плато")
        // Both texts contain the Serbian openings of these names; an unlisted
        // three-letter sequence never overrules an attested initial pair.
        for name in ["Џон", "Џакарта"] {
            let encoded = try bytes(name, codec: "windows-1251")
            XCTAssertEqual(EncodingDetector.detect(bytes: encoded, policy: .automatic(likelyLanguage: nil)).string, name)
        }
        for codec in ["x-mac-cyrillic", "windows-1251"] {
            let jazz = try bytes("Џез", codec: codec)
            XCTAssertEqual(EncodingDetector.detect(bytes: jazz, policy: .automatic(likelyLanguage: "sr")).string, "Џез")
        }
    }

    func testCoherentAlphabetCanResolveASharedScriptWithoutACyrillicHint() throws {
        let name = "тры гадзіны.jpg"
        let data = try bytes(name, codec: "x-mac-cyrillic")
        let mac = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == "x-mac-cyrillic" }?.encoding)
        for hint: String? in [nil, "ja", "zh"] {
            let policy = EncodingPolicy.automatic(likelyLanguage: hint)
            XCTAssertEqual(EncodingDetector.detect(bytes: data, policy: policy).string, name)
            XCTAssertEqual(EncodingDetector.detectArchiveEncoding(names: [data], policy: policy), mac)
        }
        let ukrainian = "ґанок"
        let windows = try bytes(ukrainian, codec: "windows-1251")
        XCTAssertEqual(EncodingDetector.detect(bytes: windows, policy: .automatic(likelyLanguage: nil)).string, ukrainian)
    }

    func testArchiveUsesAgreeingNamesAndRepeatedNames() throws {
        let plateau = try bytes("Плато", codec: "x-mac-cyrillic")
        let algiers = try bytes("Алжир", codec: "x-mac-cyrillic")
        let mac = try XCTUnwrap(NameEncodingCandidates.all.first { $0.name == "x-mac-cyrillic" }?.encoding)
        for names in [[plateau], [plateau, plateau, plateau], [plateau, algiers], [algiers, plateau]] {
            XCTAssertEqual(EncodingDetector.detectArchiveEncoding(names: names, policy: .automatic(likelyLanguage: "ru")), mac)
        }
    }
}
