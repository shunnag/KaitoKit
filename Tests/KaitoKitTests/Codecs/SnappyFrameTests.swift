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
}
