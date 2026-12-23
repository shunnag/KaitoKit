import CryptoKit
import Foundation
@testable import KaitoKit
import XCTest

/// UDF（ECMA-167 / OSTA UDF 1.02〜2.60）。fixture は macOS の hdiutil / newfs_udf が書いた 4 画像
/// （Tests/Fixtures/udf、generate.py）。内容の真値は生成時の原本と、macOS の UDF driver で mount した
/// 結果（generate.py の README 参照）。
final class UDFReaderTests: XCTestCase {
    private struct Expected {
        let kind: EntryKind
        let size: UInt64
        let sha: String?
        let link: String?
        let permissions: UInt16
    }

    private static let sha256Empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    private static let payload: [String: Expected] = [
        "readme.txt": Expected(kind: .file, size: 2_880, sha: "efe110a6cc29d1711091a93ff160466004e53f7a835209094e1131983276f25e", link: nil, permissions: 0o644),
        "forked.txt": Expected(kind: .file, size: 10, sha: "f080b24373c7b6f0bc3c0f894907f6cb643a305a7b5f8975282922d7b50b56df", link: nil, permissions: 0o644),
        "日本語 名前.txt": Expected(kind: .file, size: 8, sha: "8f25aabe30a0e7bd7cb4b72d9d0873db4d63ba0f279b6d1f4335783ee9d7b710", link: nil, permissions: 0o644),
        "link-to-readme": Expected(kind: .symlink, size: 0, sha: nil, link: "readme.txt", permissions: 0o755),
        "sub": Expected(kind: .directory, size: 0, sha: nil, link: nil, permissions: 0o755),
        "sub/small.bin": Expected(kind: .file, size: 2_304, sha: "a8b2beedb2cb53792d92eb492452bf399e8ba7fa5659c1c916b0ec7410e06cc5", link: nil, permissions: 0o755),
        "sub/link-up": Expected(kind: .symlink, size: 0, sha: nil, link: "sub/deeper/one.txt", permissions: 0o755),
        "sub/deeper": Expected(kind: .directory, size: 0, sha: nil, link: nil, permissions: 0o755),
        "sub/deeper/empty": Expected(kind: .file, size: 0, sha: sha256Empty, link: nil, permissions: 0o644),
        "sub/deeper/one.txt": Expected(kind: .file, size: 1, sha: "6b86b273ff34fce19d6b804eff5a3f5747ada4eaa22f1d49c01e52ddb7875b4b", link: nil, permissions: 0o644),
    ]
    private static let resourceFork = (size: UInt64(28), sha: "ee2effa8ee0e11ba24cdf1ddeff8c7ac514c4e917598fdcd2efb9020e488ad12")

    /// (fixture 名, 検出される形式, UDF revision, block size, resource fork stream を持つか)
    private static let fixtures: [(name: String, format: ArchiveFormat, revision: String, blockSize: Int, forks: Bool)] = [
        ("hybrid102.iso", .iso, "1.02", 2_048, false),
        ("pure150.iso", .udf, "1.50", 2_048, false),
        ("udf201-512.img", .udf, "2.01", 512, true),
        ("udf260-meta.img", .udf, "2.60", 2_048, true),
        // pure150.iso から合成した packet 書き込み媒体の構造（macOS の UDF driver で mount して原本と一致）。
        ("sparable150-relocated.iso", .udf, "1.50", 2_048, false),
        ("vat150.iso", .udf, "1.50", 2_048, false),
        ("vat2x.iso", .udf, "1.50", 2_048, false),
        // readme.txt の ICB が 2 block（DE + terminal entry、macOS も読む）と、strategy 4096 の連鎖
        // （古い DE + IE → 新しい DE + TE。macOS の driver は strategy 4096 を拒むため仕様からの実装を固定するだけ）。
        ("icb-two-entries.iso", .udf, "1.50", 2_048, false),
        ("icb-chain-4096.iso", .udf, "1.50", 2_048, false),
    ]

    private static func fixture(_ name: String) throws -> Data { try TestFixtures.gzipBase64("udf/\(name)") }


    private func read(_ stream: EntryStream, chunk: Int) throws -> Data {
        var output = Data(), buffer = [UInt8](repeating: 0, count: chunk)
        while stream.remaining > 0 {
            let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
            guard count > 0 else { throw KaitoError.truncated }
            output.append(contentsOf: buffer.prefix(count))
        }
        return output
    }

    /// tag の checksum と CRC を作り直す（3/7.2）。破壊テストで 1 field だけ変えるために使う。
    private static func reseal(_ image: inout Data, descriptorOffset: Int) {
        let crcLength = Int(image[descriptorOffset + 10]) | Int(image[descriptorOffset + 11]) << 8
        let body = Array(image[(descriptorOffset + 16)..<(descriptorOffset + 16 + crcLength)])
        let crc = UDFBytes.crc16(body[...])
        image[descriptorOffset + 8] = UInt8(crc & 0xFF)
        image[descriptorOffset + 9] = UInt8(crc >> 8)
        var sum: UInt8 = 0
        for index in 0..<16 where index != 4 { sum &+= image[descriptorOffset + index] }
        image[descriptorOffset + 4] = sum
    }

    // MARK: - fixtures

    func testFixturesListTheSameTreeAcrossRevisionsAndBlockSizes() throws {
        for item in Self.fixtures {
            let image = try Self.fixture(item.name)
            XCTAssertEqual(try FormatDetector.detect(data: image), item.format, item.name)
            let reader = try ArchiveReader.open(data: image)
            XCTAssertEqual(reader.format, item.format, item.name)
            XCTAssertEqual(reader.nameEncoding, .utf8, item.name)
            var names = Set(Self.payload.keys)
            if item.forks { names.insert("forked.txt/..namedfork/rsrc") }
            XCTAssertEqual(Set(reader.entries.map(\.name)), names, item.name)
            // 親 directory は子より前に並ぶ（先行順）。
            XCTAssertLessThan(try XCTUnwrap(reader.entries.firstIndex { $0.name == "sub" }),
                              try XCTUnwrap(reader.entries.firstIndex { $0.name == "sub/small.bin" }), item.name)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            for entry in reader.entries {
                let label = "\(item.name) \(entry.name)"
                XCTAssertEqual(entry.formatSpecific["fileSystem"], "udf", label)
                XCTAssertEqual(entry.formatSpecific["nameSource"], "udf", label)
                XCTAssertEqual(entry.formatSpecific["udfRevision"], item.revision, label)
                XCTAssertEqual(entry.methodDescription, "UDF (stored)", label)
                XCTAssertEqual(entry.solidGroup, -1, label)
                XCTAssertFalse(entry.isEncrypted, label)
                // 生成時刻（2026-09-21 15:06 JST）が時間帯付きで UTC に写る。
                let components = calendar.dateComponents([.year, .month, .day, .hour], from: try XCTUnwrap(entry.modificationDate, label))
                XCTAssertEqual([components.year, components.month, components.day, components.hour], [2026, 9, 21, 6], label)
                if entry.name == "forked.txt/..namedfork/rsrc" {
                    XCTAssertEqual(entry.kind, .file, label)
                    XCTAssertEqual(entry.uncompressedSize, Self.resourceFork.size, label)
                    XCTAssertEqual(entry.formatSpecific["fork"], "resource", label)
                    XCTAssertEqual(try reader.read(entry).sha256Hex, Self.resourceFork.sha, label)
                    continue
                }
                let expected = try XCTUnwrap(Self.payload[entry.name], label)
                XCTAssertEqual(entry.kind, expected.kind, label)
                XCTAssertEqual(entry.uncompressedSize, expected.size, label)
                XCTAssertEqual(entry.compressedSize, expected.size, label)
                XCTAssertEqual(entry.posixPermissions, expected.permissions, label)
                XCTAssertEqual(entry.formatSpecific["uid"], "501", label)
                XCTAssertEqual(entry.formatSpecific["gid"], "20", label)
                XCTAssertEqual(entry.formatSpecific["linkPath"], expected.link, label)
                // hdiutil の UDF 1.02 / 1.50 は symlink 本文に生の path を書き、2.x は path component 列を書く。
                if expected.kind == .symlink {
                    XCTAssertEqual(entry.formatSpecific["linkTargetStoredAsData"], item.revision.hasPrefix("1.") ? "true" : nil, label)
                }
                if expected.kind == .file {
                    XCTAssertEqual(entry.formatSpecific["namedStreams"], item.forks && entry.name == "forked.txt" ? "1" : nil, label)
                    XCTAssertEqual(try reader.read(entry).sha256Hex, expected.sha, label)
                    XCTAssertEqual(try read(reader.stream(entry), chunk: 1).sha256Hex, expected.sha, "\(label) chunk 1")
                    XCTAssertEqual(try read(reader.stream(entry), chunk: 700).sha256Hex, expected.sha, "\(label) chunk 700")
                } else {
                    XCTAssertEqual(try reader.read(entry), Data(), label)
                }
            }
            let reopened = try reader.reopen()
            XCTAssertEqual(reopened.entries, reader.entries, item.name)
            XCTAssertEqual(try reopened.read(try XCTUnwrap(reopened.entries.first { $0.name == "readme.txt" })).sha256Hex,
                           Self.payload["readme.txt"]!.sha, item.name)
        }
    }

    func testHybridPrefersTheUDFTreeAndFallsBackToISO9660WhenItIsDamaged() throws {
        let original = try Self.fixture("hybrid102.iso")
        XCTAssertEqual(try ArchiveReader.open(data: original).entries.first?.formatSpecific["nameSource"], "udf")
        XCTAssertEqual(try FormatDetector.detect(data: original), .iso)

        // FSD の tag checksum を壊す: UDF の木は読めないので Rock Ridge / Joliet の木へ戻る。
        let volume = try UDFVolume(source: DataByteSource(original), limits: ReadLimits())
        let fsdOffset = Int(try volume.physicalSector(partition: Int(volume.fileSetLocation.partition!), block: volume.fileSetLocation.block)) * volume.blockSize
        var damaged = original
        damaged[fsdOffset + 4] ^= 0xFF
        let fallback = try ArchiveReader.open(data: damaged)
        XCTAssertEqual(fallback.format, .iso)
        XCTAssertNotEqual(fallback.entries.first?.formatSpecific["nameSource"], "udf")
        XCTAssertTrue(["rockRidge", "joliet"].contains(fallback.entries.first?.formatSpecific["nameSource"] ?? ""))
        XCTAssertEqual(try fallback.read(try XCTUnwrap(fallback.entries.first { $0.name == "readme.txt" })).sha256Hex, Self.payload["readme.txt"]!.sha)
        // UDF 専用 image の同じ破損は malformed。
        let pure = try Self.fixture("pure150.iso")
        let pureVolume = try UDFVolume(source: DataByteSource(pure), limits: ReadLimits())
        let pureFSD = Int(try pureVolume.physicalSector(partition: 0, block: pureVolume.fileSetLocation.block)) * pureVolume.blockSize
        var pureDamaged = pure
        pureDamaged[pureFSD + 4] ^= 0xFF
        XCTAssertThrowsError(try ArchiveReader.open(data: pureDamaged)) {
            guard case .malformed(let reason) = $0 as? KaitoError, reason.contains("file set descriptor") else {
                return XCTFail("Unexpected error: \($0)")
            }
        }
        // 上限超過は UDF 側で起きても ISO の木に戻さず、そのまま伝える。
        XCTAssertThrowsError(try ArchiveReader.open(data: original, options: ReaderOptions(limits: ReadLimits(maxEntryCount: 3)))) {
            guard case .limitExceeded = $0 as? KaitoError else { return XCTFail("Unexpected error: \($0)") }
        }
    }

    func testStructuralDamageIsRejectedWithTypedErrors() throws {
        let image = try Self.fixture("pure150.iso")
        let blockSize = 2_048
        let sectors = image.count / blockSize
        // anchor 3 箇所を消すと volume が見つからない。
        var noAnchor = image
        for lba in [256, sectors - 1, sectors - 257] { noAnchor[(lba * blockSize)..<(lba * blockSize + 16)] = Data(count: 16) }
        XCTAssertThrowsError(try ArchiveReader.open(data: noAnchor)) {
            guard case .malformed(let reason) = $0 as? KaitoError, reason.contains("anchor") else { return XCTFail("Unexpected error: \($0)") }
        }
        // anchor が 1 つ残れば開ける（3/8.4.2.1 は 2 つ以上を要求するが、読み取りは残りで足りる）。
        var oneAnchor = image
        for lba in [256, sectors - 1] { oneAnchor[(lba * blockSize)..<(lba * blockSize + 16)] = Data(count: 16) }
        XCTAssertEqual(try ArchiveReader.open(data: oneAnchor).entries.count, 10)

        // LVD の logical block size を書き換えると anchor の block size と食い違う。main VDS だけ壊すと
        // reserve VDS（3/8.4.2.2）で開けるので、両方の LVD を書き換える。
        let volume = try UDFVolume(source: DataByteSource(image), limits: ReadLimits())
        let anchor = Array(image[(256 * blockSize)..<(256 * blockSize + 32)])
        var lvdOffsets: [Int] = []
        for location in [Int(UDFBytes.u32(anchor, 20)), Int(UDFBytes.u32(anchor, 28))] {
            for index in 0..<16 {
                let offset = (location + index) * blockSize
                if UDFBytes.u16(Array(image[offset..<(offset + 2)]), 0) == 6 { lvdOffsets.append(offset); break }
            }
        }
        XCTAssertEqual(lvdOffsets.count, 2)
        var mainOnly = image
        mainOnly[lvdOffsets[0] + 212] = 0; mainOnly[lvdOffsets[0] + 213] = 0x04 // 1024
        Self.reseal(&mainOnly, descriptorOffset: lvdOffsets[0])
        XCTAssertEqual(try ArchiveReader.open(data: mainOnly).entries.count, 10, "reserve VDS takes over")
        var badBlockSize = mainOnly
        badBlockSize[lvdOffsets[1] + 212] = 0; badBlockSize[lvdOffsets[1] + 213] = 0x04
        Self.reseal(&badBlockSize, descriptorOffset: lvdOffsets[1])
        XCTAssertThrowsError(try ArchiveReader.open(data: badBlockSize)) {
            guard case .malformed(let reason) = $0 as? KaitoError, reason.contains("block size") else { return XCTFail("Unexpected error: \($0)") }
        }
        // CRC だけ壊す（checksum は合わせる）。
        var badCRC = image
        for lvd in lvdOffsets {
            badCRC[lvd + 84] ^= 0x01
            var sum: UInt8 = 0
            for index in 0..<16 where index != 4 { sum &+= badCRC[lvd + index] }
            badCRC[lvd + 4] = sum
        }
        XCTAssertThrowsError(try ArchiveReader.open(data: badCRC)) {
            guard case .malformed(let reason) = $0 as? KaitoError, reason.contains("CRC") else { return XCTFail("Unexpected error: \($0)") }
        }

        // root directory の FID を壊す。
        let fsdOffset = Int(try volume.physicalSector(partition: 0, block: volume.fileSetLocation.block)) * blockSize
        let rootICB = UDFAllocation.long(Array(image[fsdOffset..<(fsdOffset + 512)]), 400)
        let rootOffset = Int(try volume.physicalSector(partition: 0, block: rootICB.block)) * blockSize
        let rootEntry = Array(image[rootOffset..<(rootOffset + blockSize)])
        let firstAD = UDFAllocation.short(rootEntry, 176 + Int(UDFBytes.u32(rootEntry, 168)))
        let directoryOffset = Int(try volume.physicalSector(partition: 0, block: firstAD.block)) * blockSize
        var badFID = image
        badFID[directoryOffset + 40 + 18] ^= 0x40 // 2 つ目の FID の characteristics: 予約 bit
        XCTAssertThrowsError(try ArchiveReader.open(data: badFID)) {
            guard case .malformed(let reason) = $0 as? KaitoError, reason.contains("file identifier") else { return XCTFail("Unexpected error: \($0)") }
        }
        // 同じ場所を存在 bit（hidden）に変えて tag を作り直すと、hidden として公開される。
        var hidden = image
        hidden[directoryOffset + 40 + 18] |= 0x01
        Self.reseal(&hidden, descriptorOffset: directoryOffset + 40)
        let hiddenReader = try ArchiveReader.open(data: hidden)
        XCTAssertEqual(hiddenReader.entries.filter { $0.formatSpecific["hidden"] == "true" }.count, 1)

        // partition の最後の block（この fixture では sub/deeper/one.txt の本文）を落とすと、open は
        // 通り（anchor 256 と全 ICB は残る）、その file の読み取りだけが truncated になる。
        let partition = volume.partitions[0]
        let cut = Data(image.prefix(Int(partition.start + partition.length - 1) * blockSize))
        let cutReader = try ArchiveReader.open(data: cut)
        XCTAssertEqual(cutReader.entries.count, 10)
        var truncated: [String] = []
        for entry in cutReader.entries where entry.kind == .file {
            do { _ = try cutReader.read(entry) } catch KaitoError.truncated { truncated.append(entry.name) }
        }
        XCTAssertEqual(truncated, ["sub/deeper/one.txt"])
    }

    func testMetadataPartitionFallsBackToTheMirrorFile() throws {
        let image = try Self.fixture("udf260-meta.img")
        let volume = try UDFVolume(source: DataByteSource(image), limits: ReadLimits())
        XCTAssertEqual(volume.partitions.count, 2)
        guard case .metadata(let runs, let mirror) = volume.partitions[1].kind else { return XCTFail("metadata partition expected") }
        XCTAssertFalse(runs.isEmpty)
        XCTAssertNotNil(mirror)
        // metadata file の FE を壊すと mirror file から同じ写像を得る。
        let anchor = Array(image[(256 * 2_048)..<(256 * 2_048 + 32)])
        let mainLocation = Int(UDFBytes.u32(anchor, 20))
        var lvdOffset = 0
        for index in 0..<16 where UDFBytes.u16(Array(image[((mainLocation + index) * 2_048)..<((mainLocation + index) * 2_048 + 2)]), 0) == 6 {
            lvdOffset = (mainLocation + index) * 2_048
        }
        let lvd = Array(image[lvdOffset..<(lvdOffset + 2_048)])
        var mapOffset = 440
        if lvd[mapOffset] == 1 { mapOffset += 6 }
        XCTAssertEqual(lvd[mapOffset], 2)
        let metadataFileBlock = UDFBytes.u32(lvd, mapOffset + 40)
        let mirrorBlock = UDFBytes.u32(lvd, mapOffset + 44)
        var damaged = image
        damaged[Int(volume.partitions[0].start + metadataFileBlock) * 2_048 + 4] ^= 0xFF
        let reader = try ArchiveReader.open(data: damaged)
        XCTAssertEqual(reader.entries.count, 11)
        XCTAssertEqual(try reader.read(try XCTUnwrap(reader.entries.first { $0.name == "readme.txt" })).sha256Hex, Self.payload["readme.txt"]!.sha)
        // 両方壊れると開けない。
        damaged[Int(volume.partitions[0].start + mirrorBlock) * 2_048 + 4] ^= 0xFF
        XCTAssertThrowsError(try ArchiveReader.open(data: damaged)) {
            guard case .malformed = $0 as? KaitoError else { return XCTFail("Unexpected error: \($0)") }
        }
    }

    func testSparableAndVirtualPartitionsRequireTheirTables() throws {
        // sparing table の tag を壊すと開けない（再配置された packet は表なしでは読めない）。
        let sparable = try Self.fixture("sparable150-relocated.iso")
        let volume = try UDFVolume(source: DataByteSource(sparable), limits: ReadLimits())
        guard case .sparable(let packetLength, let table) = volume.partitions[0].kind else { return XCTFail("sparable partition expected") }
        XCTAssertEqual(packetLength, 32)
        XCTAssertEqual(table.map(\.original), [0])
        XCTAssertEqual(try volume.physicalSector(partition: 0, block: 5), UInt64(table[0].mapped) + 5)
        // partition は 28 block で packet 0（32 block）に収まるので全 block が再配置先に写る。
        XCTAssertEqual(try volume.physicalSector(partition: 0, block: 27), UInt64(table[0].mapped) + 27)
        var noTable = sparable
        noTable[310 * 2_048 + 4] ^= 0xFF
        XCTAssertThrowsError(try ArchiveReader.open(data: noTable)) {
            guard case .malformed(let reason) = $0 as? KaitoError, reason.contains("sparing table") else { return XCTFail("Unexpected error: \($0)") }
        }

        for name in ["vat150.iso", "vat2x.iso"] {
            let image = try Self.fixture(name)
            let vatVolume = try UDFVolume(source: DataByteSource(image), limits: ReadLimits())
            XCTAssertEqual(vatVolume.partitions.count, 2, name)
            guard case .virtual(let entries, let physical) = vatVolume.partitions[1].kind else { return XCTFail("virtual partition expected") }
            XCTAssertEqual(physical, 0, name)
            XCTAssertEqual(entries.count, 28, name)
            XCTAssertEqual(entries[1], 2, name)
            // VAT ICB（最終 sector）を消すと virtual partition を解決できない。
            var noVAT = image
            let last = (noVAT.count / 2_048 - 1) * 2_048
            noVAT[last..<(last + 16)] = Data(count: 16)
            XCTAssertThrowsError(try ArchiveReader.open(data: noVAT), name) {
                guard case .malformed(let reason) = $0 as? KaitoError, reason.contains("VAT") else { return XCTFail("Unexpected error: \($0)") }
            }
            // root directory の本文が指す virtual block 3 を未使用にすると malformed。
            var unused = image
            let entryOffset = last + 176 + (name == "vat2x.iso" ? 152 : 0) + 3 * 4
            unused[entryOffset..<(entryOffset + 4)] = Data([0xFF, 0xFF, 0xFF, 0xFF])
            Self.reseal(&unused, descriptorOffset: last)
            XCTAssertThrowsError(try ArchiveReader.open(data: unused), name) {
                guard case .malformed(let reason) = $0 as? KaitoError, reason.contains("unused") else { return XCTFail("Unexpected error: \($0)") }
            }
        }
    }

    func testLimitsApply() throws {
        let image = try Self.fixture("udf201-512.img")
        XCTAssertThrowsError(try ArchiveReader.open(data: image, options: ReaderOptions(limits: ReadLimits(maxEntrySize: 2_000)))) {
            guard case .limitExceeded = $0 as? KaitoError else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertThrowsError(try ArchiveReader.open(data: image, options: ReaderOptions(limits: ReadLimits(maxEntryCount: 5)))) {
            guard case .limitExceeded = $0 as? KaitoError else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertThrowsError(try ArchiveReader.open(data: image, options: ReaderOptions(limits: ReadLimits(maxPathComponentCount: 2)))) {
            guard case .limitExceeded = $0 as? KaitoError else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertThrowsError(try ArchiveReader.open(data: image, options: ReaderOptions(limits: ReadLimits(maxTotalMetadataSize: 4_096)))) {
            guard case .limitExceeded = $0 as? KaitoError else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(try ArchiveReader.open(data: image, options: ReaderOptions(limits: ReadLimits(maxPathComponentCount: 4))).entries.count, 11)
    }

    // MARK: - structures

    func testBasicTypes() {
        // 3/7.2.6 の例: 70 6A 77 → 3299。
        XCTAssertEqual(UDFBytes.crc16([0x70, 0x6A, 0x77][...]), 0x3299)
        XCTAssertEqual(UDFBytes.compressedUnicode([8, 0x61, 0xE9][...]), "aé")
        XCTAssertEqual(UDFBytes.compressedUnicode([16, 0x65, 0xE5, 0x30, 0x42][...]), "日あ")
        XCTAssertEqual(UDFBytes.compressedUnicode([254, 0x61][...]), "")
        XCTAssertNil(UDFBytes.compressedUnicode([9, 0x61][...]))
        XCTAssertNil(UDFBytes.compressedUnicode([16, 0x61][...]))
        var dstring = [UInt8](repeating: 0, count: 32)
        dstring[0] = 8; dstring[1] = 0x41; dstring[2] = 0x42; dstring[31] = 3
        XCTAssertEqual(UDFBytes.dstring(dstring, 0, length: 32), "AB")
        XCTAssertEqual(UDFBytes.dstring([UInt8](repeating: 0, count: 32), 0, length: 32), "")
        dstring[31] = 32
        XCTAssertNil(UDFBytes.dstring(dstring, 0, length: 32))

        // 1/7.3 timestamp: 2026-09-21 15:06:37 JST（type 1、+540 分）→ 06:06:37 UTC。
        var stamp = [UInt8](repeating: 0, count: 12)
        let zone: UInt16 = 0x1000 | 540
        stamp[0] = UInt8(zone & 0xFF); stamp[1] = UInt8(zone >> 8)
        stamp[2] = UInt8(2026 & 0xFF); stamp[3] = UInt8(2026 >> 8)
        stamp[4] = 9; stamp[5] = 21; stamp[6] = 15; stamp[7] = 6; stamp[8] = 37; stamp[9] = 50
        XCTAssertEqual(UDFBytes.timestamp(stamp, 0)?.timeIntervalSince1970, 1_789_970_797.5)
        // -2047 は時間帯不明: UTC 扱い。
        let unknown: UInt16 = 0x1000 | (UInt16(bitPattern: -2047) & 0x0FFF)
        stamp[0] = UInt8(unknown & 0xFF); stamp[1] = UInt8(unknown >> 8); stamp[9] = 0
        XCTAssertEqual(UDFBytes.timestamp(stamp, 0)?.timeIntervalSince1970, 1_789_970_797.5 + 540 * 60 - 0.5)
        stamp[4] = 13
        XCTAssertNil(UDFBytes.timestamp(stamp, 0))
        XCTAssertNil(UDFBytes.timestamp([UInt8](repeating: 0, count: 12), 0))
    }

    func testExtentDecompressorReturnsRecordedZeroAndInlineRunsInOrder() throws {
        let backing = DataByteSource(Data([UInt8](0..<64)))
        let extents: [ByteRunDecompressor.Segment] = [
            .range(ByteRange(offset: 10, length: 5)),
            .zero(3),
            .inline([0xAA, 0xBB]),
            .zero(0),
            .range(ByteRange(offset: 0, length: 2)),
        ]
        let expected = Data([10, 11, 12, 13, 14, 0, 0, 0, 0xAA, 0xBB, 0, 1])
        for chunk in [1, 2, 7, 64] {
            let stream = try EntryStream(decompressor: ByteRunDecompressor(source: backing, segments: extents),
                                         length: 12, expectedCRC32: nil, entryIndex: 0, limits: ReadLimits())
            XCTAssertEqual(try read(stream, chunk: chunk), expected, "chunk \(chunk)")
        }
    }

    // MARK: - extent の写像

    /// 1 block ずつ写像して並びを伸ばす算法（区間ごとに求める前の `UDFVolume.physicalSector` と `physicalRanges` の写し）。
    private struct PerBlockResolver {
        let partitions: [UDFPartition]
        let blockSize: UInt64 = 2_048

        func sector(partition reference: Int, block: UInt32) throws -> UInt64 {
            guard partitions.indices.contains(reference) else { throw KaitoError.malformed("udf partition reference \(reference)") }
            let partition = partitions[reference]
            switch partition.kind {
            case .physical:
                guard block < partition.length else { throw KaitoError.malformed("udf block \(block) outside partition \(reference)") }
                return UInt64(partition.start) + UInt64(block)
            case .metadata(let runs, let mirror):
                if let run = runs.first(where: { block >= $0.metadataBlock && block - $0.metadataBlock < $0.blocks }) {
                    return UInt64(partition.start) + UInt64(run.physicalBlock) + UInt64(block - run.metadataBlock)
                }
                if let mirror, let run = mirror.first(where: { block >= $0.metadataBlock && block - $0.metadataBlock < $0.blocks }) {
                    return UInt64(partition.start) + UInt64(run.physicalBlock) + UInt64(block - run.metadataBlock)
                }
                throw KaitoError.malformed("udf metadata block \(block) outside the metadata file")
            case .sparable(let packetLength, let table):
                guard block < partition.length else { throw KaitoError.malformed("udf block \(block) outside partition \(reference)") }
                let packet = block - block % packetLength
                if let entry = table.first(where: { $0.original == packet }) {
                    return UInt64(entry.mapped) + UInt64(block - packet)
                }
                return UInt64(partition.start) + UInt64(block)
            case .virtual(let table, let physical):
                guard Int(block) < table.count else { throw KaitoError.malformed("udf virtual block \(block) outside the VAT") }
                let mapped = table[Int(block)]
                guard mapped != 0xFFFF_FFFF else { throw KaitoError.malformed("udf virtual block \(block) is unused") }
                return try sector(partition: physical, block: mapped)
            }
        }

        func ranges(partition reference: Int, block: UInt32, length: UInt64) throws -> [ByteRange] {
            guard length > 0 else { return [] }
            guard partitions.indices.contains(reference) else { throw KaitoError.malformed("udf partition reference \(reference)") }
            let partition = partitions[reference]
            let blocks = (length + blockSize - 1) / blockSize
            if case .physical = partition.kind {
                guard block < partition.length, blocks <= UInt64(partition.length - block) else {
                    throw KaitoError.malformed("udf extent outside partition \(reference)")
                }
                return [ByteRange(offset: (UInt64(partition.start) + UInt64(block)) * blockSize, length: length)]
            }
            var sections: [ByteRange] = []
            var current = block
            var remaining = length
            while remaining > 0 {
                let sector = try sector(partition: reference, block: current)
                var contiguous: UInt64 = 1
                while contiguous < (remaining + blockSize - 1) / blockSize,
                      let next = try? self.sector(partition: reference, block: current + UInt32(truncatingIfNeeded: contiguous)),
                      next == sector + contiguous {
                    contiguous += 1
                }
                let bytes = min(remaining, contiguous * blockSize)
                sections.append(ByteRange(offset: sector * blockSize, length: bytes))
                remaining -= bytes
                current += UInt32(contiguous)
            }
            return sections
        }
    }

    private enum Resolution: Equatable {
        case ranges([ByteRange])
        case failure(KaitoError)

        init(_ body: () throws -> [ByteRange]) throws {
            do { self = .ranges(try body()) } catch let error as KaitoError { self = .failure(error) }
        }
    }

    private static func describe(_ extents: [ByteRunDecompressor.Segment]) -> [String] {
        extents.map {
            switch $0 {
            case .range(let range): "\(range.offset)+\(range.length)"
            case .zero(let count): "zero \(count)"
            case .inline(let bytes): "inline \(bytes)"
            }
        }
    }

    /// 物理 partition の block を散らした image。packet・run・VAT の並びの切れ目が隣と続く場合と続かない場合、
    /// 恒等の再配置、同じ packet の二重の再配置、mirror だけが持つ block を含む。
    private static func scatteredImage(_ name: String, items: [UDFImageBuilder.Item]) throws -> UDFImageBuilder {
        switch name {
        case "sparable":
            // 300 block は packet 16 の倍数でないので、最後の packet は途中で partition が終わる。写す先は partition の
            // 先頭から数えた sector で書く（300 以上は partition の外の予備）。
            let moves: [(UInt32, UInt32)] = [
                (160, 300), (0xFFFF_FFFF, 1_200), (48, 332), (64, 348), (0, 364), (0xFFFF_FFF0, 1_216), (192, 192), (224, 240), (48, 800), (288, 396),
            ]
            var table: [(original: UInt32, mapped: UInt32)] = []
            for (original, target) in moves { table.append((original: original, mapped: UDFImageBuilder.partitionStart + target)) }
            return UDFImageBuilder(.sparable(packet: 16, table: table), length: 300, items: items)
        case "sparable-empty":
            return UDFImageBuilder(.sparable(packet: 16, table: []), length: 300, items: items)
        case "virtual":
            var table = [UInt32](0..<280)
            for index in 100..<120 { table[index] = UInt32(219 - index) }  // 逆順
            for index in 140..<150 { table[index] = UInt32(index + 60) }   // 飛んだ先で続く
            for index in 170..<178 { table[index] = UInt32(index + 122) }  // 物理 partition の末尾まで
            for index in 178..<182 { table[index] = UInt32(index + 122) }  // 値は続くが partition の外
            table[190] = 0xFFFF_FFFF
            table[200] = 0xFFFF_FFFE
            return UDFImageBuilder(.virtual(table), length: 300, items: items)
        case "metadata":
            let main: [UDFImageBuilder.Run] = [(10, 40), (50, 30), (200, 16), (100, 64)]
            // main の終わり（metadata block 150、物理 164）へ続く run と、離れた run。
            let tail: [UDFImageBuilder.Run] = [(164, 20), (250, 8)]
            return UDFImageBuilder(.metadata(runs: main, mirror: main + tail), length: 300, items: items)
        default:
            throw KaitoError.notFound(name)
        }
    }

    func testExtentRangesMatchThePerBlockResolver() throws {
        let cases: [(name: String, reference: Int, end: UInt32)] = [
            ("sparable", 0, 300), ("sparable-empty", 0, 300), ("virtual", 1, 280), ("metadata", 1, 178),
        ]
        for (name, reference, end) in cases {
            let image = try Self.scatteredImage(name, items: [])
            let volume = try UDFVolume(source: image.source, limits: ReadLimits())
            XCTAssertEqual(volume.partitions.count, reference + 1, name)
            let resolver = PerBlockResolver(partitions: image.partitions)
            var split = 0, midExtentFailures = 0
            for block in 0..<(end + 3) {
                // partition の終わりまでの長さ。
                let rest = UInt64(end - min(block, end)) * 2_048
                let lengths: [UInt64] = [1, 2_048, 2_049, 10_240, 34_815, 143_360, rest, 819_200]
                for length in lengths {
                    let expected = try Resolution { try resolver.ranges(partition: reference, block: block, length: length) }
                    let actual = try Resolution { try volume.physicalRanges(partition: reference, block: block, length: length) }
                    guard actual == expected else {
                        return XCTFail("\(name) block \(block) length \(length): \(actual) is not \(expected)")
                    }
                    if case .ranges(let ranges) = expected, ranges.count > 1 { split += 1 }
                    if case .failure = expected, (try? resolver.sector(partition: reference, block: block)) != nil { midExtentFailures += 1 }
                }
                XCTAssertEqual(try? volume.physicalSector(partition: reference, block: block),
                               try? resolver.sector(partition: reference, block: block), "\(name) block \(block)")
            }
            XCTAssertEqual(split > 0, name != "sparable-empty", name)
            XCTAssertGreaterThan(midExtentFailures, 0, name)
        }
    }

    /// 40,000 block の partition に、数百の packet・block・run の切れ目を置いた三つの写像。`outside` はその 10 block 後で写像が尽きる block。
    private static func wideLayouts() -> [(name: String, partition: UDFImageBuilder.Partition, outside: UInt32)] {
        // 隣り合う三つの packet を移す。前の二つは移した先でも続き、三つ目は離れる。
        var table: [(original: UInt32, mapped: UInt32)] = []
        for index in 0..<UInt32(200) {
            let group = index / 3, member = index % 3
            let original: UInt32 = (group * 15 + member) * 32
            let target: UInt32 = group * 4 + (member == 2 ? 3 : member)
            table.append((original: original, mapped: 41_024 + target * 32))
        }
        table.reverse()
        var blocks: [UInt32] = []
        for block in 0..<UInt32(20_000) { blocks.append(block % 64 == 63 ? 30_000 + block / 64 : block) }
        var runs: [UDFImageBuilder.Run] = []
        for index in 0..<UInt32(210) {
            let gap: UInt32 = index % 2 == 0 ? 0 : 50
            runs.append((physical: 2 + index * 150 + gap, blocks: 100))
        }
        return [("sparable", .sparable(packet: 32, table: table), 39_990), ("virtual", .virtual(blocks), 19_990),
                ("metadata", .metadata(runs: Array(runs.prefix(200)), mirror: runs), 20_990)]
    }

    func testEveryEntryKeepsTheRangesOfThePerBlockResolver() throws {
        typealias Extent = UDFImageBuilder.Extent
        for layout in Self.wideLayouts() {
            let limit = layout.outside
            // 木は先頭の数十 block に収まる。本文は約 1,000 block ごとに、run と packet の境界をまたぐ長さで置く。
            var many: [UDFImageBuilder.Item] = []
            for index in 0..<UInt32(18) {
                let bytes: UInt32 = (900 + index * 7) * 2_048 - index
                many.append(.file("extent-\(index)", .extents([Extent(block: 1_000 + index * 997, length: bytes)])))
            }
            let mixed: [Extent] = [Extent(block: 3_000, length: 4_096), Extent(length: 6_144, type: 1), Extent(block: 3_031, length: 143_360),
                                   Extent(length: 2_048, type: 2), Extent(block: limit, length: 18_433)]
            let items: [UDFImageBuilder.Item] = [
                .directory("many", many), .file("mixed", .extents(mixed)), .file("inline", .inline(Array("inline body".utf8))), .file("empty", .extents([])),
            ]
            let image = UDFImageBuilder(layout.partition, length: 40_000, spareSectors: 20_000, items: items)
            let fileSystem = try UDFFileSystem(source: image.source, options: ReaderOptions())
            let resolver = PerBlockResolver(partitions: image.partitions)
            XCTAssertEqual(fileSystem.entries.count, 22, layout.name)
            var pieces = 0
            for entry in fileSystem.entries where entry.kind == .file && entry.name != "inline" {
                var expected: [ByteRunDecompressor.Segment] = []
                for extent in try XCTUnwrap(image.extents[entry.name], entry.name) {
                    if extent.type == 0 {
                        let ranges = try resolver.ranges(partition: Int(image.reference), block: extent.block, length: UInt64(extent.length))
                        expected += ranges.map { .range($0) }
                    } else {
                        expected.append(.zero(UInt64(extent.length)))
                    }
                }
                XCTAssertEqual(Self.describe(fileSystem.records[entry.index].extents), Self.describe(expected), "\(layout.name) \(entry.name)")
                pieces += expected.count
            }
            XCTAssertGreaterThan(pieces, 100, layout.name)
            // extent の途中で partition（VAT、metadata file）を出る block は、そこまでの並びを作った後に、その block の誤りになる。
            let outside: [UDFImageBuilder.Item] = [.file("outside", .extents([Extent(block: limit, length: 61_440)]))]
            let bad = UDFImageBuilder(layout.partition, length: 40_000, spareSectors: 20_000, items: outside)
            let expected = try Resolution { try resolver.ranges(partition: Int(bad.reference), block: limit, length: 61_440) }
            let actual = try Resolution {
                _ = try UDFFileSystem(source: bad.source, options: ReaderOptions())
                return []
            }
            XCTAssertEqual(actual, expected, layout.name)
            guard case .failure(.malformed(let reason)) = expected else { return XCTFail("\(layout.name): \(expected)") }
            XCTAssertTrue(reason.contains("\(limit + 10)"), "\(layout.name): \(reason)")
        }
    }

    func testRangesAtTheLargestBlockNumber() throws {
        let image = UDFImageBuilder(.sparable(packet: 32, table: [(original: 0xFFFF_FFE0, mapped: 9_000)]), length: .max, items: [])
        let volume = try UDFVolume(source: image.source, limits: ReadLimits())
        let resolver = PerBlockResolver(partitions: image.partitions)
        for block in [0xFFFF_FFD8, 0xFFFF_FFE0, 0xFFFF_FFFD, 0xFFFF_FFFE, 0xFFFF_FFFF] as [UInt32] {
            for blocks in [1, 2, 6, 7, 8, 9, 31, 32, 39, 40, 64] as [UInt64] {
                XCTAssertEqual(try Resolution { try volume.physicalRanges(partition: 0, block: block, length: blocks * 2_048) },
                               try Resolution { try resolver.ranges(partition: 0, block: block, length: blocks * 2_048) }, "\(block) \(blocks)")
            }
        }
    }

    // MARK: - runtime oracle

    /// hdiutil makehybrid で大きめの木（複数 block にまたがる directory、1 block を超える file 群）を作り、
    /// UDF 専用 image と ISO 9660 / Joliet との hybrid が同じ名前と内容を返すことを確認する。
    func testMakehybridTreesMatchTheSourceFiles() throws {
        let hdiutil = "/usr/bin/hdiutil"
        try ZipTestSupport.requireExecutable(hdiutil, reason: "hdiutil is unavailable; UDF runtime image skipped")
        let temporary = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        let source = temporary.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("deep/er/still"), withIntermediateDirectories: true)
        var seed: UInt64 = 0x0D15_EA5E
        var digests: [String: String] = [:]
        func random(_ count: Int) -> Data {
            var bytes = [UInt8](repeating: 0, count: count)
            for index in bytes.indices {
                seed ^= seed << 13; seed ^= seed >> 7; seed ^= seed << 17
                bytes[index] = UInt8(truncatingIfNeeded: seed >> 24)
            }
            return Data(bytes)
        }
        func write(_ name: String, _ data: Data) throws {
            try data.write(to: source.appendingPathComponent(name))
            digests[name] = data.sha256Hex
        }
        try write("large.bin", random(3_000_000))
        try write("deep/er/still/tail.txt", Data("tail\n".utf8))
        for index in 0..<220 { try write("many-\(String(format: "%03d", index)).txt", Data("entry \(index)\n".utf8)) }
        try ZipTestSupport.checkedRun(hdiutil, arguments: ["makehybrid", "-quiet", "-udf", "-udf-version", "1.02", "-o", "pure.iso", "src"],
                                      currentDirectory: temporary)
        try ZipTestSupport.checkedRun(hdiutil, arguments: ["makehybrid", "-quiet", "-iso", "-joliet", "-udf", "-udf-version", "1.50", "-o", "hybrid.iso", "src"],
                                      currentDirectory: temporary)
        for (name, format) in [("pure.iso", ArchiveFormat.udf), ("hybrid.iso", .iso)] {
            let url = temporary.appendingPathComponent(name)
            XCTAssertEqual(try FormatDetector.detect(url: url), format, name)
            let reader = try ArchiveReader.open(url: url)
            let files = reader.entries.filter { $0.kind == .file }
            XCTAssertEqual(files.count, digests.count, name)
            XCTAssertEqual(reader.entries.filter { $0.kind == .directory }.map(\.name).sorted(), ["deep", "deep/er", "deep/er/still"], name)
            for entry in files {
                XCTAssertEqual(entry.formatSpecific["nameSource"], "udf", "\(name) \(entry.name)")
                XCTAssertEqual(try reader.read(entry).sha256Hex, digests[entry.name], "\(name) \(entry.name)")
            }
            let large = try XCTUnwrap(files.first { $0.name == "large.bin" })
            XCTAssertEqual(try read(reader.stream(large), chunk: 65_537).sha256Hex, digests["large.bin"], name)
        }
    }
}

/// 書いた sector だけを持つ 2048 byte sector の image。書いていない sector は 0、`patternStart` 以降は sector 番号から決まる
/// byte で埋まって読めるので、数 GiB の partition も確保せずに作れる。
struct SparseSectorSource: ByteSource {
    static let sectorSize = 2_048
    let length: UInt64
    /// sector 番号 → 先頭からの byte 列。短ければ残りは 0。
    let sectors: [UInt64: [UInt8]]
    let patternStart: UInt64

    static func pattern(_ sector: UInt64) -> UInt8 {
        let folded: UInt64 = sector ^ (sector >> 8) ^ (sector >> 16)
        return UInt8(truncatingIfNeeded: folded)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        guard offset < length, !buffer.isEmpty else { return 0 }
        let count = Int(min(UInt64(buffer.count), length - offset))
        let size = UInt64(Self.sectorSize)
        var done = 0
        while done < count {
            let sector = (offset + UInt64(done)) / size
            let start = Int((offset + UInt64(done)) % size)
            let take = min(Self.sectorSize - start, count - done)
            let destination = UnsafeMutableRawBufferPointer(rebasing: buffer[done..<(done + take)])
            if let bytes = sectors[sector] {
                let stored = max(0, min(take, bytes.count - start))
                if stored > 0 {
                    bytes.withUnsafeBytes { destination.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[start..<(start + stored)])) }
                }
                UnsafeMutableRawBufferPointer(rebasing: destination[stored...]).initializeMemory(as: UInt8.self, repeating: 0)
            } else {
                destination.initializeMemory(as: UInt8.self, repeating: sector < patternStart ? 0 : Self.pattern(sector))
            }
            done += take
        }
        return count
    }
}

/// ECMA-167 / OSTA UDF の記述子から組み立てる、2048 byte block の test 用 image。木と本文の置き場所を partition map の種類
/// （type 1、sparable、virtual、metadata）ごとに変える。名前は ASCII だけ。
struct UDFImageBuilder {
    typealias Run = (physical: UInt32, blocks: UInt32)

    enum Partition {
        case physical
        /// `table` は書いた順に sparing table へ入る（並べ替えない）。`mapped` は絶対 sector。
        case sparable(packet: UInt32, table: [(original: UInt32, mapped: UInt32)])
        /// partition 1 が VAT を通す。VAT の本文と ICB は物理 partition の末尾に置く。
        case virtual([UInt32])
        /// partition 1 が metadata file を通す。main / mirror の FE は物理 partition の block 0 と 1 に置く。
        case metadata(runs: [Run], mirror: [Run])
    }

    struct Extent {
        var block: UInt32 = 0
        var length: UInt32
        /// 0 記録済、1 未記録・割当済、2 未割当。
        var type: UInt8 = 0
    }

    enum Body {
        case extents([Extent])
        case inline([UInt8])
    }

    indirect enum Item {
        case file(String, Body, resourceFork: [UInt8]? = nil)
        case symlink(String, String)
        case directory(String, [Item])
    }

    static let partitionStart: UInt32 = 1_024
    private static let sequenceSector: UInt32 = 32
    private static let tableSector: UInt32 = 48

    let partition: Partition
    /// 物理 partition の block 数。
    let length: UInt32
    /// 木を置いた partition の参照番号。
    let reference: UInt16
    let source: SparseSectorSource
    /// entry の path → 書いた allocation descriptor。inline の本文は含まない。
    let extents: [String: [Extent]]

    /// `firstTreeBlock` は木（FSD、ICB、directory）を置き始める block。以後は連番で使う。
    init(_ partition: Partition = .physical, length: UInt32, firstTreeBlock: UInt32 = 0, spareSectors: UInt64 = 1_024, items: [Item]) {
        self.partition = partition
        self.length = length
        switch partition {
        case .physical, .sparable: reference = 0
        case .virtual, .metadata: reference = 1
        }
        var writer = Writer(partition: partition, reference: reference, nextBlock: firstTreeBlock)
        writer.volume(length: length)
        writer.tree(items)
        extents = writer.extents
        source = SparseSectorSource(length: (UInt64(Self.partitionStart) + UInt64(length) + spareSectors) * 2_048,
                                    sectors: writer.sectors, patternStart: UInt64(Self.partitionStart))
    }

    /// 書いた記述子から求めた partition の並び。読み手が解析した値を使わずに写像を確かめるためのもの。
    var partitions: [UDFPartition] {
        func make(_ kind: UDFPartition.Kind) -> UDFPartition {
            UDFPartition(number: 0, start: Self.partitionStart, length: length, kind: kind)
        }
        func runs(_ list: [Run]) -> [UDFMetadataRun] {
            var next: UInt32 = 0
            return list.map { run in
                defer { next += run.blocks }
                return UDFMetadataRun(metadataBlock: next, physicalBlock: run.physical, blocks: run.blocks)
            }
        }
        switch partition {
        case .physical:
            return [make(.physical)]
        case .sparable(let packet, let table):
            let used = table.filter { $0.original < 0xFFFF_FFF0 }
            return [make(.sparable(packetLength: packet, table: used.map { UDFSparingEntry(original: $0.original, mapped: $0.mapped) }))]
        case .virtual(let table):
            return [make(.physical), make(.virtual(table: table, physical: 0))]
        case .metadata(let main, let mirror):
            return [make(.physical), make(.metadata(runs: runs(main), mirror: runs(mirror)))]
        }
    }

    private struct Writer {
        let partition: Partition
        let reference: UInt16
        var nextBlock: UInt32
        var sectors: [UInt64: [UInt8]] = [:]
        var extents: [String: [Extent]] = [:]

        init(partition: Partition, reference: UInt16, nextBlock: UInt32) {
            self.partition = partition
            self.reference = reference
            self.nextBlock = nextBlock
        }

        // MARK: bytes

        static func put<T: FixedWidthInteger>(_ bytes: inout [UInt8], _ offset: Int, _ value: T) {
            for index in 0..<MemoryLayout<T>.size { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
        }

        /// 3/7.2 の tag（先頭 16 byte）を付ける。
        static func sealed(_ identifier: UInt16, at location: UInt32, _ body: [UInt8]) -> [UInt8] {
            var bytes = body
            put(&bytes, 0, identifier)
            put(&bytes, 2, UInt16(2))
            put(&bytes, 10, UInt16(bytes.count - 16))
            put(&bytes, 12, location)
            put(&bytes, 8, UDFBytes.crc16(bytes[16...]))
            bytes[4] = 0
            bytes[4] = bytes[..<16].reduce(0, &+)
            return bytes
        }

        static func regid(_ bytes: inout [UInt8], _ offset: Int, _ identifier: String) {
            bytes.replaceSubrange((offset + 1)..<(offset + 1 + identifier.utf8.count), with: identifier.utf8)
        }

        static func longAD(_ bytes: inout [UInt8], _ offset: Int, length: UInt32, block: UInt32, partition: UInt16) {
            put(&bytes, offset, length)
            put(&bytes, offset + 4, block)
            put(&bytes, offset + 8, partition)
        }

        /// 4/14.9 File Entry。stream directory を持つなら 4/14.17 Extended File Entry。
        static func entry(fileType: UInt8, _ body: Body, at location: UInt32,
                          streams: (block: UInt32, partition: UInt16)? = nil) -> [UInt8] {
            let flags: UInt16, length: UInt64
            var descriptors: [UInt8] = []
            switch body {
            case .inline(let bytes):
                flags = 3
                length = UInt64(bytes.count)
                descriptors = bytes
            case .extents(let extents):
                flags = 0
                var total: UInt64 = 0
                for extent in extents {
                    total += UInt64(extent.length)
                    var descriptor = [UInt8](repeating: 0, count: 8)
                    put(&descriptor, 0, extent.length | UInt32(extent.type) << 30)
                    put(&descriptor, 4, extent.block)
                    descriptors += descriptor
                }
                length = total
            }
            let header = streams == nil ? 176 : 216
            var bytes = [UInt8](repeating: 0, count: header)
            put(&bytes, 20, UInt16(4)); put(&bytes, 24, UInt16(1)); bytes[27] = fileType; put(&bytes, 34, flags)
            put(&bytes, 36, UInt32(501)); put(&bytes, 40, UInt32(20)); put(&bytes, 44, UInt32(0x1884))
            put(&bytes, 48, UInt16(1)); put(&bytes, 56, length)
            // 2026-12-22 10:20:30 UTC。
            let date = streams == nil ? 84 : 92
            put(&bytes, date + 2, UInt16(2_026))
            bytes.replaceSubrange((date + 4)..<(date + 9), with: [12, 22, 10, 20, 30])
            if let streams { longAD(&bytes, 152, length: 2_048, block: streams.block, partition: streams.partition) }
            put(&bytes, header - 4, UInt32(descriptors.count))
            precondition(header + descriptors.count <= 2_048, "file entry exceeds the block")
            return sealed(streams == nil ? 261 : 266, at: location, bytes + descriptors)
        }

        // MARK: volume

        private static func sector(physical block: UInt32) -> UInt64 { UInt64(partitionStart) + UInt64(block) }

        /// 木を置く partition の block を絶対 sector に写す。
        private func sector(_ block: UInt32) -> UInt64 {
            switch partition {
            case .physical:
                return Self.sector(physical: block)
            case .sparable(let packet, let table):
                let original = block - block % packet
                if let entry = table.first(where: { $0.original == original }) { return UInt64(entry.mapped) + UInt64(block - original) }
                return Self.sector(physical: block)
            case .virtual(let table):
                return Self.sector(physical: table[Int(block)])
            case .metadata(let runs, _):
                var rest = block
                for run in runs {
                    if rest < run.blocks { return Self.sector(physical: run.physical + rest) }
                    rest -= run.blocks
                }
                preconditionFailure("tree block outside the metadata file")
            }
        }

        /// 認識列、anchor、descriptor sequence と、partition map が要る表を書く。
        mutating func volume(length: UInt32) {
            for (index, identifier) in ["BEA01", "NSR02", "TEA01"].enumerated() {
                sectors[UInt64(16 + index)] = [UInt8(0)] + Array(identifier.utf8) + [1]
            }
            var anchor = [UInt8](repeating: 0, count: 512)
            Self.put(&anchor, 16, UInt32(16 * 2_048)); Self.put(&anchor, 20, sequenceSector)
            sectors[256] = Self.sealed(2, at: 256, anchor)

            var maps: [UInt8] = [1, 6, 1, 0, 0, 0]
            var second = [UInt8](repeating: 0, count: 64)
            second[0] = 2; second[1] = 64; second[36] = 1
            switch partition {
            case .physical:
                break
            case .sparable(let packet, let table):
                Self.regid(&second, 4, "*UDF Sparable Partition")
                Self.put(&second, 40, UInt16(packet)); second[42] = 1
                Self.put(&second, 44, UInt32(56 + table.count * 8)); Self.put(&second, 48, tableSector)
                maps = second
                sparingTable(table)
            case .virtual(let table):
                Self.regid(&second, 4, "*UDF Virtual Partition")
                maps += second
                allocationTable(table, length: length)
            case .metadata(let runs, let mirror):
                Self.regid(&second, 4, "*UDF Metadata Partition")
                Self.put(&second, 40, UInt32(0)); Self.put(&second, 44, UInt32(1)); Self.put(&second, 48, UInt32.max)
                maps += second
                for (index, list) in [runs, mirror].enumerated() {
                    let extents = list.map { Extent(block: $0.physical, length: $0.blocks * 2_048) }
                    sectors[Self.sector(physical: UInt32(index))] = Self.entry(fileType: 250 + UInt8(index), .extents(extents), at: UInt32(index))
                }
            }
            var logical = [UInt8](repeating: 0, count: 440)
            Self.put(&logical, 212, UInt32(2_048)); Self.put(&logical, 240, UInt16(0x0150))
            Self.longAD(&logical, 248, length: 2_048, block: nextBlock, partition: reference)
            Self.put(&logical, 264, UInt32(maps.count)); Self.put(&logical, 268, UInt32(maps.count > 64 ? 2 : 1))
            sectors[UInt64(sequenceSector)] = Self.sealed(6, at: sequenceSector, logical + maps)
            var physical = [UInt8](repeating: 0, count: 512)
            Self.put(&physical, 188, partitionStart); Self.put(&physical, 192, length)
            sectors[UInt64(sequenceSector + 1)] = Self.sealed(5, at: sequenceSector + 1, physical)
            sectors[UInt64(sequenceSector + 2)] = Self.sealed(8, at: sequenceSector + 2, [UInt8](repeating: 0, count: 512))
        }

        /// UDF §2.2.12 の sparing table。
        private mutating func sparingTable(_ table: [(original: UInt32, mapped: UInt32)]) {
            var bytes = [UInt8](repeating: 0, count: 56 + table.count * 8)
            Self.regid(&bytes, 16, "*UDF Sparing Table")
            Self.put(&bytes, 48, UInt16(table.count))
            for (index, entry) in table.enumerated() {
                Self.put(&bytes, 56 + index * 8, entry.original)
                Self.put(&bytes, 60 + index * 8, entry.mapped)
            }
            store(Self.sealed(0, at: tableSector, bytes), from: UInt64(tableSector))
        }

        /// UDF §2.2.11 の VAT。物理 partition の最後の block が ICB、その手前が本文。
        private mutating func allocationTable(_ table: [UInt32], length: UInt32) {
            var bytes = [UInt8](repeating: 0, count: 152 + table.count * 4)
            Self.put(&bytes, 0, UInt16(152))
            for (index, value) in table.enumerated() { Self.put(&bytes, 152 + index * 4, value) }
            let first = length - 1 - UInt32((bytes.count + 2_047) / 2_048)
            store(bytes, from: Self.sector(physical: first))
            let body = Body.extents([Extent(block: first, length: UInt32(bytes.count))])
            sectors[Self.sector(physical: length - 1)] = Self.entry(fileType: 248, body, at: length - 1)
        }

        private mutating func store(_ bytes: [UInt8], from sector: UInt64) {
            for (index, start) in stride(from: 0, to: bytes.count, by: 2_048).enumerated() {
                sectors[sector + UInt64(index)] = Array(bytes[start..<min(start + 2_048, bytes.count)])
            }
        }

        // MARK: tree

        private mutating func allocate(_ count: Int = 1) -> UInt32 {
            defer { nextBlock += UInt32(count) }
            return nextBlock
        }

        mutating func tree(_ items: [Item]) {
            let fileSet = allocate()
            let root = directory(items, path: "")
            var bytes = [UInt8](repeating: 0, count: 512)
            Self.longAD(&bytes, 400, length: 2_048, block: root, partition: reference)
            sectors[sector(fileSet)] = Self.sealed(256, at: fileSet, bytes)
        }

        /// 子を先に書き、directory の本文と ICB を書いて ICB の block を返す。
        private mutating func directory(_ items: [Item], path: String) -> UInt32 {
            var children: [(name: String, characteristics: UInt8, icb: UInt32)] = [("", 0x0A, 0)]
            for item in items {
                switch item {
                case .file(let name, let body, let fork):
                    var streams: UInt32?
                    if let fork {
                        let stream = icb(fileType: 5, .inline(fork))
                        streams = identifiers([("", 0x0A, 0), (UDFFileSystem.resourceForkStreamName, 0, stream)], fileType: 13)
                    }
                    if case .extents(let list) = body { extents[path + name] = list }
                    children.append((name, 0, icb(fileType: 5, body, streams: streams)))
                case .symlink(let name, let target):
                    children.append((name, 0, icb(fileType: 12, .inline(Array(target.utf8)))))
                case .directory(let name, let items):
                    children.append((name, 0x02, directory(items, path: path + name + "/")))
                }
            }
            return identifiers(children, fileType: 4)
        }

        private mutating func icb(fileType: UInt8, _ body: Body, streams: UInt32? = nil) -> UInt32 {
            let block = allocate()
            sectors[sector(block)] = Self.entry(fileType: fileType, body, at: block, streams: streams.map { ($0, reference) })
            return block
        }

        /// 4/14.4 File Identifier Descriptor の列を書き、それを本文に持つ ICB の block を返す。
        private mutating func identifiers(_ list: [(name: String, characteristics: UInt8, icb: UInt32)], fileType: UInt8) -> UInt32 {
            func size(_ name: String) -> Int {
                let identifier = name.isEmpty ? 0 : 1 + name.utf8.count
                return (38 + identifier + 3) / 4 * 4
            }
            let total = list.reduce(0) { $0 + size($1.name) }
            let count = (total + 2_047) / 2_048
            let first = allocate(count)
            var bytes: [UInt8] = []
            bytes.reserveCapacity(total)
            for (name, characteristics, icb) in list {
                var descriptor = [UInt8](repeating: 0, count: size(name))
                Self.put(&descriptor, 16, UInt16(1))
                descriptor[18] = characteristics
                Self.longAD(&descriptor, 20, length: 2_048, block: icb, partition: reference)
                if !name.isEmpty {
                    descriptor[19] = UInt8(1 + name.utf8.count)
                    descriptor[38] = 8
                    descriptor.replaceSubrange(39..<(39 + name.utf8.count), with: name.utf8)
                }
                bytes += Self.sealed(257, at: first + UInt32(bytes.count / 2_048), descriptor)
            }
            for index in 0..<count {
                sectors[sector(first + UInt32(index))] = Array(bytes[(index * 2_048)..<min((index + 1) * 2_048, total)])
            }
            return icb(fileType: fileType, .extents([Extent(block: first, length: UInt32(total))]))
        }
    }
}
