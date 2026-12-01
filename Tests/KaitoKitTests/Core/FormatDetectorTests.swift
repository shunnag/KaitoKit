import CoreGraphics
import Foundation
import ImageIO
@testable import KaitoKit
import XCTest

/// FormatDetector の署名表・SFX の探索・拡張子の手がかり・LZMA_Alone の判定と、署名に似た入力の拒否を検査する。
final class FormatDetectorTests: XCTestCase {
    // 旧名: FormatDetectorM5Tests
    func testTarDetectionRequiresMemberEvidenceAndPreservesEmptyExtensionHint() throws {
        for size in [1_024, 64 * 1_024] {
            assertUnsupported(Data(repeating: 0, count: size))
        }
        var iso = Data(repeating: 0, count: 64 * 1_024)
        iso[32_768] = 1
        iso.replaceSubrange(32_769..<32_774, with: Data("CD001".utf8))
        iso[32_774] = 1
        XCTAssertEqual(try FormatDetector.detect(data: iso), .iso)
        XCTAssertThrowsError(try ArchiveReader.open(data: iso))
        let real = try TarTestSupport.makeTar(entries: [
            HandTarEntry(name: "member", contents: Data("tar".utf8)),
        ])
        XCTAssertEqual(try FormatDetector.detect(data: real), .tar)
        var invalid = real
        invalid[0] ^= 1
        assertUnsupported(invalid)
        let directory = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("foo.tar")
        try Data(repeating: 0, count: 1_024).write(to: url)
        XCTAssertEqual(try FormatDetector.detect(url: url), .tar)
        XCTAssertTrue(try ArchiveReader.open(url: url).entries.isEmpty)
    }


    func testLZMAAloneDetectionRequiresHintAndRejectsNonArchives() throws {
        let directory = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try ZipTestSupport.checkedInFixture("singlefile/alone.lzma")
        let url = directory.appendingPathComponent("fixture.LZMA")
        try fixture.write(to: url)
        // 正例も同じテストに置き、検出を常に拒否する実装では通らないようにする。
        XCTAssertEqual(try FormatDetector.detect(url: url).rawValue, "lzma")
        assertUnsupported(fixture)
        let unhinted = directory.appendingPathComponent("fixture.bin")
        try fixture.write(to: unhinted)
        XCTAssertThrowsError(try FormatDetector.detect(url: unhinted))

        let context = try XCTUnwrap(CGContext(
            data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        var negatives: [Data] = []
        // OS の画像 writer で完全な JPEG / PNG を作る。archive source は参照しない。
        for type in ["public.jpeg", "public.png"] {
            let data = NSMutableData()
            let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
                data, type as CFString, 1, nil
            ))
            CGImageDestinationAddImage(destination, image, nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            negatives.append(data as Data)
        }
        negatives.append(Data("これは UTF-8 のテキストです。Archive detection test.\n".utf8))
        var state: UInt64 = 0x4B41_4954_4F
        negatives.append(Data((0..<(64 * 1_024)).map { _ in
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            return UInt8(truncatingIfNeeded: state)
        }))
        negatives.append(Data(repeating: 0, count: 64 * 1_024))
        for data in negatives {
            XCTAssertNotEqual(try? FormatDetector.detect(data: data).rawValue, "lzma")
            try data.write(to: url)
            XCTAssertNotEqual(try? FormatDetector.detect(url: url).rawValue, "lzma")
        }
    }

    func testLZMAAloneDetectionChecksPropertiesLimitsAndRunsLast() throws {
        let directory = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try ZipTestSupport.checkedInFixture("singlefile/alone.lzma")
        let url = directory.appendingPathComponent("fixture.lzma")
        try fixture.write(to: url)
        XCTAssertEqual(try FormatDetector.detect(url: url).rawValue, "lzma")
        for properties: UInt8 in [5, 45 * 5, 255] {
            var invalid = fixture
            invalid[0] = properties
            try invalid.write(to: url)
            XCTAssertThrowsError(try FormatDetector.detect(url: url))
        }
        try fixture.write(to: url)
        XCTAssertThrowsError(try FormatDetector.detect(
            url: url, options: ReaderOptions(limits: ReadLimits(maxDictionarySize: 4_095))
        ))
        var known = fixture
        for index in 0..<8 {
            known[5 + index] = UInt8(truncatingIfNeeded: UInt64(8_192) >> (index * 8))
        }
        try known.write(to: url)
        XCTAssertEqual(try FormatDetector.detect(url: url).rawValue, "lzma")
        for limits in [ReadLimits(maxEntrySize: 8_191), ReadLimits(maxTotalUncompressedSize: 8_191)] {
            XCTAssertThrowsError(try FormatDetector.detect(url: url, options: ReaderOptions(limits: limits)))
        }
        // 拡張子は native signature や既存の SFX 検出より優先しない。
        try Data(zip).write(to: url)
        XCTAssertEqual(try FormatDetector.detect(url: url), .zip)
        try makePE(marker: sevenZip, at: 192).write(to: url)
        XCTAssertEqual(try FormatDetector.detect(url: url), .sevenZip)
    }

    private let zip = [UInt8]([0x50, 0x4B, 0x03, 0x04])
    private let rar5 = [UInt8]([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00])
    private let sevenZip = [UInt8]([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])

    func testDirectSignatureTable() throws {
        let cases: [(ArchiveFormat, [UInt8])] = [
            (.zip, zip),
            (.rar, rar5),
            (.sevenZip, sevenZip),
            (.xz, [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]),
            (.gzip, [0x1F, 0x8B]),
            (.bzip2, [0x42, 0x5A, 0x68, 0x31]),
            (.compress, [0x1F, 0x9D]),
        ]

        for (expected, signature) in cases {
            XCTAssertEqual(
                try FormatDetector.detect(data: Data(signature)),
                expected,
                "signature: \(signature)"
            )
        }
    }

    func testNativeZipWithDamagedLocalHeaderIsDetectedWithoutSFXOptions() throws {
        let archive = try makeZipWithDamagedLocalHeader()
        XCTAssertEqual(try ZipTestSupport.layout(of: archive).archiveBase, 0)
        XCTAssertEqual(try FormatDetector.detect(data: archive), .zip)
    }

    func testNativeZipWithDamagedLocalHeaderRejectsZIP64Sentinels() throws {
        let archive = try makeZipWithDamagedLocalHeader()
        let layout = try ZipTestSupport.layout(of: archive)
        let centralDirectorySizeFieldOffset = 12
        let centralDirectoryOffsetFieldOffset = 16
        for fieldOffset in [centralDirectorySizeFieldOffset, centralDirectoryOffsetFieldOffset] {
            var sentinelArchive = archive
            try ZipTestSupport.writeUInt32(
                UInt32.max, to: &sentinelArchive, at: layout.endRecordOffset + fieldOffset
            )
            assertUnsupported(sentinelArchive)
        }
    }

    func testNonArchiveShorterThanZipEndRecordThrowsUnsupportedFormat() {
        for size in 0..<ZipEndRecords.endMinimumSize {
            assertUnsupported(Data(repeating: 0, count: size))
        }
    }

    func testStructurallyPlausibleLHAWinsOverTwoByteGzipMarker() throws {
        var header = [UInt8](repeating: 0, count: 40)
        header[0] = 0x1F
        header[1] = 0x8B
        header.replaceSubrange(2..<7, with: Array("-lh5-".utf8))
        header[20] = 0

        XCTAssertEqual(try FormatDetector.detect(data: Data(header)), .lha)
    }

    func testSFXDataRequiresOptInAndARecognizedExecutablePrefix() throws {
        let archive = makePE(marker: zip, at: 192)

        assertUnsupported(archive)
        XCTAssertEqual(
            try FormatDetector.detect(
                data: archive,
                options: ReaderOptions(scanForSFXInData: true)
            ),
            .zip
        )

        var arbitrary = archive
        arbitrary[0] = 0
        arbitrary[1] = 0
        assertUnsupported(
            arbitrary,
            options: ReaderOptions(scanForSFXInData: true)
        )
    }

    func testPEAndMachOSFXSignatureTable() throws {
        let cases: [(ArchiveFormat, [UInt8])] = [
            (.zip, zip),
            (.rar, rar5),
            (.sevenZip, sevenZip),
        ]
        let options = ReaderOptions(scanForSFXInData: true)

        for (expected, marker) in cases {
            XCTAssertEqual(
                try FormatDetector.detect(
                    data: makePE(marker: marker, at: 192),
                    options: options
                ),
                expected
            )
            XCTAssertEqual(
                try FormatDetector.detect(
                    data: makeMachO(marker: marker, at: 96),
                    options: options
                ),
                expected
            )
        }
    }

    func testSFXUsesEarliestOffsetBeforeFormatOrder() throws {
        var executable = makePE(marker: zip, at: 224)
        executable.replaceSubrange(176..<(176 + rar5.count), with: rar5)
        executable.replaceSubrange(128..<(128 + sevenZip.count), with: sevenZip)

        let match = try XCTUnwrap(
            FormatDetector.findSFXSignature(
                source: DataByteSource(data: executable),
                maximumScanSize: 256
            )
        )
        XCTAssertEqual(match.offset, 128)
        XCTAssertEqual(match.format, .sevenZip)
    }

    func testSFXScanSizeIsConfigurableAndClamped() throws {
        let markerOffset = 320
        let executable = makePE(marker: zip, at: markerOffset)

        assertUnsupported(
            executable,
            options: ReaderOptions(
                maximumSFXScanSize: UInt64(markerOffset - 1),
                scanForSFXInData: true
            )
        )
        XCTAssertEqual(
            try FormatDetector.detect(
                data: executable,
                options: ReaderOptions(
                    maximumSFXScanSize: UInt64(markerOffset),
                    scanForSFXInData: true
                )
            ),
            .zip
        )

        let clamped = ReaderOptions(maximumSFXScanSize: UInt64.max)
        XCTAssertEqual(clamped.maximumSFXScanSize, 1 * 1_024 * 1_024)

        let beyondMaximum = makePE(
            marker: zip,
            at: Int(FormatDetector.maximumSFXScanSize) + 1
        )
        assertUnsupported(
            beyondMaximum,
            options: ReaderOptions(
                maximumSFXScanSize: UInt64.max,
                scanForSFXInData: true
            )
        )
    }

    func testURLDetectionUsesSFXAndExtensionHints() throws {
        let directory = try TestFixtures.makeTemporaryDirectory(label: "FormatDetector")
        defer { try? FileManager.default.removeItem(at: directory) }

        let sfxURL = directory.appendingPathComponent("reader.exe")
        try makePE(marker: rar5, at: 192).write(to: sfxURL)
        XCTAssertEqual(try FormatDetector.detect(url: sfxURL), .rar)

        let tarURL = directory.appendingPathComponent("legacy.TAR")
        try Data([0x01]).write(to: tarURL)
        XCTAssertEqual(try FormatDetector.detect(url: tarURL), .tar)

        let compressURL = directory.appendingPathComponent("legacy.Z")
        try Data([0x01]).write(to: compressURL)
        XCTAssertEqual(try FormatDetector.detect(url: compressURL), .compress)

        let contentWinsURL = directory.appendingPathComponent("content.tar")
        try Data([0x1F, 0x8B]).write(to: contentWinsURL)
        XCTAssertEqual(try FormatDetector.detect(url: contentWinsURL), .gzip)
    }

    func testAtLeast200DeterministicSignatureMutantsAreRejected() throws {
        let markers = [zip, rar5, sevenZip]
        let options = ReaderOptions(scanForSFXInData: true)
        var exercised = 0

        for marker in markers {
            for index in marker.indices {
                for variant in UInt8(0)..<UInt8(16) {
                    var mutant = marker
                    mutant[index] ^= 0x80 | variant
                    assertUnsupported(
                        makePE(marker: mutant, at: 192),
                        options: options
                    )
                    exercised += 1
                }
            }
        }

        for index in 0..<2 {
            for variant in UInt8(0)..<UInt8(32) {
                var mutant: [UInt8] = [0x1F, 0x9D]
                mutant[index] ^= 0x40 | variant
                assertUnsupported(Data(mutant))
                exercised += 1
            }
        }

        XCTAssertGreaterThanOrEqual(exercised, 200)
    }

    // 旧名: CodecAndFormatTests（ここから 4 件）
    func testFormatDetectorRecognizesEverySignatureFamily() throws {
        try assertFormat(.zip, bytes: [0x50, 0x4B, 0x03, 0x04])
        try assertFormat(.zip, bytes: [0x50, 0x4B, 0x05, 0x06])
        try assertFormat(.zip, bytes: [0x50, 0x4B, 0x07, 0x08])
        try assertFormat(
            .rar,
            bytes: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00]
        )
        try assertFormat(
            .rar,
            bytes: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x01, 0x00]
        )
        try assertFormat(.sevenZip, bytes: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])
        try assertFormat(.lha, data: makeLHAHeader(method: "-lh5-"))
        try assertFormat(.lha, data: makeLHAHeader(method: "-lz4-"))
        try assertFormat(.lha, data: makeLHAHeader(method: "-pm1-"))
        try assertFormat(.gzip, bytes: [0x1F, 0x8B])
        try assertFormat(.bzip2, data: Data("BZh9".utf8))
        try assertFormat(.xz, bytes: [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00])
        try assertFormat(.compress, bytes: [0x1F, 0x9D])

        var ustar = Data(repeating: 0, count: 512)
        ustar.replaceSubrange(257..<263, with: Data("ustar\0".utf8))
        assertUnsupported(ustar)
        try assertFormat(.tar, data: TarTestSupport.makeTar(entries: [
            HandTarEntry(name: "member"),
        ]))
    }

    func testFormatDetectorDoesNotTreatAnArbitraryPrefixAsZipSFX() throws {
        var archive = Data("executable-prefix-without-a-ZIP-signature".utf8)
        archive.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
        archive.append(Data(repeating: 0, count: 18))

        XCTAssertThrowsError(try FormatDetector.detect(data: archive))
        XCTAssertThrowsError(
            try FormatDetector.detect(
                data: archive,
                options: ReaderOptions(scanForSFXInData: true)
            )
        )
    }

    func testFormatDetectorAcceptsChecksumOnlyTarAndRejectsCorruption() throws {
        let valid = try makeChecksumOnlyTarHeader()
        XCTAssertEqual(try FormatDetector.detect(data: valid), .tar)

        var corrupt = valid
        corrupt[0] ^= 0x01
        assertUnsupported(corrupt)
        assertUnsupported(Data(repeating: 0, count: 512))

        let emptyTar = Data(repeating: 0, count: 1_024)
        assertUnsupported(emptyTar)
        XCTAssertThrowsError(try ArchiveReader.open(data: emptyTar))
    }

    func testFormatDetectorRejectsInvalidNearSignatures() {
        assertUnsupported(Data([0x50, 0x4B, 0x03]))
        assertUnsupported(Data("BZh0".utf8))

        var implausibleLHA = makeLHAHeader(method: "-lh5-")
        implausibleLHA[0] = 4
        assertUnsupported(implausibleLHA)
    }

    /// 2026-12-01 の review で出荷前に外した形式は、署名があっても検出しない。
    func testWithdrawnFormatSignaturesAreUnsupported() {
        // lzop の 9 byte 署名 + header 相当の 0 埋め。
        var lzop = Data([0x89, 0x4C, 0x5A, 0x4F, 0x00, 0x0D, 0x0A, 0x1A, 0x0A])
        lzop.append(Data(repeating: 0, count: 64))
        assertUnsupported(lzop)
        // SquashFS 4.0 の little-endian superblock 署名 "hsqs" + 96 byte 相当の 0 埋め。
        var squashfs = Data("hsqs".utf8)
        squashfs.append(Data(repeating: 0, count: 92))
        assertUnsupported(squashfs)
    }

    private func makeZipWithDamagedLocalHeader() throws -> Data {
        var archive = try ZipTestSupport.makeArchive(entries: [
            HandZipEntry(name: "member.txt", uncompressedData: Data("zip".utf8)),
        ])
        let damagedLocalSignature: UInt32 = 0xDEAD_BEEF
        try ZipTestSupport.writeUInt32(damagedLocalSignature, to: &archive, at: 0)
        return archive
    }

    private func makePE(marker: [UInt8], at markerOffset: Int) -> Data {
        precondition(markerOffset >= 128)
        var bytes = [UInt8](
            repeating: 0x90,
            count: max(256, markerOffset + marker.count)
        )
        bytes[0] = 0x4D
        bytes[1] = 0x5A
        bytes[0x3C] = 0x40
        bytes[0x3D] = 0
        bytes[0x3E] = 0
        bytes[0x3F] = 0
        bytes.replaceSubrange(0x40..<0x44, with: [0x50, 0x45, 0, 0])
        bytes.replaceSubrange(
            markerOffset..<(markerOffset + marker.count),
            with: marker
        )
        return Data(bytes)
    }

    private func makeMachO(marker: [UInt8], at markerOffset: Int) -> Data {
        precondition(markerOffset >= 4)
        var bytes = [UInt8](
            repeating: 0,
            count: markerOffset + marker.count
        )
        bytes.replaceSubrange(0..<4, with: [0xCF, 0xFA, 0xED, 0xFE])
        bytes.replaceSubrange(
            markerOffset..<(markerOffset + marker.count),
            with: marker
        )
        return Data(bytes)
    }

    private func assertUnsupported(
        _ data: Data,
        options: ReaderOptions = ReaderOptions(),
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(
            try FormatDetector.detect(data: data, options: options),
            file: file,
            line: line
        ) { error in
            XCTAssertEqual(
                error as? KaitoError,
                .unsupportedFormat,
                file: file,
                line: line
            )
        }
    }

    private func assertFormat(
        _ expected: ArchiveFormat,
        bytes: [UInt8],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        try assertFormat(expected, data: Data(bytes), file: file, line: line)
    }

    private func assertFormat(
        _ expected: ArchiveFormat,
        data: Data,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(
            try FormatDetector.detect(data: data),
            expected,
            file: file,
            line: line
        )
    }

    private func makeLHAHeader(method: String) -> Data {
        var result = Data(repeating: 0, count: 24)
        result[0] = 22
        result.replaceSubrange(2..<7, with: Data(method.utf8))
        return result
    }

    private func makeChecksumOnlyTarHeader() throws -> Data {
        var header = [UInt8](repeating: 0, count: 512)
        header.replaceSubrange(0..<11, with: Array("payload.bin".utf8))
        header[156] = Character("0").asciiValue ?? 0x30
        for index in 148..<156 {
            header[index] = 0x20
        }

        let checksum = header.reduce(UInt64(0)) { partial, byte in
            partial + UInt64(byte)
        }
        let digits = Array(String(checksum, radix: 8).utf8)
        guard digits.count <= 6 else {
            throw FixtureError.invalidHex
        }
        let field = [UInt8](repeating: 0x30, count: 6 - digits.count)
            + digits + [0, 0x20]
        header.replaceSubrange(148..<156, with: field)
        return Data(header)
    }

    private enum FixtureError: Error {
        case invalidHex
    }
}
