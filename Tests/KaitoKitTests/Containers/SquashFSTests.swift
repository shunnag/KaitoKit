import Foundation
@testable import KaitoKit
import XCTest
private import zlib

final class SquashFSTests: XCTestCase {
    private func appendLE16(_ v: UInt16, to out: inout [UInt8]) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
    }

    private func appendLE32(_ v: UInt32, to out: inout [UInt8]) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 24) & 0xFF))
    }

    private func appendLE64(_ v: UInt64, to out: inout [UInt8]) {
        for i in 0..<8 {
            out.append(UInt8((v >> UInt64(i * 8)) & 0xFF))
        }
    }

    private func zlibCompress(_ input: [UInt8]) -> [UInt8] {
        var bound = zlib.compressBound(uLong(input.count))
        var out = [UInt8](repeating: 0, count: Int(bound))
        let rc = input.withUnsafeBytes { src in
            out.withUnsafeMutableBytes { dst in
                zlib.compress2(
                    dst.baseAddress!.assumingMemoryBound(to: Bytef.self),
                    &bound,
                    src.baseAddress!.assumingMemoryBound(to: Bytef.self),
                    uLong(input.count),
                    Z_DEFAULT_COMPRESSION
                )
            }
        }
        XCTAssertEqual(rc, Z_OK)
        return Array(out[..<Int(bound)])
    }

    private func wrapMetadataBlock(_ plain: [UInt8], compress: Bool) -> [UInt8] {
        var block: [UInt8] = []
        if compress {
            let packed = zlibCompress(plain)
            appendLE16(UInt16(packed.count), to: &block)
            block.append(contentsOf: packed)
        } else {
            appendLE16(UInt16(plain.count) | 0x8000, to: &block)
            block.append(contentsOf: plain)
        }
        return block
    }

    /// Builds a valid SquashFS 4.0 image containing:
    /// - `hello.txt` (small file packed in fragment block)
    /// - `sub/` (directory)
    /// - `sub/big.bin` (multi-block file: compressed block 0 + sparse zero block 1 + fragment tail)
    /// - `link.txt` -> `hello.txt` (symlink)
    private func buildSquashFSImage(compressBlocks: Bool) -> (image: Data, hello: Data, big: Data) {
        let blockSize: UInt32 = 4_096
        let blockLog: UInt16 = 12
        let hello = Array("Hello SquashFS 4.0!\n".utf8)
        let block0 = (0..<4_096).map { UInt8(($0 * 13 + 5) & 0xFF) }
        let block1Sparse = [UInt8](repeating: 0, count: 4_096)
        let bigTail = Array("TAIL-DATA-IN-FRAGMENT".utf8)
        let big = block0 + block1Sparse + bigTail

        var img = [UInt8](repeating: 0, count: 96) // Superblock placeholder

        // 1. Data block 0 of sub/big.bin
        let bigBlocksStart = UInt64(img.count)
        let block0Stored: [UInt8]
        let block0SizeWord: UInt32
        if compressBlocks {
            block0Stored = zlibCompress(block0)
            block0SizeWord = UInt32(block0Stored.count)
        } else {
            block0Stored = block0
            block0SizeWord = UInt32(block0Stored.count) | 0x0100_0000
        }
        img.append(contentsOf: block0Stored)
        let block1SizeWord: UInt32 = 0 // Sparse zero block!

        // 2. Fragment block 0: contains hello + bigTail
        let frag0Start = UInt64(img.count)
        let fragPlain = hello + bigTail
        let fragStored: [UInt8]
        let fragSizeWord: UInt32
        if compressBlocks {
            fragStored = zlibCompress(fragPlain)
            fragSizeWord = UInt32(fragStored.count)
        } else {
            fragStored = fragPlain
            fragSizeWord = UInt32(fragStored.count) | 0x0100_0000
        }
        img.append(contentsOf: fragStored)

        // 3. Build inodes (placed inside one metadata block!)
        // Inode numbering: 1=hello.txt, 2=sub/big.bin, 3=link.txt, 4=sub/, 5=root/
        var inodeBuf: [UInt8] = []

        func appendCommon(type: UInt16, mode: UInt16, inodeNum: UInt32) {
            appendLE16(type, to: &inodeBuf)
            appendLE16(mode, to: &inodeBuf)
            appendLE16(0, to: &inodeBuf) // uidIdx -> 1000
            appendLE16(1, to: &inodeBuf) // gidIdx -> 100
            appendLE32(1_700_000_000, to: &inodeBuf)
            appendLE32(inodeNum, to: &inodeBuf)
        }

        // Inode 1: hello.txt (type 2 basic file, 0 full blocks, fragment 0 offset 0)
        let helloInodeOffset = UInt16(inodeBuf.count)
        appendCommon(type: 2, mode: 0o644, inodeNum: 1)
        appendLE32(0, to: &inodeBuf) // blocksStart
        appendLE32(0, to: &inodeBuf) // fragIndex
        appendLE32(0, to: &inodeBuf) // blockOffset in fragment
        appendLE32(UInt32(hello.count), to: &inodeBuf)

        // Inode 2: sub/big.bin (type 9 extended file, 2 full blocks + fragment 0 tail)
        let bigInodeOffset = UInt16(inodeBuf.count)
        appendCommon(type: 9, mode: 0o755, inodeNum: 2)
        appendLE64(bigBlocksStart, to: &inodeBuf)
        appendLE64(UInt64(big.count), to: &inodeBuf)
        appendLE64(4_096, to: &inodeBuf) // sparse bytes
        appendLE32(1, to: &inodeBuf) // linkCount
        appendLE32(0, to: &inodeBuf) // fragIndex
        appendLE32(UInt32(hello.count), to: &inodeBuf) // fragOffset
        appendLE32(0xFFFF_FFFF, to: &inodeBuf) // xattrIdx
        appendLE32(block0SizeWord, to: &inodeBuf)
        appendLE32(block1SizeWord, to: &inodeBuf)

        // Inode 3: link.txt (type 3 basic symlink)
        let linkInodeOffset = UInt16(inodeBuf.count)
        let linkTarget = Array("hello.txt".utf8)
        appendCommon(type: 3, mode: 0o777, inodeNum: 3)
        appendLE32(1, to: &inodeBuf) // linkCount
        appendLE32(UInt32(linkTarget.count), to: &inodeBuf)
        inodeBuf.append(contentsOf: linkTarget)

        // Directory table buffer:
        // First: sub/ directory entries -> ["big.bin"]
        var dirBuf: [UInt8] = []
        let subDirOffset = UInt16(dirBuf.count)
        appendLE32(0, to: &dirBuf) // count - 1 = 0 (1 entry)
        appendLE32(0, to: &dirBuf) // startBlock = 0
        appendLE32(2, to: &dirBuf) // base inodeNumber
        appendLE16(bigInodeOffset, to: &dirBuf)
        appendLE16(0, to: &dirBuf) // inodeOffset
        appendLE16(2, to: &dirBuf) // type = file
        let bigName = Array("big.bin".utf8)
        appendLE16(UInt16(bigName.count - 1), to: &dirBuf)
        dirBuf.append(contentsOf: bigName)
        let subDirBytesLen = dirBuf.count - Int(subDirOffset)

        // Inode 4: sub/ (type 1 basic dir)
        let subInodeOffset = UInt16(inodeBuf.count)
        appendCommon(type: 1, mode: 0o755, inodeNum: 4)
        appendLE32(0, to: &inodeBuf) // dir blockIndex
        appendLE32(2, to: &inodeBuf) // linkCount
        appendLE16(UInt16(subDirBytesLen + 3), to: &inodeBuf) // fileSize = bytes + 3
        appendLE16(subDirOffset, to: &inodeBuf)
        appendLE32(5, to: &inodeBuf) // parentInode

        // Root directory entries -> ["hello.txt", "link.txt", "sub"]
        let rootDirOffset = UInt16(dirBuf.count)
        appendLE32(2, to: &dirBuf) // count - 1 = 2 (3 entries)
        appendLE32(0, to: &dirBuf) // startBlock = 0
        appendLE32(1, to: &dirBuf) // base inodeNumber
        for (off, typ, name) in [(helloInodeOffset, UInt16(2), "hello.txt"),
                                 (linkInodeOffset, UInt16(3), "link.txt"),
                                 (subInodeOffset, UInt16(1), "sub")] {
            let nb = Array(name.utf8)
            appendLE16(off, to: &dirBuf)
            appendLE16(0, to: &dirBuf)
            appendLE16(typ, to: &dirBuf)
            appendLE16(UInt16(nb.count - 1), to: &dirBuf)
            dirBuf.append(contentsOf: nb)
        }
        let rootDirBytesLen = dirBuf.count - Int(rootDirOffset)

        // Inode 5: root/ (type 1 basic dir)
        let rootInodeOffset = UInt16(inodeBuf.count)
        appendCommon(type: 1, mode: 0o755, inodeNum: 5)
        appendLE32(0, to: &inodeBuf)
        appendLE32(3, to: &inodeBuf)
        appendLE16(UInt16(rootDirBytesLen + 3), to: &inodeBuf)
        appendLE16(rootDirOffset, to: &inodeBuf)
        appendLE32(5, to: &inodeBuf)

        // 4. Write inode table, directory table, fragment table, ID table
        let inodeTableStart = UInt64(img.count)
        img.append(contentsOf: wrapMetadataBlock(inodeBuf, compress: compressBlocks))

        let dirTableStart = UInt64(img.count)
        img.append(contentsOf: wrapMetadataBlock(dirBuf, compress: compressBlocks))

        var fragTableBlock: [UInt8] = []
        appendLE64(frag0Start, to: &fragTableBlock)
        appendLE32(fragSizeWord, to: &fragTableBlock)
        appendLE32(0, to: &fragTableBlock)
        let fragMetaBlockOffset = UInt64(img.count)
        img.append(contentsOf: wrapMetadataBlock(fragTableBlock, compress: compressBlocks))
        let fragTableStart = UInt64(img.count)
        appendLE64(fragMetaBlockOffset, to: &img)

        var idTableBlock: [UInt8] = []
        appendLE32(1000, to: &idTableBlock)
        appendLE32(100, to: &idTableBlock)
        let idMetaBlockOffset = UInt64(img.count)
        img.append(contentsOf: wrapMetadataBlock(idTableBlock, compress: compressBlocks))
        let idTableStart = UInt64(img.count)
        appendLE64(idMetaBlockOffset, to: &img)

        let bytesUsed = UInt64(img.count)

        // Fill superblock
        var sb: [UInt8] = []
        sb.append(contentsOf: SquashFSReader.magic)
        appendLE32(5, to: &sb) // inodeCount
        appendLE32(1_700_000_000, to: &sb) // mtime
        appendLE32(blockSize, to: &sb)
        appendLE32(1, to: &sb) // fragmentEntryCount
        appendLE16(1, to: &sb) // compression = gzip (zlib)
        appendLE16(blockLog, to: &sb)
        appendLE16(0, to: &sb) // flags
        appendLE16(2, to: &sb) // idCount
        appendLE16(4, to: &sb) // versionMajor
        appendLE16(0, to: &sb) // versionMinor
        appendLE64(UInt64(rootInodeOffset), to: &sb) // rootInodeRef (block 0, inner rootInodeOffset)
        appendLE64(bytesUsed, to: &sb)
        appendLE64(idTableStart, to: &sb)
        appendLE64(0xFFFF_FFFF_FFFF_FFFF, to: &sb) // xattrIdTableStart
        appendLE64(inodeTableStart, to: &sb)
        appendLE64(dirTableStart, to: &sb)
        appendLE64(fragTableStart, to: &sb)
        appendLE64(0xFFFF_FFFF_FFFF_FFFF, to: &sb) // lookupTableStart
        XCTAssertEqual(sb.count, 96)
        img.replaceSubrange(0..<96, with: sb)

        return (Data(img), Data(hello), Data(big))
    }

    func testReadsZlibAndUncompressedSquashFSImagesWithFragmentsAndSparseBlocks() throws {
        for compress in [false, true] {
            let (image, hello, big) = buildSquashFSImage(compressBlocks: compress)
            XCTAssertEqual(try FormatDetector.detect(data: image), .squashfs)
            let reader = try ArchiveReader.open(data: image)
            XCTAssertEqual(reader.format, .squashfs)
            let byName = Dictionary(uniqueKeysWithValues: reader.entries.map { ($0.name, $0) })

            XCTAssertEqual(byName["hello.txt"]?.kind, .file)
            XCTAssertEqual(byName["hello.txt"]?.posixPermissions, 0o644)
            XCTAssertEqual(byName["hello.txt"]?.formatSpecific["uid"], "1000")
            XCTAssertEqual(byName["hello.txt"]?.formatSpecific["gid"], "100")
            XCTAssertEqual(try reader.read(XCTUnwrap(byName["hello.txt"])), hello)

            XCTAssertEqual(byName["link.txt"]?.kind, .symlink)
            XCTAssertEqual(byName["link.txt"]?.formatSpecific["linkPath"], "hello.txt")

            XCTAssertEqual(byName["sub/"]?.kind, .directory)
            XCTAssertEqual(byName["sub/big.bin"]?.kind, .file)
            XCTAssertEqual(byName["sub/big.bin"]?.posixPermissions, 0o755)
            XCTAssertEqual(try reader.read(XCTUnwrap(byName["sub/big.bin"])), big)

            let reopened = try reader.reopen()
            XCTAssertEqual(reopened.entries, reader.entries)
            XCTAssertEqual(try reopened.read(XCTUnwrap(byName["sub/big.bin"])), big)
        }
    }

    func testRejectsUnsupportedVersionAndTruncation() throws {
        let (image, _, _) = buildSquashFSImage(compressBlocks: true)

        var v3 = image
        v3[28] = 3 // versionMajor = 3
        XCTAssertThrowsError(try ArchiveReader.open(data: v3)) { error in
            guard case KaitoError.unsupportedMethod = error else { return XCTFail("Expected unsupportedMethod, got \(error)") }
        }

        let truncated = Data(image.prefix(image.count - 10))
        XCTAssertThrowsError(try ArchiveReader.open(data: truncated)) { error in
            guard case KaitoError.truncated = error else { return XCTFail("Expected truncated, got \(error)") }
        }
    }
}
