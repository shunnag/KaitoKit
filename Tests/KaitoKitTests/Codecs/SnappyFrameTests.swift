import CBzip2
import Foundation
@testable import KaitoKit
import XCTest

final class SnappyFrameTests: XCTestCase {
    private func appendLE24(_ value: Int, to out: inout Data) {
        out.append(UInt8(value & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
    }

    private func appendLE32(_ value: UInt32, to out: inout Data) {
        out.append(UInt8(value & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 24) & 0xFF))
    }

    private func encodeVarint(_ value: Int) -> [UInt8] {
        var v = UInt64(value)
        var bytes: [UInt8] = []
        repeat {
            var b = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { b |= 0x80 }
            bytes.append(b)
        } while v != 0
        return bytes
    }

    private func makeUncompressedChunk(_ payload: [UInt8]) -> Data {
        var chunk = Data()
        chunk.append(0x01)
        appendLE24(4 + payload.count, to: &chunk)
        appendLE32(SnappyFrameDecompressor.maskedCRC32C(payload), to: &chunk)
        chunk.append(contentsOf: payload)
        return chunk
    }

    private func makeCompressedChunk(uncompressed: [UInt8], rawSnappy: [UInt8]) -> Data {
        var chunk = Data()
        chunk.append(0x00)
        appendLE24(4 + rawSnappy.count, to: &chunk)
        appendLE32(SnappyFrameDecompressor.maskedCRC32C(uncompressed), to: &chunk)
        chunk.append(contentsOf: rawSnappy)
        return chunk
    }

    func testDecodesCompressedUncompressedSkippableAndConcatenatedChunks() throws {
        var expected = Array("ABCD".utf8)
        expected += Array("ABCDABCD".utf8)
        expected += [UInt8](repeating: 0x58, count: 64)
        expected += expected[0..<12]
        let tailSlice = Array(expected[(expected.count - 12)..<expected.count])
        expected += tailSlice

        var rawSnappy = encodeVarint(expected.count)
        rawSnappy += [0x0C] + Array("ABCD".utf8)
        rawSnappy += [0x11, 0x04]
        rawSnappy += [0xF0, 63] + [UInt8](repeating: 0x58, count: 64)
        rawSnappy += [0x2E, 76, 0x00]
        rawSnappy += [0x2F, 12, 0x00, 0x00, 0x00]

        let rawPart2 = Array(" — followed by uncompressed chunk!\n".utf8)

        var frame = Data(SnappyFrameDecompressor.streamIdentifier)
        frame.append(0xFE); appendLE24(3, to: &frame); frame.append(contentsOf: [0, 0, 0])
        frame.append(makeCompressedChunk(uncompressed: expected, rawSnappy: rawSnappy))
        frame.append(0x85); appendLE24(2, to: &frame); frame.append(contentsOf: [0xAA, 0xBB])
        frame.append(contentsOf: SnappyFrameDecompressor.streamIdentifier)
        frame.append(makeUncompressedChunk(rawPart2))

        XCTAssertEqual(try FormatDetector.detect(data: frame), .snappy)
        let reader = try ArchiveReader.open(data: frame)
        XCTAssertEqual(reader.format, .snappy)
        XCTAssertEqual(reader.entries[0].methodDescription, "Snappy")
        XCTAssertEqual(try reader.read(reader.entries[0]), Data(expected + rawPart2))
    }

    func testTarInsideSnappyAndErrorHandling() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let tarBytes = try TarTestSupport.makeTar(entries: [HandTarEntry(name: "docs/readme.txt", contents: Data("snappy tar".utf8))])
        var frame = Data(SnappyFrameDecompressor.streamIdentifier)
        var offset = 0
        while offset < tarBytes.count {
            let end = min(offset + 65_536, tarBytes.count)
            frame.append(makeUncompressedChunk(Array(tarBytes[offset..<end])))
            offset = end
        }
        let url = dir.appendingPathComponent("archive.tar.sz")
        try frame.write(to: url)
        let reader = try ArchiveReader.open(url: url)
        XCTAssertEqual(reader.format, .tar)
        XCTAssertEqual(try reader.read(XCTUnwrap(reader.entries.first { $0.name == "docs/readme.txt" })), Data("snappy tar".utf8))

        // Corrupt CRC-32C rejected
        var badCRC = Data(SnappyFrameDecompressor.streamIdentifier)
        badCRC.append(makeUncompressedChunk(Array("hello".utf8)))
        badCRC[15] ^= 0xFF
        let badReader = try ArchiveReader.open(data: badCRC)
        XCTAssertThrowsError(try badReader.read(badReader.entries[0])) { error in
            guard case KaitoError.checksumMismatch = error else { return XCTFail("Expected checksumMismatch, got \(error)") }
        }

        // Reserved unskippable chunk rejected
        var badChunk = Data(SnappyFrameDecompressor.streamIdentifier)
        badChunk.append(0x02); appendLE24(1, to: &badChunk); badChunk.append(0x00)
        let unskippableReader = try ArchiveReader.open(data: badChunk)
        XCTAssertThrowsError(try unskippableReader.read(unskippableReader.entries[0])) { error in
            guard case KaitoError.unsupportedMethod = error else { return XCTFail("Expected unsupportedMethod, got \(error)") }
        }
    }
    // MARK: - Independent oracles

    /// 仕様書の値と RFC 3720 B.4 の CRC-32C、そこから手で求めた masked 値を固定する。
    func testCRC32CMatchesBitRecurrenceAtWordLaneAndChunkBoundaries() {
        var crc = UInt32.max
        var bytes: [UInt8] = [0xA5, 0x42, 0xEF]
        let lengths = Set(Array(0...208) + [255, 256, 257, 16383, 16384, 32767, 32768, 49152, 65535, 65536, 65537])
        for count in 0...65537 {
            if lengths.contains(count) {
                XCTAssertEqual(SnappyFrameDecompressor.crc32c(Array(bytes.dropFirst(3))), ~crc, "size \(count)")
                #if arch(arm64) || arch(x86_64)
                if kk_crc32c_supported() != 0 {
                    bytes.withUnsafeBufferPointer { buffer in
                        let start = buffer.baseAddress!.advanced(by: 3)
                        XCTAssertEqual(kk_crc32c(start, count, 0), ~crc, "scalar \(count)")
                        XCTAssertEqual(kk_crc32c(start, count, kk_crc16_has_folding()), ~crc, "folded \(count)")
                    }
                }
                #endif
            }
            let next = UInt8(truncatingIfNeeded: count * 73 + (count >> 5) + (count >> 13))
            bytes.append(next)
            crc ^= UInt32(next)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0x82F6_3B78) }
        }
    }

    func testCRC32CAndStreamIdentifierKnownAnswers() {
        XCTAssertEqual(SnappyFrameDecompressor.crc32c(Array("123456789".utf8)), 0xE306_9283)
        XCTAssertEqual(SnappyFrameDecompressor.crc32c([UInt8](repeating: 0, count: 32)), 0x8A91_36AA)
        XCTAssertEqual(SnappyFrameDecompressor.crc32c([UInt8](repeating: 0xFF, count: 32)), 0x62A8_AB43)
        // rotate right 15 (0x2507C60D) + 0xA282EAD8
        XCTAssertEqual(SnappyFrameDecompressor.maskedCRC32C(Array("123456789".utf8)), 0xC78A_B0E5)
        XCTAssertEqual(SnappyFrameDecompressor.streamIdentifier, Self.streamID)
    }

    /// snzip 1.0.5（-t framing2）が書いた stream を復号し、manifest の SHA-256 と照合する。
    func testDecodesSnzipFramedFixtures() throws {
        let manifestData = try Data(contentsOf: TestFixtures.url("snappy/manifest.json"))
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: manifestData) as? [String: Any])
        let fixtures = try XCTUnwrap(manifest["fixtures"] as? [[String: Any]])
        XCTAssertEqual(fixtures.count, 4)
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        for fixture in fixtures {
            let file = try XCTUnwrap(fixture["file"] as? String)
            let name = String(file.dropLast(4))
            let blob = try TestFixtures.base64("snappy/\(name)")
            XCTAssertEqual(blob.sha256Hex, fixture["sha256"] as? String, name)
            XCTAssertEqual(try FormatDetector.detect(data: blob), .snappy, name)

            // 小さな buffer でも同じ結果になる（pending の分割読み）。
            let decoded = try decode(blob, bufferSize: 13)
            XCTAssertEqual(decoded.count, fixture["dataSize"] as? Int, name)
            XCTAssertEqual(decoded.sha256Hex, fixture["dataSHA256"] as? String, name)

            let url = dir.appendingPathComponent(name)
            try blob.write(to: url)
            let reader = try ArchiveReader.open(url: url)
            if name == "bundle.tar.sz" {
                XCTAssertEqual(reader.format, .tar)
                XCTAssertEqual(reader.entries.map(\.name), ["a.txt", "b.bin"])
                XCTAssertEqual(try reader.read(reader.entries[0]), decoded.subdata(in: 512..<5_512))
            } else {
                XCTAssertEqual(reader.format, .snappy, name)
                XCTAssertEqual(reader.entries.map(\.name), [String(name.dropLast(3))])
                XCTAssertEqual(reader.entries[0].methodDescription, "Snappy")
                XCTAssertEqual(try reader.read(reader.entries[0]).sha256Hex, fixture["dataSHA256"] as? String, name)
            }
        }
    }

    /// snzip の stream の CRC を壊すと、圧縮 chunk・非圧縮 chunk とも checksumMismatch。
    func testCorruptedSnzipChecksumsAreRejected() throws {
        for (name, crcOffset) in [("text.sz", 14), ("random.sz", 14)] {
            var blob = try TestFixtures.base64("snappy/\(name)")
            blob[crcOffset] ^= 0x01
            XCTAssertThrowsError(try decode(blob), name) { error in
                guard case KaitoError.checksumMismatch = error else { return XCTFail("\(name): \(error)") }
            }
        }
        // 非圧縮 chunk の payload を 1 bit 壊しても同じ。
        var random = try TestFixtures.base64("snappy/random.sz")
        random[random.count - 1] ^= 0x80
        XCTAssertThrowsError(try decode(random)) { error in
            guard case KaitoError.checksumMismatch = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: - Framing rules

    /// chunk 数は ReadLimits.maxMetadataRecordCount（1 件の record 集合の上限）で数えない。
    func testStreamWithMoreChunksThanTheMetadataRecordLimitDecodes() throws {
        let count = 70_000
        var frame = Data(Self.streamID)
        let single = makeUncompressedChunk([0x78])
        for _ in 0..<count { frame.append(single) }
        let decoded = try decode(frame)
        XCTAssertEqual(decoded, Data(repeating: 0x78, count: count))

        var limits = ReadLimits()
        limits.maxMetadataRecordCount = 16
        XCTAssertEqual(try decode(frame, limits: limits).count, count)
    }

    func testFramingRules() throws {
        // stream identifier は先頭に必須。
        XCTAssertThrowsError(try decode(makeUncompressedChunk(Array("x".utf8)))) { error in
            guard case KaitoError.unsupportedFormat = error else { return XCTFail("\(error)") }
        }
        // 途中の stream identifier は長さと内容が正しければ読み飛ばす。
        var concatenated = Data(Self.streamID)
        concatenated.append(makeUncompressedChunk(Array("one".utf8)))
        concatenated.append(Data(Self.streamID))
        concatenated.append(makeUncompressedChunk(Array("two".utf8)))
        XCTAssertEqual(try decode(concatenated), Data("onetwo".utf8))

        var wrongID = Data(Self.streamID)
        wrongID.append(Data([0xFF, 0x06, 0x00, 0x00] + Array("sNaPpX".utf8)))
        assertMalformed(wrongID, "identifier payload")
        var shortID = Data(Self.streamID)
        shortID.append(Data([0xFF, 0x05, 0x00, 0x00] + Array("sNaPp".utf8)))
        assertMalformed(shortID, "identifier length")

        // 0x80...0xFD は読み飛ばし、0xFE は padding。
        var skippable = Data(Self.streamID)
        for type: UInt8 in [0x80, 0xFD, 0xFE] {
            skippable.append(type)
            appendLE24(3, to: &skippable)
            skippable.append(contentsOf: [type, 0x01, 0x02])
        }
        skippable.append(makeUncompressedChunk(Array("kept".utf8)))
        XCTAssertEqual(try decode(skippable), Data("kept".utf8))

        // 0x02...0x7F は予約済みの読み飛ばせない chunk。
        for type: UInt8 in [0x02, 0x7F] {
            var reserved = Data(Self.streamID)
            reserved.append(type)
            appendLE24(0, to: &reserved)
            XCTAssertThrowsError(try decode(reserved)) { error in
                guard case KaitoError.unsupportedMethod = error else { return XCTFail("0x\(type): \(error)") }
            }
        }

        // data chunk は 65536 byte まで。
        let fullChunk = [UInt8](repeating: 0x41, count: 65_536)
        var full = Data(Self.streamID)
        full.append(makeUncompressedChunk(fullChunk))
        XCTAssertEqual(try decode(full).count, 65_536)
        var oversized = Data(Self.streamID)
        oversized.append(makeUncompressedChunk(fullChunk + [0x41]))
        assertMalformed(oversized, "uncompressed 65537")
        var oversizedCompressed = Data(Self.streamID)
        let declared65537 = encodeVarint(65_537) + [0x00, 0x41]
        oversizedCompressed.append(makeCompressedChunk(uncompressed: fullChunk + [0x41], rawSnappy: declared65537))
        assertMalformed(oversizedCompressed, "compressed 65537")

        // 圧縮 chunk の CRC は展開後の data に対するもの。
        var compressedCRCOfPayload = Data(Self.streamID)
        let raw = encodeVarint(4) + [0x0C] + Array("ABCD".utf8)
        compressedCRCOfPayload.append(makeCompressedChunk(uncompressed: raw, rawSnappy: raw))
        XCTAssertThrowsError(try decode(compressedCRCOfPayload)) { error in
            guard case KaitoError.checksumMismatch = error else { return XCTFail("\(error)") }
        }

        // 短すぎる chunk、途中で切れた header と本体。
        var shortChunk = Data(Self.streamID)
        shortChunk.append(contentsOf: [0x01, 0x03, 0x00, 0x00, 0x00, 0x00, 0x00])
        assertMalformed(shortChunk, "chunk without checksum")
        var valid = Data(Self.streamID)
        valid.append(makeUncompressedChunk(Array("truncate me".utf8)))
        for cut in [valid.count - 1, Self.streamID.count + 2, Self.streamID.count + 5] {
            XCTAssertThrowsError(try decode(valid.prefix(cut)), "cut \(cut)") { error in
                guard case KaitoError.truncated = error else { return XCTFail("cut \(cut): \(error)") }
            }
        }
    }

    // MARK: - Raw Snappy block

    func testCopyLengthsAtExactAndPaddedBoundaries() throws {
        for distance in [1, 2, 3, 4, 7, 8, 9, 15, 16, 17, 31, 32, 33, 64] {
            let seed = (0..<distance).map { UInt8(truncatingIfNeeded: $0 * 31 + 7) }
            let literal: [UInt8] = distance <= 60 ? [UInt8((distance - 1) << 2)] : [0xF0, 63]
            for length in 1...64 {
                for padding in [0, 63, 64] {
                    var expected = seed
                    for index in 0..<length { expected.append(seed[index % distance]) }
                    var block = encodeVarint(expected.count + padding) + literal + seed
                    block += [UInt8(((length - 1) << 2) | 2), UInt8(distance), 0]
                    if padding > 0 {
                        let suffix = [UInt8](repeating: 0xB6, count: padding)
                        block += [0xF0, UInt8(padding - 1)] + suffix
                        expected += suffix
                    }
                    XCTAssertEqual(try SnappyBlockDecoder.decode(block, maximumLength: expected.count), expected,
                                   "distance \(distance), length \(length), padding \(padding)")
                }
            }
        }
    }

    func testBlockCopiesIncludingOverlap() throws {
        let overlap: [UInt8] = encodeVarint(12) + [0x04] + Array("ab".utf8) + [UInt8((10 - 4) << 2 | 1), 2]
        XCTAssertEqual(try SnappyBlockDecoder.decode(overlap, maximumLength: 65_536), Array("abababababab".utf8))

        // literal "z" + 2-byte-offset copy (offset 1, length 64) = 65 個の "z"。
        let run: [UInt8] = encodeVarint(65) + [0x00] + Array("z".utf8) + [UInt8((64 - 1) << 2 | 2), 1, 0]
        XCTAssertEqual(try SnappyBlockDecoder.decode(run, maximumLength: 65_536), [UInt8](repeating: 0x7A, count: 65))

        // 4-byte-offset copy（重ならない）と、出力末尾に連なる copy の連鎖。
        let far: [UInt8] = encodeVarint(16) + [0x1C] + Array("01234567".utf8) + [UInt8((8 - 1) << 2 | 3), 8, 0, 0, 0]
        XCTAssertEqual(try SnappyBlockDecoder.decode(far, maximumLength: 65_536), Array("0123456701234567".utf8))

        // 64 KiB を 64 byte の copy 1023 個で埋める（各 copy は直前の 64 byte を写す）。
        let seed = (0..<64).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) }
        var dense = encodeVarint(65_536) + [0xF0, 63] + seed
        for _ in 0..<1_023 { dense += [UInt8((64 - 1) << 2 | 2), 64, 0] }
        let expected = (0..<65_536).map { seed[$0 % 64] }
        XCTAssertEqual(try SnappyBlockDecoder.decode(dense, maximumLength: 65_536), expected)
    }

    func testMalformedBlocksAreRejected() {
        let cases: [(String, [UInt8], ExpectedError)] = [
            ("empty input", [], .truncated),
            ("varint overflow", [UInt8](repeating: 0xFF, count: 10) + [0x01], .malformed),
            ("unterminated varint", [0x80, 0x80], .truncated),
            ("declared over maximum", encodeVarint(65_537), .malformed),
            ("copy offset 0", encodeVarint(8) + [0x0C] + Array("ABCD".utf8) + [0x01, 0x00], .malformed),
            ("copy offset beyond output", encodeVarint(8) + [0x0C] + Array("ABCD".utf8) + [0x01, 0x05], .malformed),
            ("2-byte offset beyond output", encodeVarint(8) + [0x0C] + Array("ABCD".utf8) + [0x0E, 0x05, 0x00], .malformed),
            ("4-byte offset beyond output", encodeVarint(8) + [0x0C] + Array("ABCD".utf8) + [0x0F, 0x00, 0x00, 0x01, 0x00], .malformed),
            ("copy before any output", encodeVarint(4) + [0x01, 0x01], .malformed),
            ("copy past declared length", encodeVarint(6) + [0x0C] + Array("ABCD".utf8) + [0x01, 0x04], .malformed),
            ("literal past declared length", encodeVarint(2) + [0x0C] + Array("ABCD".utf8), .malformed),
            ("literal past input", encodeVarint(4) + [0x0C] + Array("AB".utf8), .truncated),
            ("long literal length past input", encodeVarint(100) + [0xF0], .truncated),
            ("copy tag without offset", encodeVarint(8) + [0x0C] + Array("ABCD".utf8) + [0x01], .truncated),
            ("output shorter than declared", encodeVarint(5) + [0x0C] + Array("ABCD".utf8), .malformed),
            ("input after a zero-length block", encodeVarint(0) + [0x00, 0x41], .malformed),
        ]
        for (label, input, expected) in cases {
            XCTAssertThrowsError(try SnappyBlockDecoder.decode(input, maximumLength: 65_536), label) { error in
                XCTAssertTrue(expected.matches(error), "\(label): \(error)")
            }
        }
        XCTAssertEqual(try SnappyBlockDecoder.decode(encodeVarint(0), maximumLength: 65_536), [])
    }

    // MARK: - Helpers

    private static let streamID: [UInt8] = [0xFF, 0x06, 0x00, 0x00] + Array("sNaPpY".utf8)

    private enum ExpectedError {
        case truncated, malformed

        func matches(_ error: Error) -> Bool {
            guard let error = error as? KaitoError else { return false }
            switch (self, error) {
            case (.truncated, .truncated): return true
            case (.malformed, .malformed): return true
            default: return false
            }
        }
    }

    private func assertMalformed(_ data: Data, _ label: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try decode(data), label, file: file, line: line) { error in
            guard case KaitoError.malformed = error else {
                return XCTFail("\(label): expected malformed, got \(error)", file: file, line: line)
            }
        }
    }

    private func decode(_ data: Data, limits: ReadLimits = ReadLimits(), bufferSize: Int = 65_536) throws -> Data {
        let decoder = try SnappyFrameDecompressor(source: DataByteSource(data: data), limits: limits)
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while true {
            let count = try buffer.withUnsafeMutableBytes { try decoder.read(into: $0) }
            if count == 0 { break }
            output.append(Data(buffer[..<count]))
        }
        XCTAssertTrue(decoder.isFinished)
        return output
    }
}
