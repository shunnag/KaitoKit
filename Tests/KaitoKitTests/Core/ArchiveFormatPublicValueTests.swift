import Foundation
@testable import KaitoKit
import XCTest

/// 2026-12-01 に加えた公開 enum の case の raw value と allCases。raw value は `kaito detect` の出力と
/// `formatSpecific["singleFileFormat"]` に出るので、名前を変えると利用側が壊れる。CLI の `detect` 名と
/// `list` の method 名は CLISmokeTests、Compat の `formatName()` は KaitoArchiveSingleFileNamesTests が固定する。
final class ArchiveFormatPublicValueTests: XCTestCase {
    func testFormatsAddedOn20261201KeepTheirRawValues() {
        let expected: [(ArchiveFormat, String)] = [
            (.appleArchive, "aar"),
            (.lzfse, "lzfse"),
            (.asar, "asar"),
            (.snappy, "snappy"),
        ]
        for (format, raw) in expected {
            XCTAssertEqual(format.rawValue, raw)
            XCTAssertEqual(ArchiveFormat(rawValue: raw), format)
            XCTAssertTrue(ArchiveFormat.allCases.contains(format), raw)
        }
        // 出荷前に外した形式は enum に無い。
        for raw in ["lzop", "squashfs"] {
            XCTAssertNil(ArchiveFormat(rawValue: raw), raw)
        }
        let raws = ArchiveFormat.allCases.map(\.rawValue)
        XCTAssertEqual(Set(raws).count, raws.count)
        XCTAssertEqual(Array(raws.suffix(6)), ["pbzx", "aar", "lzfse", "asar", "snappy", "compress"])
    }

    func testReadersReportTheNewFormats() throws {
        XCTAssertEqual(try ArchiveReader.open(data: TestFixtures.base64("snappy/text.sz")).format, .snappy)
        XCTAssertEqual(try ArchiveReader.open(data: TestFixtures.base64("asar/app.asar")).format, .asar)
    }
}
