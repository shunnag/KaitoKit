import CryptoKit
import Foundation
@testable import KaitoKit
import XCTest

final class LHLegacyDecoderTests: XCTestCase {
    private enum TestError: Error {
        case noProgress
    }

    func testLZSAbsoluteMatchAndTinyReads() throws {
        // Three literals followed by (absolute ring position 2031, length 3).
        let packed = Data([0xA0, 0xD0, 0xA8, 0x6F, 0xDE, 0x20])
        let decoder = try makeLArc(packed, size: 6, method: "-lzs-")
        XCTAssertEqual(try drain(decoder, bufferSize: 1), Data("ABCABC".utf8))
        XCTAssertTrue(decoder.isFinished)
    }

    func testLZSReadsPresetSpaceHistory() throws {
        // Match absolute position zero, length two, from the preset ring.
        let decoder = try makeLArc(Data([0, 0, 0]), size: 2, method: "-lzs-")
        XCTAssertEqual(try drain(decoder, bufferSize: 8), Data(repeating: 0x20, count: 2))
    }

    func testLZ5FlagOrderMatchAndFixedWindowSeed() throws {
        // The low four flag bits are literal, literal, literal, match. Position
        // 0xfee maps through LArc's +18 bias to the first produced byte.
        let repeated = try makeLArc(
            Data([0x07, 0x41, 0x42, 0x43, 0xEE, 0xF0]),
            size: 6,
            method: "-lz5-"
        )
        XCTAssertEqual(try drain(repeated, bufferSize: 2), Data("ABCABC".utf8))

        // Encoded position 13 maps to seed position 31, the first 0x01 run.
        let seeded = try makeLArc(Data([0, 13, 0]), size: 3, method: "-lz5-")
        XCTAssertEqual(try drain(seeded, bufferSize: 1), Data([1, 1, 1]))

        // The second flag is a literal, but the first match must produce three
        // bytes and finish the declared output before that literal is read.
        let threshold = try makeLArc(
            Data([0x02, 0x0D, 0x00, 0x5A]),
            size: 3,
            method: "-lz5-"
        )
        XCTAssertEqual(try drain(threshold, bufferSize: 8), Data([1, 1, 1]))
    }

    func testLZHUFZeroAndDeterministicOracleVectors() throws {
        let zeroDecoder = try makeLZHUF(Data(repeating: 0, count: 4), size: 61)
        XCTAssertEqual(try drain(zeroDecoder, bufferSize: 3), Data(repeating: 0x74, count: 61))

        var state: UInt32 = 0x1234_5678
        var packed = Data()
        packed.reserveCapacity(4_096)
        for _ in 0..<4_096 {
            state = state &* 1_664_525 &+ 1_013_904_223
            packed.append(UInt8(truncatingIfNeeded: state >> 24))
        }
        let decoder = try makeLZHUF(packed, size: 1_000)
        let decoded = try drain(decoder, bufferSize: 7)
        XCTAssertEqual(
            decoded.sha256Hex,
            "6fb9c778ac764f33e00e114963344503fde329c9dd733ab22b7da21171e4c63c"
        )
    }

    func testLZHUFLongOraclePrefixCrossesDictionaryWrap() throws {
        let decoder = try makeLZHUF(Data(repeating: 0, count: 10_000), size: 100_000)
        let decoded = try readPrefix(decoder, count: 40_000, bufferSize: 31)
        XCTAssertEqual(
            decoded.sha256Hex,
            "f3593edc5e874e84cd43e7cd83cdc76788118320d48f7d05e61185b3d048e7b7"
        )
    }

    func testLZHUFFrequencyRebuildsMatchLhasaAcrossReadSizes() throws {
        var state: UInt32 = 0x1234_5678
        var packed = Data(capacity: 262_144)
        for _ in 0..<262_144 {
            state = state &* 1_664_525 &+ 1_013_904_223
            packed.append(UInt8(truncatingIfNeeded: state >> 24))
        }
        for size in [13, 4_097, 131_072] {
            let decoder = try makeLZHUF(packed, size: 1_048_576)
            let prefix = try readPrefix(decoder, count: 524_288, bufferSize: size)
            XCTAssertEqual(
                prefix.sha256Hex,
                "c7b827249f678f79eef4466df2a16576d3acf8481d691dcbbcea8dcae4c826d2"
            )
        }
    }

    func testLZHUFRejectsMissingBitsAndOverlongMatch() throws {
        for count in 0...3 {
            let decoder = try makeLZHUF(Data(repeating: 0, count: count), size: 61)
            XCTAssertThrowsError(try drain(decoder, bufferSize: 37)) {
                XCTAssertEqual($0 as? KaitoError, KaitoError.truncated)
            }
        }
        let decoder = try makeLZHUF(Data(repeating: 0, count: 4), size: 60)
        XCTAssertThrowsError(try drain(decoder, bufferSize: 1)) { error in
            guard case .malformed = error as? KaitoError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testHandcraftedLegacyArchiveAgainstLhasa() throws {
        guard let lhasaURL = LHATestSupport.lhasaExecutableURL else {
            throw XCTSkip("set KAITOKIT_LHA_EXECUTABLE or install lhasa")
        }

        let repeated = Data("ABCABC".utf8)
        let archiveData = try LHATestSupport.makeArchive(entries: [
            HandLHAEntry(
                name: "lh1.bin",
                contents: Data(repeating: 0x74, count: 61),
                method: "-lh1-",
                headerLevel: 0,
                packedContents: Data(repeating: 0, count: 4)
            ),
            HandLHAEntry(
                name: "lzs.bin",
                contents: repeated,
                method: "-lzs-",
                headerLevel: 0,
                packedContents: Data([0xA0, 0xD0, 0xA8, 0x6F, 0xDE, 0x20])
            ),
            HandLHAEntry(
                name: "lz5.bin",
                contents: repeated,
                method: "-lz5-",
                headerLevel: 0,
                packedContents: Data([0x07, 0x41, 0x42, 0x43, 0xEE, 0xF0])
            ),
        ])

        let directory = try TestFixtures.makeTemporaryDirectory(label: "LHA-legacy")
        defer { try? FileManager.default.removeItem(at: directory) }
        let archiveURL = directory.appendingPathComponent("legacy.lzh")
        try archiveData.write(to: archiveURL)

        let reader = try ArchiveReader.open(url: archiveURL)
        XCTAssertEqual(
            reader.entries.map(\.methodDescription),
            ["-lh1-", "-lzs-", "-lz5-"]
        )
        for entry in reader.entries {
            let decoded = try reader.read(entry)
            let oracle = try lhasaMember(
                executable: lhasaURL,
                archive: archiveURL,
                name: entry.name
            )
            XCTAssertTrue(
                SHA256.hash(data: decoded).elementsEqual(SHA256.hash(data: oracle)),
                "digest differs for \(entry.methodDescription):\(entry.name)"
            )
        }
    }

    func testLZSDeterministicLongStreamAndTruncation() throws {
        var packed = Data()
        var expected = Data()
        var reservoir: UInt64 = 0
        var availableBits = 0
        var window = [UInt8](repeating: 0x20, count: 2_048)
        var windowPosition = 2_031
        var state: UInt32 = 0x6D2B79F5

        func appendBits(_ value: UInt32, count: Int) {
            reservoir = (reservoir << count) | UInt64(value)
            availableBits += count
            while availableBits >= 8 {
                packed.append(UInt8(truncatingIfNeeded: reservoir >> (availableBits - 8)))
                availableBits -= 8
            }
            reservoir &= (UInt64(1) << availableBits) - 1
        }

        for index in 0..<10_000 {
            state = state &* 1_664_525 &+ 1_013_904_223
            if index % 3 != 2 {
                let byte = UInt8(truncatingIfNeeded: state >> 24)
                appendBits(1, count: 1)
                appendBits(UInt32(byte), count: 8)
                expected.append(byte)
                window[windowPosition] = byte
                windowPosition = (windowPosition + 1) & 2_047
            } else {
                let distance = (index * 7_919 % 2_048) + 1
                var sourcePosition = (windowPosition - distance) & 2_047
                let length = (index * 13 % 16) + 2
                appendBits(0, count: 1)
                appendBits(UInt32(sourcePosition), count: 11)
                appendBits(UInt32(length - 2), count: 4)
                for _ in 0..<length {
                    let byte = window[sourcePosition]
                    expected.append(byte)
                    window[windowPosition] = byte
                    windowPosition = (windowPosition + 1) & 2_047
                    sourcePosition = (sourcePosition + 1) & 2_047
                }
            }
        }
        appendBits(1, count: 1)
        appendBits(0xA5, count: 8)
        expected.append(0xA5)
        if availableBits > 0 {
            packed.append(UInt8(truncatingIfNeeded: reservoir << (8 - availableBits)))
        }

        for bufferSize in [1, 7, 4_096, 65_536] {
            let decoder = try makeLArc(packed, size: UInt64(expected.count), method: "-lzs-")
            XCTAssertEqual(try drain(decoder, bufferSize: bufferSize), expected)
        }
        let prefixDecoder = try makeLArc(packed, size: UInt64(expected.count), method: "-lzs-")
        XCTAssertEqual(
            try readPrefix(prefixDecoder, count: expected.count - 1, bufferSize: 4_093),
            expected.dropLast()
        )

        let truncatedLengths = Set(
            Array(0..<min(64, packed.count))
                + stride(from: 64, to: packed.count, by: 97)
        )
        for length in truncatedLengths.sorted() {
            let decoder = try makeLArc(
                packed.prefix(length),
                size: UInt64(expected.count),
                method: "-lzs-"
            )
            XCTAssertThrowsError(try drain(decoder, bufferSize: 31), "prefix \(length)") {
                XCTAssertEqual($0 as? KaitoError, KaitoError.truncated)
            }
        }
    }

    func testLZ5LiteralGroupsAndMatchesAcrossWindowAndReadBoundaries() throws {
        var packed = Data()
        var expected = Data()
        for group in 0..<513 {
            packed.append(0xFF)
            for index in 0..<8 {
                let byte = UInt8(truncatingIfNeeded: group * 29 + index * 5)
                packed.append(byte)
                expected.append(byte)
            }
        }
        for pass in 0..<64 {
            packed.append(0)
            for (index, distance) in [4_096, 1, 2, 17, 18, 19, 2_047, 4_095].enumerated() {
                let length = 3 + (pass + index) % 16
                let position = (expected.count - distance - 18) & 4_095
                packed.append(UInt8(truncatingIfNeeded: position))
                packed.append(UInt8(((position >> 4) & 0xF0) | (length - 3)))
                for _ in 0..<length { expected.append(expected[expected.count - distance]) }
            }
        }
        for chunk in [1, 7, 8, 17, 18, 19, 127, 4_095, 4_096, 4_097, 131_072] {
            let decoder = try makeLArc(packed, size: UInt64(expected.count), method: "-lz5-")
            XCTAssertEqual(try drain(decoder, bufferSize: chunk), expected, "chunk \(chunk)")
        }
        for suffix in [1, 2, 3, 16, 17, 18] {
            let decoder = try makeLArc(packed.dropLast(suffix), size: UInt64(expected.count), method: "-lz5-")
            XCTAssertThrowsError(try drain(decoder, bufferSize: 131_072)) {
                XCTAssertEqual($0 as? KaitoError, .truncated)
            }
        }
    }

    func testLArcBulkPathsRespectLogicalEndAndLeaveOutputTailAlone() throws {
        let group = Data([0xFF, 1, 2, 3, 4, 5, 6, 7, 8])
        for size in 1...8 {
            let decoder = try makeLArc(group, size: UInt64(size), method: "-lz5-")
            var result = Data(repeating: 0xCC, count: 32)
            XCTAssertEqual(try result.withUnsafeMutableBytes { try decoder.read(into: $0) }, size)
            XCTAssertEqual(result.prefix(size), group.dropFirst().prefix(size))
            XCTAssertEqual(result.dropFirst(size), Data(repeating: 0xCC, count: 32 - size))
            XCTAssertTrue(decoder.isFinished)
            let short = try makeLArc(group.prefix(size), size: UInt64(size), method: "-lz5-")
            XCTAssertThrowsError(try drain(short, bufferSize: 32)) {
                XCTAssertEqual($0 as? KaitoError, .truncated)
            }
        }

        let triples = Data(repeating: 0xFF, count: 4)
        let complete = try makeLArc(triples, size: 3, method: "-lzs-")
        XCTAssertEqual(try drain(complete, bufferSize: 32), Data(repeating: 0xFF, count: 3))
        let short = try makeLArc(triples.dropLast(), size: 3, method: "-lzs-")
        XCTAssertThrowsError(try drain(short, bufferSize: 32)) {
            XCTAssertEqual($0 as? KaitoError, .truncated)
        }
    }

    func testLegacyDecodersRejectTruncationOvershootAndLimits() throws {
        let truncatedLZS = try makeLArc(Data([0x80]), size: 1, method: "-lzs-")
        XCTAssertThrowsError(try drain(truncatedLZS, bufferSize: 1)) {
            XCTAssertEqual($0 as? KaitoError, KaitoError.truncated)
        }

        let oversizedMatch = try makeLArc(Data([0, 0, 0]), size: 1, method: "-lz5-")
        XCTAssertThrowsError(try drain(oversizedMatch, bufferSize: 1)) { error in
            guard case .malformed = error as? KaitoError else {
                return XCTFail("unexpected error: \(error)")
            }
        }

        XCTAssertThrowsError(
            try LZHUFDecoder(
                source: DataByteSource(Data([0])),
                offset: 0,
                compressedSize: 1,
                uncompressedSize: 1,
                limits: ReadLimits(maxDictionarySize: 4_095)
            )
        ) { error in
            guard case .limitExceeded = error as? KaitoError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    private func makeLArc(
        _ packed: Data,
        size: UInt64,
        method: String
    ) throws -> LArcDecoder {
        try LArcDecoder(
            source: DataByteSource(packed),
            offset: 0,
            compressedSize: UInt64(packed.count),
            uncompressedSize: size,
            method: method,
            limits: ReadLimits()
        )
    }

    private func makeLZHUF(_ packed: Data, size: UInt64) throws -> LZHUFDecoder {
        try LZHUFDecoder(
            source: DataByteSource(packed),
            offset: 0,
            compressedSize: UInt64(packed.count),
            uncompressedSize: size,
            limits: ReadLimits()
        )
    }

    private func drain(_ decoder: any Decompressor, bufferSize: Int) throws -> Data {
        var result = Data()
        var storage = [UInt8](repeating: 0, count: bufferSize)
        while !decoder.isFinished {
            let count = try storage.withUnsafeMutableBytes { try decoder.read(into: $0) }
            guard count > 0 else { throw TestError.noProgress }
            result.append(contentsOf: storage[..<count])
        }
        return result
    }

    private func readPrefix(
        _ decoder: any Decompressor,
        count expectedCount: Int,
        bufferSize: Int
    ) throws -> Data {
        var result = Data()
        var storage = [UInt8](repeating: 0, count: bufferSize)
        while result.count < expectedCount {
            let requested = min(bufferSize, expectedCount - result.count)
            let count = try storage.withUnsafeMutableBytes {
                try decoder.read(
                    into: UnsafeMutableRawBufferPointer(rebasing: $0[..<requested])
                )
            }
            guard count > 0 else { throw TestError.noProgress }
            result.append(contentsOf: storage[..<count])
        }
        return result
    }


    private func lhasaMember(
        executable: URL,
        archive: URL,
        name: String
    ) throws -> Data {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["-pq", archive.path, name]
        let captured = try ZipTestSupport.capture(process)
        let decoded = captured.standardOutput
        let diagnostic = captured.standardError
        guard process.terminationReason == Process.TerminationReason.exit,
              process.terminationStatus == 0 else {
            throw KaitoError.malformed(
                "lhasa rejected \(name): \(String(decoding: diagnostic, as: UTF8.self))"
            )
        }
        return decoded
    }
}
