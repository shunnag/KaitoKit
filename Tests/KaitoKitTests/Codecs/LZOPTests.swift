import Foundation
@testable import KaitoKit
import XCTest

final class LZOPTests: XCTestCase {
    private func appendBE16(_ v: UInt16, to out: inout [UInt8]) {
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    }

    private func appendBE32(_ v: UInt32, to out: inout [UInt8]) {
        out.append(UInt8((v >> 24) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8(v & 0xFF))
    }

    private func makeLZOP(
        blocks: [(uncompressed: [UInt8], compressed: [UInt8])],
        name: String = "sample.txt",
        flags: UInt32 = LZOPHeader.flagAdler32Decompressed | LZOPHeader.flagCRC32Decompressed | LZOPHeader.flagHeaderCRC32,
        mode: UInt32 = 0o100644,
        mtime: UInt64 = 1_700_000_000,
        extraField: [UInt8]? = nil
    ) -> Data {
        var effectiveFlags = flags
        if extraField != nil { effectiveFlags |= LZOPHeader.flagExtraField }
        var body: [UInt8] = []
        appendBE16(0x1040, to: &body) // version
        appendBE16(0x20A0, to: &body) // libVersion
        appendBE16(0x0940, to: &body) // versionNeeded
        body.append(1)                // method: LZO1X_1
        body.append(5)                // level
        appendBE32(effectiveFlags, to: &body)
        appendBE32(mode, to: &body)
        appendBE32(UInt32(mtime & 0xFFFF_FFFF), to: &body)
        appendBE32(UInt32((mtime >> 32) & 0xFFFF_FFFF), to: &body)
        let nameBytes = Array(name.utf8)
        body.append(UInt8(nameBytes.count))
        body.append(contentsOf: nameBytes)

        let headerCksum = (effectiveFlags & LZOPHeader.flagHeaderCRC32) != 0
            ? CRC32.checksum(body)
            : LZOPHeader.adler32(body)
        appendBE32(headerCksum, to: &body)

        if let extraField {
            appendBE32(UInt32(extraField.count), to: &body)
            body.append(contentsOf: extraField)
            let extraCksum = (effectiveFlags & LZOPHeader.flagHeaderCRC32) != 0
                ? CRC32.checksum(extraField)
                : LZOPHeader.adler32(extraField)
            appendBE32(extraCksum, to: &body)
        }

        for block in blocks {
            appendBE32(UInt32(block.uncompressed.count), to: &body)
            appendBE32(UInt32(block.compressed.count), to: &body)
            if (effectiveFlags & LZOPHeader.flagAdler32Decompressed) != 0 {
                appendBE32(LZOPHeader.adler32(block.uncompressed), to: &body)
            }
            if (effectiveFlags & LZOPHeader.flagCRC32Decompressed) != 0 {
                appendBE32(CRC32.checksum(block.uncompressed), to: &body)
            }
            if block.compressed.count < block.uncompressed.count {
                if (effectiveFlags & LZOPHeader.flagAdler32Compressed) != 0 {
                    appendBE32(LZOPHeader.adler32(block.compressed), to: &body)
                }
                if (effectiveFlags & LZOPHeader.flagCRC32Compressed) != 0 {
                    appendBE32(CRC32.checksum(block.compressed), to: &body)
                }
            }
            body.append(contentsOf: block.compressed)
        }
        // End-of-member block (uncompressed size = 0)
        appendBE32(0, to: &body)
        return Data(LZOPHeader.magic + body)
    }

    func testLZO1XDecompressorAllInstructionClasses() throws {
        // Construct a single LZO1X stream hitting:
        // 1. Initial t > 17: lit=5 ("HELLO"), t = 17 + 5 = 22
        // 2. firstLiteralRun -> M2 match: dist=5, len=5, tail=1 ("!")
        //    M2: (len-1)<<5 | ((dist-1)&7)<<2 | tail = (4<<5)|(4<<2)|1 = 0x91, next=(dist-1)>>3 = 0x00
        //    Emits "HELLO" + "!" -> total "HELLOHELLO!"
        // 3. After tail=1 -> directly in match state:
        //    M3 match: dist=11, len=20 (overlapping RLE! len-2=18 -> tag=32|18=0x32), tail=0
        //    lo = ((dist-1)&63)<<2 | tail = 10<<2 = 40, hi = (dist-1)>>6 = 0
        // 4. EOF marker: 0x11, 0x00, 0x00
        var lzo: [UInt8] = [22] + Array("HELLO".utf8)
        lzo += [0x91, 0x00, UInt8(ascii: "!")]
        lzo += [0x32, 40, 0x00]
        lzo += [0x11, 0x00, 0x00]

        var expected = Array("HELLOHELLO!".utf8)
        let start = expected.count - 11
        for i in 0..<20 { expected.append(expected[start + i]) }

        let decoded = try LZO1XDecompressor.decode(lzo, expectedLength: expected.count)
        XCTAssertEqual(decoded, expected)

        // Wrap in full LZOP container with header metadata, extra field, and all 4 checksums
        let flags = LZOPHeader.flagAdler32Decompressed | LZOPHeader.flagCRC32Decompressed
            | LZOPHeader.flagAdler32Compressed | LZOPHeader.flagCRC32Compressed
        let storedBlock = Array("Stored second block.\n".utf8)
        let lzoArchive = makeLZOP(
            blocks: [(expected, lzo), (storedBlock, storedBlock)],
            name: "hello.txt",
            flags: flags,
            mode: 0o100755,
            extraField: Array("extra".utf8)
        )
        XCTAssertEqual(try FormatDetector.detect(data: lzoArchive), .lzop)
        let reader = try ArchiveReader.open(data: lzoArchive)
        XCTAssertEqual(reader.format, .lzop)
        XCTAssertEqual(reader.entries[0].name, "hello.txt")
        XCTAssertEqual(reader.entries[0].posixPermissions, 0o755)
        XCTAssertEqual(reader.entries[0].methodDescription, "LZO1X (lzop)")
        XCTAssertEqual(try reader.read(reader.entries[0]), Data(expected + storedBlock))
    }

    func testTarInsideLZOPAndCorruptionRejection() throws {
        let dir = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let tarBytes = Array(try TarTestSupport.makeTar(entries: [HandTarEntry(name: "a/b.txt", contents: Data("lzop tar".utf8))]))
        let tzo = makeLZOP(blocks: [(tarBytes, tarBytes)], name: "bundle.tar")
        let url = dir.appendingPathComponent("bundle.tzo")
        try tzo.write(to: url)
        let reader = try ArchiveReader.open(url: url)
        XCTAssertEqual(reader.format, .tar)
        XCTAssertEqual(try reader.read(XCTUnwrap(reader.entries.first { $0.name == "a/b.txt" })), Data("lzop tar".utf8))

        // Corrupt decompressed CRC-32 rejected
        var bad = makeLZOP(blocks: [(Array("payload".utf8), Array("payload".utf8))], name: "x.txt")
        bad[bad.count - 6] ^= 0xFF
        let badReader = try ArchiveReader.open(data: bad)
        XCTAssertThrowsError(try badReader.read(badReader.entries[0])) { error in
            guard case KaitoError.checksumMismatch = error else { return XCTFail("Expected checksumMismatch, got \(error)") }
        }
    }
}
