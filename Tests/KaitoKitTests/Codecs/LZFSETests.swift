import Compression
import Foundation
@testable import KaitoKit
import XCTest

final class LZFSETests: XCTestCase {
    private func compressLZFSE(_ data: Data) throws -> Data {
        var dst = [UInt8](repeating: 0, count: max(64, data.count + 4096))
        var dummy: UInt8 = 0
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!, dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!, src_size: 0, state: nil
        )
        XCTAssertNotEqual(compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_LZFSE), COMPRESSION_STATUS_ERROR)
        defer { compression_stream_destroy(&stream) }
        var output = Data()
        var offset = 0
        while true {
            let status: compression_status = data.withUnsafeBytes { src in
                dst.withUnsafeMutableBytes { out in
                    stream.src_ptr = src.baseAddress.map { $0.assumingMemoryBound(to: UInt8.self).advanced(by: offset) } ?? withUnsafePointer(to: &dummy) { $0 }
                    stream.src_size = data.count - offset
                    stream.dst_ptr = out.baseAddress!.assumingMemoryBound(to: UInt8.self)
                    stream.dst_size = out.count
                    return compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }
            }
            let consumed = (data.count - offset) - stream.src_size
            let produced = dst.count - stream.dst_size
            offset += consumed
            if produced > 0 { output.append(contentsOf: dst[..<produced]) }
            if status == COMPRESSION_STATUS_END { break }
            XCTAssertEqual(status, COMPRESSION_STATUS_OK)
        }
        return output
    }

    func testRoundTripEmptySmallMediumLargeAndRandomPayloads() throws {
        let payloads: [(String, Data)] = [
            ("empty", Data()),
            ("small", Data("Hello LZFSE!\n".utf8)),
            ("lzvn", Data(repeating: 0x41, count: 400)),
            ("structured", Data((0..<128_000).map { UInt8(($0 * 31 + ($0 >> 7)) & 0xFF) })),
            ("incompressible", Data((0..<32_768).map { UInt8(($0 * 1103515245 &+ 12345) >> 16 & 0xFF) }))
        ]
        for (label, payload) in payloads {
            let compressed = try compressLZFSE(payload)
            XCTAssertEqual(try FormatDetector.detect(data: compressed), .lzfse, label)
            let reader = try ArchiveReader.open(data: compressed)
            XCTAssertEqual(reader.format, .lzfse, label)
            XCTAssertEqual(reader.entries.count, 1, label)
            XCTAssertEqual(reader.entries[0].methodDescription, "LZFSE", label)
            XCTAssertEqual(try reader.read(reader.entries[0]), payload, label)

            // 1 byte ずつ読む小さな buffer でも同じ結果になる。
            let decoder = try LZFSEDecompressor(source: DataByteSource(data: compressed))
            var decoded = Data()
            var chunk = [UInt8](repeating: 0, count: 13)
            while true {
                let n = try chunk.withUnsafeMutableBytes { try decoder.read(into: $0) }
                if n == 0 { break }
                decoded.append(contentsOf: chunk[..<n])
            }
            XCTAssertTrue(decoder.isFinished, label)
            XCTAssertEqual(decoded, payload, label)
        }
    }

    func testFallbackNamingAndCompressedTarAndCpio() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let noteBytes = Data("LZFSE single file\n".utf8)
        let lzfseURL = dir.appendingPathComponent("notes.txt.lzfse")
        try compressLZFSE(noteBytes).write(to: lzfseURL)
        let singleReader = try ArchiveReader.open(url: lzfseURL)
        XCTAssertEqual(singleReader.format, .lzfse)
        XCTAssertEqual(singleReader.entries.map(\.name), ["notes.txt"])
        XCTAssertEqual(try singleReader.read(singleReader.entries[0]), noteBytes)

        // .tar.lzfse
        let tarBytes = try TarTestSupport.makeTar(entries: [HandTarEntry(name: "dir/hello.txt", contents: Data("tar inside lzfse".utf8))])
        let tarLzfseURL = dir.appendingPathComponent("bundle.tar.lzfse")
        try compressLZFSE(tarBytes).write(to: tarLzfseURL)
        let tarReader = try ArchiveReader.open(url: tarLzfseURL)
        XCTAssertEqual(tarReader.format, .tar)
        XCTAssertEqual(tarReader.entries.map(\.name), ["dir/hello.txt"])
        XCTAssertEqual(try tarReader.read(tarReader.entries[0]), Data("tar inside lzfse".utf8))

        // .cpio.lzfse
        let cpioBytes = try TestFixtures.base64("container/newc.cpio")
        let plainCpio = try ArchiveReader.open(data: cpioBytes)
        let cpioLzfseURL = dir.appendingPathComponent("bundle.cpio.lzfse")
        try compressLZFSE(cpioBytes).write(to: cpioLzfseURL)
        let cpioReader = try ArchiveReader.open(url: cpioLzfseURL)
        XCTAssertEqual(cpioReader.format, .cpio)
        XCTAssertEqual(cpioReader.entries.map(\.name), plainCpio.entries.map(\.name))
    }

    func testRejectsTrailingGarbageAndTruncation() throws {
        let payload = Data("Repeated LZFSE content for truncation testing.\n".utf8)
        let compressed = try compressLZFSE(Data(repeating: 0x42, count: 4096) + payload)

        // Trailing garbage after bvx$
        var withTrailer = compressed
        withTrailer.append(contentsOf: [0x01, 0x02, 0x03, 0x04])
        let reader = try ArchiveReader.open(data: withTrailer)
        XCTAssertThrowsError(try reader.read(reader.entries[0])) { error in
            guard case KaitoError.malformed = error else { return XCTFail("Expected malformed, got \(error)") }
        }

        // Truncated stream (missing end marker)
        let truncated = compressed.prefix(compressed.count - 2)
        let truncReader = try ArchiveReader.open(data: Data(truncated))
        XCTAssertThrowsError(try truncReader.read(truncReader.entries[0])) { error in
            guard case KaitoError.truncated = error else { return XCTFail("Expected truncated, got \(error)") }
        }
    }
    /// end-of-stream (`bvx$`) の後の入力は、末尾が `bvx$` でも受け付けない（連結した 2 本目の stream も）。
    /// 終端が入力 chunk（256 KiB）の境界の前にある場合と後にある場合の両方を確かめる。
    func testRejectsDataAfterEndOfStreamMarker() throws {
        var generator = SystemRandomNumberGenerator()
        let small = try compressLZFSE(Data("first stream\n".utf8))
        let second = try compressLZFSE(Data("second stream\n".utf8))
        let large = try compressLZFSE(Data((0..<300_000).map { _ in UInt8.random(in: 0...255, using: &generator) }))
        XCTAssertGreaterThan(large.count, LZFSEDecompressor.chunkSize)
        let endMarker = Data("bvx$".utf8)
        let cases: [(String, Data)] = [
            ("small + small stream", small + second),
            ("small + junk + bvx$", small + Data([1, 2, 3, 4]) + endMarker),
            ("small + bvx$", small + endMarker),
            ("large + small stream", large + second),
            ("large + junk + bvx$", large + Data([1, 2, 3, 4]) + endMarker),
            ("small + large stream", small + large),
        ]
        for (label, data) in cases {
            XCTAssertThrowsError(try decodeAll(data), label) { error in
                guard case KaitoError.malformed = error else { return XCTFail("\(label): \(error)") }
            }
        }
        XCTAssertEqual(try decodeAll(small), Data("first stream\n".utf8))
        XCTAssertEqual(try decodeAll(large).count, 300_000)
    }

    private func decodeAll(_ data: Data) throws -> Data {
        let decoder = try LZFSEDecompressor(source: DataByteSource(data: data))
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = try buffer.withUnsafeMutableBytes { try decoder.read(into: $0) }
            if count == 0 { break }
            output.append(Data(buffer[..<count]))
        }
        XCTAssertTrue(decoder.isFinished)
        return output
    }
}
