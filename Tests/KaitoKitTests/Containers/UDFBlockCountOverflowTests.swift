import Foundation
@testable import KaitoKit
import XCTest

/// UDF の block 番号（32 bit）と情報長（64 bit）の上端。宣言だけが大きい image は数十 KiB の記述子で作れるので、どの値でも
/// process を止めずに、読めるか `KaitoError` になることを確かめる。
final class UDFBlockCountOverflowTests: XCTestCase {
    private typealias Builder = UDFImageBuilder

    /// metadata file の extent は重なってもよいので、どれも物理 partition の同じ block から始める。
    private static let firstBlock: UInt32 = 100
    /// 30 bit の extent 長に収まる最大の block 数。
    private static let largestExtent: UInt32 = 524_287
    /// 合計が 2^32 − 1 block になる extent の並び。最後の block の番号は 2^32 − 2。
    private static let fullFile = [UInt32](repeating: largestExtent, count: 8_192) + [8_191]

    private static func sector(physical block: UInt32) -> UInt64 { UInt64(Builder.partitionStart) + UInt64(block) }

    private static func put<T: FixedWidthInteger>(_ bytes: inout [UInt8], _ offset: Int, _ value: T) {
        for index in 0..<MemoryLayout<T>.size { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
    }

    /// 3/7.2 の tag（先頭 16 byte）を付ける。
    private static func sealed(_ identifier: UInt16, at location: UInt32, _ body: [UInt8]) -> [UInt8] {
        var bytes = body
        put(&bytes, 0, identifier)
        put(&bytes, 10, UInt16(bytes.count - 16))
        put(&bytes, 12, location)
        put(&bytes, 8, UDFBytes.crc16(bytes[16...]))
        bytes[4] = 0
        bytes[4] = bytes[..<16].reduce(0, &+)
        return bytes
    }

    /// `entry` の metadata file の FE を、`extents` の block 数の extent を持つものに替える。FE に入りきらない descriptor は、
    /// `continuation` から並べた allocation extent descriptor（4/14.5）に続ける。
    private static func store(_ extents: [UInt32], entry: UInt32, continuation: UInt32, in sectors: inout [UInt64: [UInt8]]) throws {
        var identifier: UInt16 = 261, location = entry, next = continuation
        var header = Array(try XCTUnwrap(sectors[sector(physical: entry)]).prefix(176))
        var rest = extents[...]
        while true {
            let capacity = (2_048 - header.count) / 8
            let isLast = rest.count <= capacity
            var pairs = rest.prefix(isLast ? capacity : capacity - 1).map { (length: $0 * 2_048, block: firstBlock) }
            rest = rest.dropFirst(pairs.count)
            if !isLast { pairs.append((length: 3 << 30 | 2_048, block: next)) }
            var descriptors = [UInt8](repeating: 0, count: pairs.count * 8)
            for (index, pair) in pairs.enumerated() {
                put(&descriptors, index * 8, pair.length)
                put(&descriptors, index * 8 + 4, pair.block)
            }
            // FE でも allocation extent descriptor でも、descriptor 列の長さは header の最後の 4 byte。
            put(&header, header.count - 4, UInt32(descriptors.count))
            sectors[sector(physical: location)] = sealed(identifier, at: location, header + descriptors)
            if isLast { return }
            header = [UInt8](repeating: 0, count: 24)
            identifier = 258
            location = next
            next += 1
        }
    }

    /// 「body」という file を一つ持つ metadata partition の image。`main` と `mirror` は metadata file の extent の block 数。
    private static func metadataImage(main: [UInt32], mirror: [UInt32]) throws -> SparseSectorSource {
        let base = Builder(.metadata(runs: [(physical: firstBlock, blocks: largestExtent)], mirror: []), length: 600_000,
                           items: [.file("body", .inline(Array("body".utf8)))])
        var sectors = base.source.sectors
        try store(main, entry: 0, continuation: 2, in: &sectors)
        try store(mirror, entry: 1, continuation: 50, in: &sectors)
        // `fullFile` の最後の block にも、block 1 にある「body」の ICB を置く。
        let icb = try XCTUnwrap(sectors[sector(physical: firstBlock + 1)])
        sectors[sector(physical: firstBlock + 8_190)] = sealed(261, at: .max - 1, icb)
        return SparseSectorSource(length: base.source.length, sectors: sectors, patternStart: base.source.patternStart)
    }

    // MARK: - metadata file

    func testMetadataFileMayUseEveryBlockNumberBelowTheLast() throws {
        let source = try Self.metadataImage(main: Self.fullFile, mirror: [])
        let reader = try ArchiveReader.open(source: source)
        XCTAssertEqual(reader.entries.map(\.name), ["body"])
        XCTAssertEqual(try reader.read(reader.entries[0]), Data("body".utf8))

        let last = UInt32.max - 1
        let volume = try UDFVolume(source: source, limits: ReadLimits())
        let expected = Self.sector(physical: Self.firstBlock + 8_190)
        XCTAssertEqual(try volume.physicalSector(partition: 1, block: last), expected)
        XCTAssertEqual(try volume.physicalRanges(partition: 1, block: last, length: 2_048), [ByteRange(offset: expected * 2_048, length: 2_048)])
        let icb = UDFAllocation(length: 2_048, type: 0, block: last, partition: 1)
        XCTAssertEqual(try UDFFileSystem.directEntry(icb: icb, volume: volume).1, last)

        // 番号 2^32 − 1 は 32 bit に収まるが、metadata file の外。
        let outside = KaitoError.malformed("udf metadata block 4294967295 outside the metadata file")
        XCTAssertThrowsError(try volume.physicalSector(partition: 1, block: .max)) { XCTAssertEqual($0 as? KaitoError, outside) }
        for length in [2_049, 4_096, 8_192] as [UInt64] {
            XCTAssertThrowsError(try volume.physicalRanges(partition: 1, block: last, length: length), "\(length)") {
                XCTAssertEqual($0 as? KaitoError, outside, "\(length)")
            }
        }
        for blocks in [2, 3, 16] as [UInt32] {
            let icb = UDFAllocation(length: blocks * 2_048, type: 0, block: last, partition: 1)
            XCTAssertThrowsError(try UDFFileSystem.directEntry(icb: icb, volume: volume), "\(blocks)") {
                XCTAssertEqual($0 as? KaitoError, outside, "\(blocks)")
            }
        }
    }

    /// ちょうど 2^32 block、1 block だけ多い並び、越えた後も続く並び。
    func testMetadataFileReaching32BitsOfBlocksIsMalformed() throws {
        let full = Self.fullFile
        let lists: [[UInt32]] = [Array(full.dropLast()) + [8_192], full + [2], full + [Self.largestExtent, 1]]
        for extents in lists {
            let source = try Self.metadataImage(main: extents, mirror: [])
            XCTAssertThrowsError(try ArchiveReader.open(source: source)) {
                XCTAssertEqual($0 as? KaitoError, .malformed("udf metadata file block number overflow"))
            }
        }
    }

    func testMirrorReplacesAMetadataFileReaching32BitsOfBlocks() throws {
        let reader = try ArchiveReader.open(source: Self.metadataImage(main: Self.fullFile + [1], mirror: [Self.largestExtent]))
        XCTAssertEqual(reader.entries.map(\.name), ["body"])
        XCTAssertEqual(try reader.read(reader.entries[0]), Data("body".utf8))
    }

    func testMirrorReaching32BitsOfBlocksIsIgnored() throws {
        let source = try Self.metadataImage(main: [Self.largestExtent], mirror: Self.fullFile + [1])
        guard case .metadata(let runs, let mirror) = try UDFVolume(source: source, limits: ReadLimits()).partitions[1].kind else {
            return XCTFail("metadata partition expected")
        }
        XCTAssertEqual(runs.map(\.blocks), [Self.largestExtent])
        XCTAssertNil(mirror)
        XCTAssertEqual(try ArchiveReader.open(source: source).entries.map(\.name), ["body"])
    }

    // MARK: - block 番号

    /// 2^32 − 1 block の partition の、最後の四つの block（FSD、「body」の ICB、root directory の本文と ICB）に置いた木。
    func testTreeAtTheEndOfTheLargestPartition() throws {
        let layouts: [(name: String, partition: Builder.Partition)] = [
            ("physical", .physical), ("sparable", .sparable(packet: 32, table: [(original: 0xFFFF_FFE0, mapped: 9_000)])),
        ]
        for layout in layouts {
            let image = Builder(layout.partition, length: .max, firstTreeBlock: .max - 4, items: [.file("body", .inline(Array("body".utf8)))])
            let reader = try ArchiveReader.open(source: image.source)
            XCTAssertEqual(reader.entries.map(\.name), ["body"], layout.name)
            XCTAssertEqual(try reader.read(reader.entries[0]), Data("body".utf8), layout.name)

            let volume = try UDFVolume(source: image.source, limits: ReadLimits())
            func entry(blocks: UInt32) throws -> UDFFileEntry {
                let icb = UDFAllocation(length: blocks * 2_048, type: 0, block: .max - 1, partition: 0)
                return try UDFFileSystem.directEntry(icb: icb, volume: volume).0
            }
            XCTAssertEqual(try entry(blocks: 1).fileType, 4, layout.name)
            for blocks in [2, 3, 16] as [UInt32] {
                XCTAssertThrowsError(try entry(blocks: blocks), "\(layout.name) \(blocks)") {
                    XCTAssertEqual($0 as? KaitoError, .malformed("udf block 4294967295 outside partition 0"), "\(layout.name) \(blocks)")
                }
            }
        }
    }

    func testBlockNumberBeyond32BitsIsMalformed() throws {
        XCTAssertEqual(try UDFVolume.block(.max - 1, advancedBy: 1, label: "extent"), .max)
        XCTAssertEqual(try UDFVolume.block(0, advancedBy: 0xFFFF_FFFF, label: "extent"), .max)
        for (block, count) in [(.max, 1), (1, 0xFFFF_FFFF), (0, 1 << 32)] as [(UInt32, UInt64)] {
            XCTAssertThrowsError(try UDFVolume.block(block, advancedBy: count, label: "extent"), "\(block) \(count)") {
                XCTAssertEqual($0 as? KaitoError, .malformed("udf extent block number overflow"), "\(block) \(count)")
            }
        }
    }

    // MARK: - VAT

    private static let table = [UInt32](0..<40)

    /// VAT の表を ICB の中に持つ image の virtual partition を、metadata の上限を外して解析する。
    private static func inlineTable(informationLength: UInt64?) throws -> [UInt32] {
        let base = Builder(.virtual(table), length: 100, items: [])
        var body = [UInt8](repeating: 0, count: 152 + table.count * 4)
        put(&body, 0, UInt16(152))
        for (index, block) in table.enumerated() { put(&body, 152 + index * 4, block) }
        var sectors = base.source.sectors
        var entry = Array(try XCTUnwrap(sectors[sector(physical: 99)]).prefix(176))
        put(&entry, 34, UInt16(3))
        put(&entry, 56, informationLength ?? UInt64(body.count))
        put(&entry, 172, UInt32(body.count))
        sectors[sector(physical: 99)] = sealed(261, at: 99, entry + body)
        let source = SparseSectorSource(length: base.source.length, sectors: sectors, patternStart: base.source.patternStart)
        let volume = try UDFVolume(source: source, limits: ReadLimits(maxMetadataSize: .max, maxTotalMetadataSize: .max))
        guard case .virtual(let parsed, _) = volume.partitions[1].kind else { throw KaitoError.notFound("virtual partition") }
        return parsed
    }

    func testInlineVATIsReadUpToItsRecordedBytes() throws {
        for length in [nil, UInt64(Int.max)] {
            XCTAssertEqual(try Self.inlineTable(informationLength: length), Self.table, "\(String(describing: length))")
        }
    }

    func testInlineVATLengthBeyondIntIsRejected() throws {
        XCTAssertThrowsError(try Self.inlineTable(informationLength: UInt64(Int.max) + 1)) {
            XCTAssertEqual($0 as? KaitoError, .limitExceeded("value does not fit in Int"))
        }
    }
}
