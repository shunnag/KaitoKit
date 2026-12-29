import Foundation
@testable import KaitoKit
import XCTest

/// directory の ICB が宣言する extent と情報長。extent は重なってよく、allocation descriptor は 8 byte なので、小さい image でも
/// 数 GiB の directory を宣言できる。どの宣言でも、誤りの種類と優先順、予算の加算が変わらないことを確かめる。
final class UDFDirectoryTableBoundTests: XCTestCase {
    private typealias Builder = UDFImageBuilder
    private typealias Extent = UDFImageBuilder.Extent

    /// 「body」という file 一つの image で、FSD、「body」の ICB、root directory の本文の後に来る root directory の ICB。
    private static let rootICB: UInt32 = 3
    private static let blockSize: UInt32 = 2_048
    /// 4 block までの directory だけを読む上限。
    private static let fourBlocks = ReadLimits(maxMetadataSize: 8_192)

    private static func image(_ partition: Builder.Partition = .physical, length: UInt32 = 300) -> Builder {
        Builder(partition, length: length, items: [.file("body", .inline(Array("body".utf8)))])
    }

    private static func put<T: FixedWidthInteger>(_ bytes: inout [UInt8], _ offset: Int, _ value: T) {
        for index in 0..<MemoryLayout<T>.size { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
    }

    /// `image` の `icb` にある FE を、本文が `extents` で情報長が `length`（既定は extent の合計）のものに替える。`blocks` は
    /// 物理 partition の block の中身、`end` は image を切り詰める物理 partition の block。
    private static func declaring(_ extents: [Extent], length: UInt64? = nil, allocationType: UInt16 = 0, icb: UInt32 = rootICB,
                                  in image: Builder, blocks: [UInt32: [UInt8]] = [:], end: UInt32? = nil) throws -> SparseSectorSource {
        let volume = try UDFVolume(source: image.source, limits: ReadLimits())
        let sector = try volume.physicalSector(partition: Int(image.reference), block: icb)
        var sectors = image.source.sectors
        var entry = Array(try XCTUnwrap(sectors[sector]).prefix(176))
        for extent in extents {
            entry.appendLittleEndian(extent.length | UInt32(extent.type) << 30)
            entry.appendLittleEndian(extent.block)
        }
        put(&entry, 34, allocationType)
        put(&entry, 56, length ?? extents.reduce(0) { $0 + UInt64($1.length) })
        put(&entry, 172, UInt32(entry.count - 176))
        // 3/7.2 の tag の CRC と checksum を付け直す。
        put(&entry, 10, UInt16(entry.count - 16))
        put(&entry, 8, UDFBytes.crc16(entry[16...]))
        entry[4] = 0
        entry[4] = entry[..<16].reduce(0, &+)
        sectors[sector] = entry
        for (block, bytes) in blocks { sectors[UInt64(Builder.partitionStart + block)] = bytes }
        let sourceLength = end.map { UInt64(Builder.partitionStart + $0) * UInt64(blockSize) } ?? image.source.length
        return SparseSectorSource(length: sourceLength, sectors: sectors, patternStart: image.source.patternStart)
    }

    private func assertOpen(_ source: SparseSectorSource, limits: ReadLimits, throws expected: KaitoError, _ label: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try ArchiveReader.open(source: source, options: ReaderOptions(limits: limits)), label, file: file, line: line) {
            XCTAssertEqual($0 as? KaitoError, expected, label, file: file, line: line)
        }
    }

    // MARK: - 誤りの優先順

    /// 写像ごとの image と、100 block の `valid`、途中の block から写像の無い `invalid` とその誤り。
    private static func layouts() -> [(name: String, image: Builder, invalid: Extent, error: KaitoError)] {
        var table = [UInt32](0..<280)
        table[190] = 0xFFFF_FFFF
        return [
            ("physical", image(), Extent(block: 299, length: 4_096), .malformed("udf extent outside partition 0")),
            ("sparable", image(.sparable(packet: 16, table: [(original: 48, mapped: 1_340)])), Extent(block: 299, length: 4_096),
             .malformed("udf block 300 outside partition 0")),
            ("virtual", image(.virtual(table)), Extent(block: 189, length: 4_096), .malformed("udf virtual block 190 is unused")),
            ("metadata", image(.metadata(runs: [(physical: 10, blocks: 40), (physical: 100, blocks: 110)], mirror: [])),
             Extent(block: 149, length: 4_096), .malformed("udf metadata block 150 outside the metadata file")),
        ]
    }

    func testErrorsOfAnOversizeDirectoryKeepTheirOrder() throws {
        let hundred = 100 * Self.blockSize
        let valid = Extent(block: 10, length: hundred)
        let block = Extent(block: 10, length: Self.blockSize)
        let hole = Extent(length: hundred, type: 1), unallocated = Extent(length: hundred, type: 2)
        let short = KaitoError.malformed("udf allocation descriptors shorter than the information length")
        func size(_ length: UInt64) -> KaitoError { .limitExceeded("size \(length) exceeds limit 8192") }
        for (name, image, invalid, error) in Self.layouts() {
            let cases: [(name: String, extents: [Extent], length: UInt64?, error: KaitoError)] = [
                ("valid", [valid, hole, valid, unallocated], nil, size(4 * UInt64(hundred))),
                ("one byte over", [valid], 8_193, size(8_193)),
                ("invalid before the limit", [invalid, valid], nil, error),
                ("invalid at the limit", [block, block, block, invalid, valid], nil, error),
                ("invalid after the limit", [valid, invalid], nil, error),
                ("invalid far after the limit", [valid, hole, valid, unallocated, invalid], nil, error),
                ("invalid past the length", [valid, invalid], UInt64(hundred), size(UInt64(hundred))),
                ("short", [valid, hole], 2 * UInt64(hundred) + 1, short),
                ("short by far", [valid, hole], .max, short),
                ("short within the limit", [block], 2_049, short),
                ("nothing recorded", [], 1, short),
                ("invalid and short", [valid, invalid], .max, error),
            ]
            for (label, extents, length, expected) in cases {
                assertOpen(try Self.declaring(extents, length: length, in: image), limits: Self.fourBlocks, throws: expected, "\(name): \(label)")
            }
        }
    }

    func testAllocationTypesAreCheckedBeforeTheLength() throws {
        let extents = [Extent(block: 10, length: 100 * Self.blockSize)]
        let cases: [(type: UInt16, error: KaitoError)] = [
            (2, .unsupportedMethod("UDF extended allocation descriptors")), (4, .unsupportedMethod("UDF allocation descriptor type 4")),
            (3, .malformed("udf inline data shorter than the information length")),
        ]
        for (type, error) in cases {
            assertOpen(try Self.declaring(extents, allocationType: type, in: Self.image()), limits: Self.fourBlocks, throws: error, "\(type)")
        }
    }

    /// 情報長の上限は、extent が image の外にあることより先に分かる。
    func testLimitPrecedesTruncation() throws {
        let outside = Extent(block: 250, length: Self.blockSize)
        assertOpen(try Self.declaring([outside], in: Self.image(), end: 200), limits: Self.fourBlocks, throws: .truncated, "accepted length")
        let oversize = [outside, Extent(length: 100 * Self.blockSize, type: 1)]
        assertOpen(try Self.declaring(oversize, in: Self.image(), end: 200), limits: Self.fourBlocks,
                   throws: .limitExceeded("size 206848 exceeds limit 8192"), "oversize")
    }

    /// 情報長の上限を外しても、合算の上限と extent の検査は同じ誤りになる。
    func testLengthBeyondTheTotalLimit() throws {
        let hundred = 100 * Self.blockSize
        let limits = ReadLimits(maxMetadataSize: .max, maxTotalMetadataSize: 100_000)
        let valid = [Extent(block: 10, length: hundred)]
        // anchor、volume descriptor 三つ、FSD の block と ICB の 512 byte を読んだ後に、情報長を加える。
        assertOpen(try Self.declaring(valid, in: Self.image()), limits: limits,
                   throws: .limitExceeded("size \(5 * 2_048 + 512 + hundred) exceeds limit 100000"), "valid")
        assertOpen(try Self.declaring(valid + [Extent(block: 299, length: 4_096)], in: Self.image()), limits: limits,
                   throws: .malformed("udf extent outside partition 0"), "invalid")
        assertOpen(try Self.declaring(valid, length: .max, in: Self.image()), limits: ReadLimits(maxMetadataSize: .max, maxTotalMetadataSize: .max),
                   throws: .malformed("udf allocation descriptors shorter than the information length"), "short")
    }

    /// 一つの file が持つ resource fork の stream directory（block 2 と 3）も同じ検査を通る。
    func testStreamDirectoryKeepsTheSameErrors() throws {
        let image = Builder(length: 300, items: [.file("body", .inline(Array("body".utf8)), resourceFork: Array("fork".utf8))])
        XCTAssertEqual(try ArchiveReader.open(source: image.source).entries.map(\.name), ["body", "body/..namedfork/rsrc"])
        let valid = Extent(block: 10, length: 100 * Self.blockSize), invalid = Extent(block: 299, length: 4_096)
        assertOpen(try Self.declaring([valid], in: image), limits: Self.fourBlocks, throws: .limitExceeded("size 204800 exceeds limit 8192"), "valid")
        assertOpen(try Self.declaring([valid, invalid], in: image), limits: Self.fourBlocks,
                   throws: .malformed("udf extent outside partition 0"), "invalid")
    }

    // MARK: - 読める directory

    /// 上限ちょうどの directory。残りの三つの block は未記録なので一覧は変わらず、情報長だけが予算に加わる。
    func testLengthAtTheLimitIsListedAndCharged() throws {
        let extents = [Extent(block: 2, length: Self.blockSize), Extent(length: 3 * Self.blockSize, type: 1)]
        let tail = [Extent(block: 299, length: 4_096)]
        for (name, declared) in [("whole", extents), ("invalid extent past the length", extents + tail)] {
            let source = try Self.declaring(declared, length: 8_192, in: Self.image())
            func open(total: UInt64) throws -> [String] {
                let limits = ReadLimits(maxMetadataSize: 8_192, maxTotalMetadataSize: total)
                return try ArchiveReader.open(source: source, options: ReaderOptions(limits: limits)).entries.map(\.name)
            }
            XCTAssertEqual(try open(total: 20_015), ["body"], name)
            XCTAssertThrowsError(try open(total: 20_014), name) {
                XCTAssertEqual($0 as? KaitoError, .limitExceeded("size 20015 exceeds limit 20014"), name)
            }
        }
    }

    /// 55 個の file を持つ root directory。先頭の 45 個の FID がちょうど一つ目の block を埋める。本文は block 56 と 57、ICB は 58。
    private static func twoBlockDirectory() throws -> (image: Builder, names: [String], body: [UInt8]) {
        var names: [String] = []
        for index in 0..<55 { names.append(String(format: (38..<45).contains(index) ? "long-%02d" : "f%02d", index)) }
        let image = Builder(length: 300, items: names.map { .file($0, .inline([0x61])) })
        let blocks = try [56, 57].map { try XCTUnwrap(image.source.sectors[UInt64(Builder.partitionStart) + $0]) }
        XCTAssertEqual(blocks.map(\.count), [2_048, 440])
        return (image, names, blocks[0] + blocks[1])
    }

    func testUnrecordedExtentEndsTheDirectory() throws {
        let (image, names, _) = try Self.twoBlockDirectory()
        XCTAssertEqual(try ArchiveReader.open(source: image.source).entries.map(\.name), names)
        for type in [1, 2] as [UInt8] {
            let extents = [Extent(block: 56, length: 2_048), Extent(length: 2_048, type: type), Extent(block: 57, length: 440)]
            let reader = try ArchiveReader.open(source: Self.declaring(extents, icb: 58, in: image))
            XCTAssertEqual(reader.entries.map(\.name), Array(names.prefix(45)), "\(type)")
        }
    }

    /// 途中の extent が block の倍数で終わらない directory。FID の tag の位置は、本文の先頭からの block の順に extent の block を当てて調べる。
    func testExtentsShorterThanABlockKeepTheirFileIdentifiers() throws {
        let (image, names, body) = try Self.twoBlockDirectory()
        let extents = [Extent(block: 56, length: 1_000), Extent(block: 57, length: 1_048), Extent(block: 200, length: 440)]
        let blocks: [UInt32: [UInt8]] = [57: Array(body[1_000..<2_048]), 200: Array(body[2_048...])]
        let source = try Self.declaring(extents, icb: 58, in: image, blocks: blocks)
        XCTAssertEqual(try ArchiveReader.open(source: source).entries.map(\.name), names)
        // 二つ目の block の FID は、二つ目の extent の block 番号を持つものだけが正しい。
        let swapped = [extents[0], Extent(block: 201, length: 1_048), extents[2]]
        let moved = try Self.declaring(swapped, icb: 58, in: image, blocks: [200: Array(body[2_048...]), 201: Array(body[1_000..<2_048])])
        assertOpen(moved, limits: ReadLimits(), throws: .malformed("udf file identifier tag location"), "moved")
    }

    // MARK: - 表の大きさ

    /// root directory の FID の位置を調べる表。
    private static func table(_ source: SparseSectorSource, limits: ReadLimits = ReadLimits()) throws -> [UInt32] {
        let volume = try UDFVolume(source: source, limits: limits)
        let icb = UDFAllocation(length: blockSize, type: 0, block: rootICB, partition: 0)
        let (entry, block) = try UDFFileSystem.directEntry(icb: icb, volume: volume)
        return try UDFFileSystem.extents(of: entry, partition: 0, icbBlock: block, volume: volume, blockTable: true).blocks
    }

    /// 30 bit の長さに収まる最大の extent（524,287 block）を並べても、表は既定の上限の 16 MiB の directory が使う 8,192 block を越えない。
    func testTableDoesNotGrowWithTheDeclaredExtents() throws {
        let largest = 524_287 * Self.blockSize
        for type in [0, 1, 2] as [UInt8] {
            for count in [1, 2, 4] {
                let extents = [Extent](repeating: Extent(block: 100, length: largest, type: type), count: count)
                let source = try Self.declaring(extents, in: Self.image(length: 600_000))
                XCTAssertLessThanOrEqual(try Self.table(source).count, 8_192, "type \(type), \(count) extents")
                assertOpen(source, limits: ReadLimits(), throws: .limitExceeded("size \(UInt64(count) * UInt64(largest)) exceeds limit 16777216"),
                           "type \(type), \(count) extents")
            }
        }
    }

    func testTableHoldsTheBlocksOfTheLength() throws {
        let hundred = [Extent(block: 10, length: 100 * Self.blockSize)]
        let mixed = [Extent(block: 10, length: 2_048), Extent(length: 4_096, type: 1), Extent(block: 20, length: 1)]
        let bytes = (0..<200).map { Extent(block: 10 + $0, length: 1) }
        let unlimited = ReadLimits(maxMetadataSize: .max, maxTotalMetadataSize: .max)
        let total = ReadLimits(maxMetadataSize: .max, maxTotalMetadataSize: 100_000)
        let cases: [(name: String, extents: [Extent], length: UInt64?, limits: ReadLimits, table: [UInt32])] = [
            ("empty", [], nil, Self.fourBlocks, []),
            ("recorded and unrecorded", mixed, nil, Self.fourBlocks, [10, .max, .max, 20]),
            ("part of an extent", hundred, 2_049, Self.fourBlocks, [10, 11]),
            ("extents of one byte", bytes, nil, Self.fourBlocks, [10]),
            ("at the limit", hundred, 8_192, Self.fourBlocks, [10, 11, 12, 13]),
            ("over the limit", hundred, 8_193, Self.fourBlocks, []),
            ("no limit", hundred, nil, unlimited, [UInt32](10..<110)),
            ("over the total limit", hundred, nil, total, []),
        ]
        for (name, extents, length, limits, table) in cases {
            XCTAssertEqual(try Self.table(Self.declaring(extents, length: length, in: Self.image()), limits: limits), table, name)
        }
    }

    // MARK: - extent の数

    /// 100 から 119 までの block が一つずつ離れ、120 が未使用の VAT。
    private static let scattered: [UInt32] = {
        var table = [UInt32](0..<280)
        table[100..<120].reverse()
        table[120] = 0xFFFF_FFFF
        return table
    }()

    /// 範囲の数の上限は、同じ extent の写像の誤りより後、次の extent と情報長の上限より先に調べる。
    func testRangeCountKeepsItsPlaceAmongTheErrors() throws {
        let limits = ReadLimits(maxMetadataSize: 8_192, maxMetadataRecordCount: 8)
        let unused = KaitoError.malformed("udf virtual block 120 is unused"), count = KaitoError.limitExceeded("udf extent count")
        func pieces(_ blocks: UInt32) -> Extent { Extent(block: 100, length: blocks * Self.blockSize) }
        let one = Extent(block: 10, length: Self.blockSize), last = Extent(block: 119, length: 2 * Self.blockSize)
        let cases: [(name: String, extents: [Extent], error: KaitoError)] = [
            ("at the limit", [pieces(8)], .limitExceeded("size 16384 exceeds limit 8192")),
            ("over the limit", [pieces(9)], count),
            ("over the limit in the second extent", [one, pieces(8)], count),
            ("far over the limit", [pieces(20)], count),
            ("unused block in the same extent", [pieces(21)], unused),
            ("unused block in the next extent", [pieces(9), last], count),
            ("unused block after the limit was reached", [pieces(8), last], unused),
        ]
        for (name, extents, error) in cases {
            assertOpen(try Self.declaring(extents, in: Self.image(.virtual(Self.scattered))), limits: limits, throws: error, "directory: \(name)")
        }
        // 本文を読まない file では、情報長の上限は maxEntrySize になる。
        for (name, extents, error) in cases.dropFirst() {
            let image = Builder(.virtual(Self.scattered), length: 300, items: [.file("body", .extents(extents))])
            assertOpen(image.source, limits: limits, throws: error, "file: \(name)")
        }
    }

    /// 上限を越えた範囲は一つだけ残るが、その後の block の写像も調べる。
    func testRangesBeyondTheLimitAreCheckedButNotKept() throws {
        let volume = try UDFVolume(source: Self.image(.virtual(Self.scattered)).source, limits: ReadLimits())
        func ranges(_ blocks: UInt64, limit: Int) throws -> [ByteRange] {
            try volume.physicalRanges(partition: 1, block: 100, length: blocks * UInt64(Self.blockSize), limit: limit)
        }
        let all = try volume.physicalRanges(partition: 1, block: 100, length: 20 * UInt64(Self.blockSize))
        XCTAssertEqual(all.count, 20)
        for (limit, count) in [(0, 1), (1, 2), (18, 19), (19, 20), (20, 20), (.max, 20)] as [(Int, Int)] {
            XCTAssertEqual(try ranges(20, limit: limit), Array(all.prefix(count)), "\(limit)")
            XCTAssertThrowsError(try ranges(21, limit: limit), "\(limit)") {
                XCTAssertEqual($0 as? KaitoError, .malformed("udf virtual block 120 is unused"), "\(limit)")
            }
        }
    }
}
