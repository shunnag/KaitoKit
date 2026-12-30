import Foundation
import Synchronization
@testable import KaitoKit
import XCTest

/// HFS+ の B-tree（catalog・extents overflow・attributes）の読取りと一覧作りを、record ごとに配列を写す実装の写し
/// （CopyingHFSVolume）と比べる。値・誤り・上限の加算・source を読む位置と長さが同じことを確かめる。
final class HFSCatalogWalkTests: XCTestCase {
    fileprivate typealias Outcome = ZipTestOutcome
    private typealias Item = HFSVolumeBuilder.Item

    // MARK: - 比べる値

    fileprivate struct ForkRow: Equatable {
        let logicalSize: UInt64
        let totalBlocks: UInt32
        let firstExtentHasBlocks: Bool
        let extents: [[UInt32]]
    }

    /// 名前は UTF-8 の byte で比べる（String の == は正準等価を同じとみなす）。
    fileprivate struct ItemRow: Equatable {
        let isFolder: Bool
        let parentID: UInt32
        let name: [UInt8]
        let nodeID: UInt32
        let modificationDate: Date?
        let createDate: UInt32
        let fileMode: UInt16
        let ownerFlags: UInt8
        let special: UInt32
        let fileType: UInt32
        let creator: UInt32
        let dataFork: ForkRow?
        let resourceFork: ForkRow?
    }

    fileprivate enum AttributeRow: Equatable {
        case inline([UInt8])
        case fork
    }

    fileprivate struct EntryRow: Equatable {
        let entry: ArchiveEntry
        let name: [UInt8]
        let components: [[UInt8]]

        init(_ entry: ArchiveEntry) {
            self.entry = entry
            name = Array(entry.name.utf8)
            components = entry.pathComponents.map { Array($0.utf8) }
        }
    }

    /// 一つの volume を段ごとに読み、続けて一覧を作った結果。
    fileprivate struct Trace: Equatable {
        var header = ""
        var overflow = Outcome<[UInt64: [[UInt32]]]>.success([:])
        var items = Outcome<[ItemRow]>.success([])
        var attributes = Outcome<[UInt32: AttributeRow]>.success([:])
        var budgets: [UInt64] = []
        var entries = Outcome<[EntryRow]>.success([])
        var reads: [Range<UInt64>] = []
        var readCount = 0

        var succeeded: Bool {
            guard header.isEmpty, case .success = overflow, case .success = items, case .success = attributes,
                  case .success = entries else { return false }
            return true
        }
        /// 文字列にした結果。task の境を越えて渡す。
        var lines: [String] {
            ["header \(header)", "overflow \(overflow)", "items \(items)", "attributes \(attributes)", "budgets \(budgets)",
             "entries \(entries)", "reads \(readCount) \(reads)"]
        }
        /// 最初に違う部分の名前。
        func difference(from other: Trace) -> String? {
            if header != other.header { return "header: \(header) / \(other.header)" }
            if overflow != other.overflow { return "overflow: \(overflow) / \(other.overflow)" }
            if items != other.items { return "items: \(items) / \(other.items)" }
            if attributes != other.attributes { return "attributes: \(attributes) / \(other.attributes)" }
            if budgets != other.budgets { return "budgets: \(budgets) / \(other.budgets)" }
            if entries != other.entries { return "entries: \(entries) / \(other.entries)" }
            if readCount != other.readCount || reads != other.reads { return "reads: \(readCount) / \(other.readCount)" }
            return nil
        }
    }

    fileprivate static func osType(_ bytes: [UInt8]) -> UInt32 { bytes.reduce(0) { $0 << 8 | UInt32($1) } }

    private static func row(_ fork: HFSForkData) -> ForkRow {
        ForkRow(logicalSize: fork.logicalSize, totalBlocks: fork.totalBlocks, firstExtentHasBlocks: fork.firstExtentHasBlocks,
                extents: fork.extents.map { [$0.startBlock, $0.blockCount] })
    }

    private static func row(_ item: HFSCatalogItem) -> ItemRow {
        ItemRow(isFolder: item.kind == .folder, parentID: item.parentID, name: Array(item.name.utf8), nodeID: item.nodeID,
                modificationDate: item.modificationDate, createDate: item.createDate, fileMode: item.fileMode,
                ownerFlags: item.ownerFlags, special: item.special, fileType: item.fileType, creator: item.creator,
                dataFork: item.dataFork.map { row($0) }, resourceFork: item.resourceFork.map { row($0) })
    }

    private static func trace(_ source: any ByteSource, at baseOffset: UInt64, limits: ReadLimits) -> Trace {
        let counting = CallCountingByteSource(source)
        var trace = Trace()
        do {
            let volume = try HFSPlusVolume(source: counting, baseOffset: baseOffset)
            var budget: UInt64 = 0, attributeBudget: UInt64 = 0
            trace.overflow = Outcome {
                try volume.loadOverflowExtents(limits: limits, budget: &budget)
                return [:]
            }
            if case .success = trace.overflow {
                trace.overflow = .success(volume.overflow.mapValues { $0.map { [$0.startBlock, $0.blockCount] } })
            }
            trace.items = Outcome { try volume.catalogItems(limits: limits, budget: &budget).map { row($0) } }
            trace.attributes = Outcome {
                try volume.decmpfsAttributes(limits: limits, budget: &attributeBudget).mapValues { attribute -> AttributeRow in
                    switch attribute {
                    case .inline(let bytes): return .inline(bytes)
                    case .fork: return .fork
                    }
                }
            }
            trace.budgets = [budget, attributeBudget]
        } catch { trace.header = String(describing: error) }
        trace.entries = Outcome {
            let volume = try HFSPlusVolume(source: counting, baseOffset: baseOffset)
            return try HFSVolumeListing(volume: volume, options: ReaderOptions(limits: limits)).entries.map { EntryRow($0) }
        }
        trace.reads = counting.readRanges
        trace.readCount = counting.readCount
        return trace
    }

    @discardableResult
    private func assertSame(_ label: @autoclosure () -> String, at baseOffset: UInt64 = 0, limits: ReadLimits = ReadLimits(),
                            file: StaticString = #filePath, line: UInt = #line, _ makeSource: () -> any ByteSource) -> Trace {
        let expected = CopyingHFSVolume.trace(makeSource(), at: baseOffset, limits: limits)
        let actual = Self.trace(makeSource(), at: baseOffset, limits: limits)
        if let difference = actual.difference(from: expected) { XCTFail("\(label()): \(difference)", file: file, line: line) }
        return actual
    }

    // MARK: - 入力

    /// 中身・長さ・読み方を変えた source。
    private final class AlteredSource: ByteSource {
        enum Fault: CaseIterable { case error, zero, excess, short, cancel }
        let base: Data
        let length: UInt64
        let patches: [(offset: Int, value: UInt8)]
        /// この回の読み出しから起こす失敗。short 以外は一度だけ。
        let fault: (call: Int, kind: Fault)?
        private let calls = Mutex(0)

        init(_ base: Data, length: Int? = nil, patches: [(offset: Int, value: UInt8)] = [], fault: (call: Int, kind: Fault)? = nil) {
            self.base = base
            self.length = UInt64(length ?? base.count)
            self.patches = patches
            self.fault = fault
        }

        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            let call = calls.withLock { value in defer { value += 1 }; return value }
            guard offset < length, !buffer.isEmpty else { return 0 }
            var count = Int(min(UInt64(buffer.count), length - offset))
            if let fault, fault.call == call || (fault.kind == .short && fault.call < call) {
                switch fault.kind {
                case .error: throw KaitoError.io(5)
                case .zero: return 0
                case .excess: return buffer.count + 1
                case .short: count = (count + 1) / 2
                case .cancel: withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            let start = Int(offset)
            base.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[start..<(start + count)])) }
            for patch in patches where patch.offset >= start && patch.offset < start + count { buffer[patch.offset - start] = patch.value }
            return count
        }
    }

    private typealias Volume = (name: String, base: UInt64, data: Data)

    /// 展開した disk と、その中の volume の開始位置。
    private static func fixtureVolumes() throws -> [Volume] {
        try ["hfs-zlib.dmg", "hfs-decmpfs.dmg", "hfs-raw.dmg", "hfs-apm-zlib.dmg", "hfs-bare-zlib.dmg"].map { name in
            let disk = try DMGReader.diskSource(for: DataByteSource(TestFixtures.gzipBase64("dmg/\(name)")), limits: ReadLimits())
            let base = try XCTUnwrap(DMGReader.volumeCandidates(disk: disk).first { try DMGReader.hasHFSPlusVolume(disk: disk, at: $0) })
            return (name: name, base: base, data: Data(try readByteRange(source: disk, offset: 0, count: Checked.toInt(disk.length))))
        }
    }

    private static let privateData = "\0\0\0\0HFS+ Private Data", privateDirectories = ".HFS+ Private Directory Data\r"
    private static let hlnk: UInt32 = 0x686C_6E6B, hfsPlus: UInt32 = 0x6866_732B, fdrp: UInt32 = 0x6664_7270, macs: UInt32 = 0x4D41_4353

    /// 名前の形・link・型・fork・属性を一通り含む catalog の record。
    private static func variedItems() -> [Item] {
        var items: [Item] = [
            .folder("Volume", id: 2, parent: 1),
            .folder(privateData, id: 18), .folder(privateDirectories, id: 19), .folder("sub", id: 20),
            .folder("empty folder", id: 21, mode: 0o040000),
            .file("iNode100", id: 100, parent: 18, type: 0x5445_5854, creator: 0x7474_7874, size: 5, resource: 7),
            .file("iNode101", id: 101, parent: 18, size: 9, ownerFlags: 0x20),
            .file("iNodeX", id: 102, parent: 18), .file("temp103", id: 103, parent: 18),
            .folder("dir_55", id: 55, parent: 19),
            .file("link", id: 30, type: hlnk, creator: hfsPlus, special: 100, size: 1),
            .file("compressed link", id: 31, type: hlnk, creator: hfsPlus, special: 101),
            .file("dangling", id: 32, type: hlnk, creator: hfsPlus, special: 999, size: 3),
            .file("not a link", id: 33, type: hlnk, creator: macs, special: 100, size: 2),
            .folder("directory link", id: 34, type: fdrp, creator: macs, special: 55),
            .folder("plain alias", id: 35, type: fdrp, creator: hfsPlus, special: 55),
            .file("symlink", id: 36, type: 0x736C_6E6B, creator: 0x7268_6170, size: 4, resource: 6, mode: 0o120755),
            .file("unprintable type", id: 37, type: 0x00FF_2041, creator: 0x1F7E_7F20, resource: 3),
            .file("creator only", id: 38, creator: 0x5445_5854),
            .file("no date", id: 39, date: 0, mode: 0),
            .file("inline", id: 40, ownerFlags: 0x20), .file("forked", id: 41, ownerFlags: 0x20), .file("lost", id: 42, ownerFlags: 0x20),
            .file("exactly fifteen", id: 43), .file("exactly sixteen!", id: 44), .file("日本語の名前", id: 45),
            .file("sixteen + one ascii and then 日本", id: 46), .file("\u{1D11E} clef", id: 47), .file("a\0b", id: 48),
            .file("nested", id: 60, parent: 20, size: 11), .folder("deeper", id: 61, parent: 20), .file("leaf", id: 62, parent: 61),
            .file("orphan", id: 63, parent: 7_777),
        ]
        items.append(Item(units: [0xD800], id: 49))                         // 対の無い surrogate
        items.append(Item(units: [0x61, 0xDC00, 0x62, 0xD83D], id: 50))
        items.append(Item(units: [UInt16](repeating: 0x3042, count: 255), id: 51))
        var padded = Item.file("odd key", id: 52)
        padded.keyPadding = 1
        items.append(padded)
        // 大小の順、正準等価の名前、同じ名前。
        for (index, name) in ["b", "B", "a", "A", "\u{C9}", "E\u{301}", "e", "\u{E9}", "a10", "a9", "same", "same", "same"].enumerated() {
            items.append(.file(name, id: 70 + UInt32(index)))
        }
        return items
    }

    private static func attributeNodes(nodeSize: Int) -> [HFSVolumeBuilder.Node] {
        typealias B = HFSVolumeBuilder
        func header(_ type: UInt8, size: UInt8) -> [UInt8] {
            var bytes: [UInt8] = Array("fpmc".utf8)
            bytes += [type, 0, 0, 0, size, 0, 0, 0, 0, 0, 0, 0]
            return bytes
        }
        return B.leaves([
            B.attribute(file: 40, name: "com.apple.decmpfs", payload: header(1, size: 3) + [1, 2, 3]),
            B.attribute(file: 40, name: "com.apple.quarantine", payload: [9, 9]),
            B.attribute(file: 41, name: "com.apple.decmpfs", type: 0x20, payload: [UInt8](repeating: 0, count: 80)),
            B.attribute(file: 41, name: "com.apple.decmpfs", startBlock: 3, type: 0x30, payload: [UInt8](repeating: 0, count: 64)),
            B.attribute(file: 101, name: "com.apple.decmpfs", payload: header(4, size: 200)),
            B.attribute(file: 102, name: "x", keyPadding: 1, payload: []),
        ], nodeSize: nodeSize)
    }

    private static func variedVolume(nodeSize: Int = 4_096, blockSize: Int = 4_096, scattersCatalog: Bool = false) -> HFSVolumeBuilder {
        var records: [[UInt8]] = []
        for item in variedItems() {
            records.append(item.record)
            if item.isFolder { records.append(HFSVolumeBuilder.thread(id: item.id, parent: item.parent, units: item.units)) }
        }
        var volume = HFSVolumeBuilder(catalog: HFSVolumeBuilder.leaves(records, nodeSize: nodeSize))
        volume.nodeSize = nodeSize
        volume.blockSize = blockSize
        volume.scattersCatalog = scattersCatalog
        volume.attributes = attributeNodes(nodeSize: nodeSize)
        volume.extents = [[
            HFSVolumeBuilder.extent(file: 60, forkType: 0, start: 8, extents: [(3, 1), (0, 0), (5, 2)]),
            HFSVolumeBuilder.extent(file: 60, forkType: 0xFF, start: 8, extents: [(7, 1)]),
            HFSVolumeBuilder.extent(file: 60, forkType: 0, start: 11, extents: [(9, 4)]),
        ]]
        return volume
    }

    // MARK: - 一致

    func testFixtureVolumesMatchTheCopyingParser() throws {
        for volume in try Self.fixtureVolumes() {
            let whole = assertSame(volume.name, at: volume.base) { DataByteSource(volume.data) }
            XCTAssertTrue(whole.succeeded, volume.name)
            guard case .success(let entries) = whole.entries else { continue }
            XCTAssertFalse(entries.isEmpty, volume.name)
            let node = UInt64(whole.reads.map(\.count).max() ?? 0)
            let limits: [ReadLimits] = [
                ReadLimits(maxEntryCount: 0), ReadLimits(maxEntryCount: entries.count - 1), ReadLimits(maxEntryCount: entries.count),
                ReadLimits(maxEntrySize: 0), ReadLimits(maxEntrySize: 100), ReadLimits(maxPathComponentCount: 0), ReadLimits(maxPathComponentCount: 1),
                ReadLimits(maxMetadataSize: node - 1), ReadLimits(maxMetadataSize: node), ReadLimits(maxMetadataSize: node * 2),
                ReadLimits(maxTotalMetadataSize: node - 1), ReadLimits(maxTotalMetadataSize: node), ReadLimits(maxTotalMetadataSize: 40),
            ]
            for (index, limit) in limits.enumerated() {
                assertSame("\(volume.name) limits \(index)", at: volume.base, limits: limit) { DataByteSource(volume.data) }
            }
        }
    }

    func testSyntheticVolumesMatchTheCopyingParser() throws {
        var count = 0
        for (nodeSize, blockSize, scattered) in [(4_096, 4_096, false), (4_096, 512, true), (8_192, 1_024, true), (32_768, 4_096, false)] {
            let volume = Self.variedVolume(nodeSize: nodeSize, blockSize: blockSize, scattersCatalog: scattered)
            let data = volume.data()
            let trace = assertSame("node \(nodeSize) block \(blockSize)") { DataByteSource(data) }
            XCTAssertTrue(trace.succeeded, "\(trace.header) \(trace.overflow) \(trace.entries)")
            guard case .success(let entries) = trace.entries, case .success(let overflow) = trace.overflow else { continue }
            count = max(count, entries.count)
            XCTAssertEqual(overflow[60 << 8], [[3, 1], [5, 2], [9, 4]])
            XCTAssertEqual(overflow[60 << 8 | 0xFF], [[7, 1]])
            XCTAssertEqual(overflow[4 << 8] != nil, scattered)
        }
        XCTAssertGreaterThan(count, 40)
        // 葉の無い catalog と、attributes・extents の無い volume。
        XCTAssertTrue(assertSame("empty") { DataByteSource(HFSVolumeBuilder(catalog: []).data()) }.succeeded)
        XCTAssertTrue(assertSame("small") { DataByteSource(HFSVolumeBuilder(catalog: [[Item.file("only", id: 16).record]]).data()) }.succeeded)
    }

    /// 一覧にできない名前と木。
    func testRejectedTreesMatchTheCopyingParser() throws {
        let root = Item.folder("Volume", id: 2, parent: 1)
        let cases: [(String, [Item], KaitoError)] = [
            ("empty name", [root, .file("", id: 16)], .malformed("hfs+ item name")),
            ("dot", [root, .file(".", id: 16)], .malformed("hfs+ item name")),
            ("dot dot", [root, .folder("..", id: 16)], .malformed("hfs+ item name")),
            ("slash", [root, .file("a/b", id: 16)], .malformed("hfs+ item name")),
            ("slash joined to a combining mark", [root, .file("a/\u{301}b", id: 16)], .malformed("hfs+ item name")),
            ("cycle", [root, .folder("a", id: 16), .folder("b", id: 16)], .malformed("hfs+ folder tree cycle")),
            ("self", [root, .folder("a", id: 2)], .malformed("hfs+ folder tree cycle")),
        ]
        for (name, items, expected) in cases {
            let data = HFSVolumeBuilder(catalog: [items.map(\.record)]).data()
            XCTAssertEqual(assertSame(name) { DataByteSource(data) }.entries, .failure(String(describing: expected)), name)
        }
    }

    /// 節点の使っている byte を一つずつ変える。
    func testEveryUsedNodeByteMatchesTheCopyingParser() throws {
        let items: [Item] = [
            .folder("V", id: 2, parent: 1), .file("a", id: 16, type: Self.hlnk, creator: Self.hfsPlus, special: 9, size: 3),
            .folder("d", id: 17, type: Self.fdrp, creator: Self.macs), .file("\u{E9}", id: 40, resource: 2, ownerFlags: 0x20),
        ]
        var records = items.map(\.record)
        records.insert(HFSVolumeBuilder.thread(id: 2, parent: 1, units: [0x56]), at: 1)
        var volume = HFSVolumeBuilder(catalog: HFSVolumeBuilder.leaves(records, nodeSize: 4_096))
        volume.attributes = [Array(Self.attributeNodes(nodeSize: 4_096).flatMap { $0 }.prefix(3))]
        volume.extents = [[HFSVolumeBuilder.extent(file: 16, forkType: 0, start: 8, extents: [(3, 1), (4, 1)])]]
        let data = volume.data(), bytes = [UInt8](data)
        let baseline = assertSame("baseline") { DataByteSource(data) }
        XCTAssertTrue(baseline.succeeded)
        // volume header の fork、読んだ範囲（header node の先頭と各葉）の 0 でない byte とその隣、頭と末尾の offset 表。
        var offsets = Set((1_024 + 112)..<(1_024 + 432))
        for range in Set(baseline.reads) {
            let start = Int(range.lowerBound), end = Int(range.upperBound)
            for offset in start..<end where bytes[offset] != 0 { offsets.formUnion([max(start, offset - 1), offset]) }
            offsets.formUnion(start..<(start + 14))
            offsets.formUnion((end - 24)..<end)
        }
        var failures = 0
        for offset in offsets.sorted() {
            for value in Set([0, 0xFF, bytes[offset] ^ 1, bytes[offset] ^ 0x80]) where value != bytes[offset] {
                let trace = assertSame("byte \(offset) = \(value)") { AlteredSource(data, patches: [(offset: offset, value: value)]) }
                if !trace.succeeded { failures += 1 }
            }
        }
        XCTAssertGreaterThan(failures, 200)
    }

    func testRandomDamageMatchesTheCopyingParser() throws {
        var random = ZipDeterministicRandom(state: 0x4846_532B)
        var volumes = try Self.fixtureVolumes()
        volumes.append((name: "synthetic", base: 0, data: Self.variedVolume(blockSize: 512, scattersCatalog: true).data()))
        for volume in volumes {
            let baseline = Self.trace(DataByteSource(volume.data), at: volume.base, limits: ReadLimits())
            let nodes = Array(Set(baseline.reads)).sorted { $0.lowerBound < $1.lowerBound }
            var failures = 0
            for round in 0..<250 {
                var patches: [(offset: Int, value: UInt8)] = []
                for _ in 0..<(1 + random.next(4)) {
                    let node = nodes[random.next(nodes.count)]
                    // 節点の頭と末尾の offset 表を多めに選ぶ。
                    let position = switch random.next(4) {
                    case 0: random.next(min(16, node.count))
                    case 1: node.count - 1 - random.next(min(40, node.count))
                    default: random.next(node.count)
                    }
                    patches.append((offset: Int(node.lowerBound) + position, value: UInt8(random.next(256))))
                }
                let trace = assertSame("\(volume.name) round \(round)", at: volume.base) { AlteredSource(volume.data, patches: patches) }
                if !trace.succeeded { failures += 1 }
            }
            XCTAssertGreaterThan(failures, 10, volume.name)
        }
    }

    func testTruncatedAndFaultySourcesMatchTheCopyingParser() throws {
        let data = Self.variedVolume(blockSize: 512, scattersCatalog: true).data()
        let baseline = Self.trace(DataByteSource(data), at: 0, limits: ReadLimits())
        XCTAssertTrue(baseline.succeeded)
        for range in Set(baseline.reads) {
            for length in [range.lowerBound, range.lowerBound + 1, range.upperBound - 1, range.upperBound] {
                assertSame("length \(length)") { AlteredSource(data, length: Int(length)) }
            }
        }
        for call in 0..<baseline.readCount {
            for kind in AlteredSource.Fault.allCases where kind != .cancel {
                let trace = assertSame("call \(call) \(kind)") { AlteredSource(data, fault: (call: call, kind: kind)) }
                XCTAssertEqual(trace.succeeded, kind == .short, "call \(call) \(kind)")
            }
        }
    }

    /// 取消しは葉ごとの最初の record（と 1,024 個ごと）で確かめる。同じ回数だけ読んで止まる。
    func testCancellationStopsAtTheSameRead() async throws {
        let thread = HFSVolumeBuilder.thread(id: 2, parent: 1, units: [0x56])
        var volume = HFSVolumeBuilder(catalog: [HFSVolumeBuilder.Node](repeating: [thread], count: 1_100))
        volume.nodeSize = 512
        volume.blockSize = 512
        let data = volume.data()
        for call in [0, 1, 5, 900] {
            // 取消しは task に残るので、実装ごとに別の task で読む。
            let fault = (call: call, kind: AlteredSource.Fault.cancel)
            let expected = await Task.detached { CopyingHFSVolume.trace(AlteredSource(data, fault: fault), at: 0, limits: ReadLimits()).lines }.value
            let actual = await Task.detached { Self.trace(AlteredSource(data, fault: fault), at: 0, limits: ReadLimits()).lines }.value
            XCTAssertEqual(actual, expected, "call \(call)")
            XCTAssertEqual(actual[2], "items failure(\"CancellationError()\")", "call \(call)")
        }
    }

    /// 切れ切れの extent と、宣言や source を超える範囲。
    func testForkRangesMatchTheCopyingReader() throws {
        var random = ZipDeterministicRandom(state: 0x666F_726B)
        var builder = HFSVolumeBuilder(catalog: [[Item.file("only", id: 16).record]])
        builder.nodeSize = 512
        builder.blockSize = 512
        var data = builder.data()
        for index in 1_536..<data.count { data[index] = UInt8(truncatingIfNeeded: index &* 31 &+ index >> 8) }
        let blocks = data.count / 512
        var successes = 0
        for round in 0..<2_000 {
            var fork: [UInt8] = HFSVolumeBuilder.bigEndian(UInt64(random.next(3_000)))
            fork += HFSVolumeBuilder.bigEndian(UInt32(0))
            fork += HFSVolumeBuilder.bigEndian(UInt32(random.next(9)))
            for _ in 0..<8 {
                fork += HFSVolumeBuilder.bigEndian(UInt32(random.next(blocks + 1)))
                fork += HFSVolumeBuilder.bigEndian(UInt32(random.next(3)))
            }
            let offset = random.next(50) == 0 ? UInt64.max - 3 : UInt64(random.next(3_200))
            let count = random.next(4) == 0 ? [0, 1, 512, 1_024][random.next(4)] : random.next(3_000)
            let copyingSource = CallCountingByteSource(DataByteSource(data)), source = CallCountingByteSource(DataByteSource(data))
            let copying = try CopyingHFSVolume(source: copyingSource, baseOffset: 0), volume = try HFSPlusVolume(source: source, baseOffset: 0)
            let expected = Outcome {
                let parsed = CopyingHFSVolume.Fork(fork, 0)
                return try copying.readFork(fork: parsed, extents: parsed.extents, offset: offset, count: count)
            }
            let actual = Outcome {
                let parsed = HFSForkData(fork, 0)
                return try volume.readFork(fork: parsed, extents: parsed.extents, offset: offset, count: count)
            }
            XCTAssertEqual(actual, expected, "round \(round)")
            XCTAssertEqual(source.readRanges, copyingSource.readRanges, "round \(round)")
            if case .success(let bytes) = actual, !bytes.isEmpty { successes += 1 }
        }
        XCTAssertGreaterThan(successes, 200)
    }

    // MARK: - 公開値

    func testEntryOrderAndPublishedTypes() throws {
        let listing = try HFSVolumeListing(volume: HFSPlusVolume(source: DataByteSource(Self.variedVolume().data()), baseOffset: 0),
                                           options: ReaderOptions())
        let entries = listing.entries
        XCTAssertEqual(entries.map(\.index), Array(0..<entries.count))
        let root = entries.filter { $0.pathComponents.count == 1 }.map(\.name)
        XCTAssertEqual(root, root.sorted())
        XCTAssertFalse(root.contains(Self.privateData) || root.contains(Self.privateDirectories) || root.contains("orphan"))
        func entry(_ name: String) throws -> ArchiveEntry { try XCTUnwrap(entries.first { $0.name == name }, name) }
        XCTAssertEqual(try entry("unprintable type").formatSpecific, ["volumeName": "Volume", "macType": "?? A", "macCreator": "?~? "])
        XCTAssertEqual(try entry("creator only").formatSpecific, ["volumeName": "Volume"])
        XCTAssertEqual(try entry("link").formatSpecific, ["volumeName": "Volume", "hardLink": "100", "macType": "TEXT", "macCreator": "ttxt"])
        XCTAssertEqual(try entry("link").uncompressedSize, 5)
        XCTAssertEqual(try entry("link/..namedfork/rsrc").uncompressedSize, 7)
        XCTAssertEqual(try entry("dangling").formatSpecific,
                       ["volumeName": "Volume", "hardLink": "999", "danglingHardLink": "true", "macType": "hlnk", "macCreator": "hfs+"])
        XCTAssertEqual(try entry("not a link").formatSpecific, ["volumeName": "Volume", "macType": "hlnk", "macCreator": "MACS"])
        XCTAssertEqual(try entry("directory link").formatSpecific, ["volumeName": "Volume", "directoryHardLink": "55"])
        XCTAssertEqual(try entry("plain alias").formatSpecific, ["volumeName": "Volume"])
        XCTAssertEqual(try entry("symlink").kind, .symlink)
        XCTAssertEqual(try entry("inline").formatSpecific, ["volumeName": "Volume", "hfsCompressed": "true", "decmpfsType": "1"])
        XCTAssertEqual(try entry("inline").uncompressedSize, 3)
        XCTAssertNil(try entry("forked").uncompressedSize)
        XCTAssertNil(try entry("odd key").formatSpecific["macType"])
        XCTAssertEqual(try entry("sub/deeper/leaf").pathComponents, ["sub", "deeper", "leaf"])
        XCTAssertTrue(entries.contains { $0.rawName.bytes == [0xEF, 0xBF, 0xBD] })
        XCTAssertTrue(entries.contains { $0.rawName.bytes == Array("a\u{FFFD}b\u{FFFD}".utf8) })
        // 正準等価の名前と同じ名前は、catalog に現れた順に並ぶ。
        XCTAssertEqual(entries.filter { $0.name == "\u{C9}" }.map(\.rawName.bytes), [Array("\u{C9}".utf8), Array("E\u{301}".utf8)])
        for names in [["\u{C9}", "E\u{301}"], ["E\u{301}", "\u{C9}"]] {
            let items = names.enumerated().map { Item.file($0.element, id: 16 + UInt32($0.offset)).record }
            let reader = try ArchiveReader.open(data: HFSVolumeBuilder(catalog: [items]).data())
            XCTAssertEqual(reader.entries.map(\.rawName.bytes), names.map { Array($0.utf8) })
        }
    }

    func testForeignEntriesAreRejectedWithTheirIndex() throws {
        let data = Self.variedVolume().data()
        let listing = try HFSVolumeListing(volume: HFSPlusVolume(source: DataByteSource(data), baseOffset: 0), options: ReaderOptions())
        let other = try ArchiveReader.open(data: HFSVolumeBuilder(catalog: [[Item.file("other", id: 16).record]]).data()).entries[0]
        let last = try XCTUnwrap(listing.entries.last)
        let beyond = ArchiveEntry(index: listing.entries.count, rawName: last.rawName, name: last.name, pathComponents: last.pathComponents,
                                  kind: last.kind, uncompressedSize: nil, compressedSize: nil, modificationDate: nil, posixPermissions: nil,
                                  isEncrypted: false, solidGroup: -1, crc32: nil, methodDescription: "", formatSpecific: [:])
        for entry in [other, beyond] {
            XCTAssertThrowsError(try listing.stream(for: entry, limits: ReadLimits())) {
                XCTAssertEqual($0 as? KaitoError, .notFound("hfs+ entry index \(entry.index)"))
            }
        }
    }
}

// MARK: - 写し

/// record・名前・OSType・fork の範囲をそれぞれ新しい配列へ写していた読み方の写し。比較のためだけに残す。
private final class CopyingHFSVolume {
    typealias Tests = HFSCatalogWalkTests

    struct Extent {
        let startBlock: UInt32
        let blockCount: UInt32
    }

    struct Fork {
        let logicalSize: UInt64
        let totalBlocks: UInt32
        let firstExtentHasBlocks: Bool
        let extents: [Extent]

        init(_ b: [UInt8], _ o: Int) {
            logicalSize = HFSBytes.u64(b, o)
            totalBlocks = HFSBytes.u32(b, o + 12)
            firstExtentHasBlocks = HFSBytes.u32(b, o + 20) != 0
            extents = (0..<8).map { Extent(startBlock: HFSBytes.u32(b, o + 16 + $0 * 8), blockCount: HFSBytes.u32(b, o + 20 + $0 * 8)) }
                .filter { $0.blockCount > 0 }
        }

        var row: Tests.ForkRow {
            Tests.ForkRow(logicalSize: logicalSize, totalBlocks: totalBlocks, firstExtentHasBlocks: firstExtentHasBlocks,
                          extents: extents.map { [$0.startBlock, $0.blockCount] })
        }
    }

    struct Item {
        let isFolder: Bool
        let parentID: UInt32
        let name: String
        let nodeID: UInt32
        let modificationDate: Date?
        let createDate: UInt32
        let fileMode: UInt16
        let ownerFlags: UInt8
        let special: UInt32
        let fileType: [UInt8]
        let creator: [UInt8]
        let dataFork: Fork?
        let resourceFork: Fork?

        var row: Tests.ItemRow {
            Tests.ItemRow(isFolder: isFolder, parentID: parentID, name: Array(name.utf8), nodeID: nodeID,
                          modificationDate: modificationDate, createDate: createDate, fileMode: fileMode, ownerFlags: ownerFlags,
                          special: special, fileType: Tests.osType(fileType), creator: Tests.osType(creator),
                          dataFork: dataFork?.row, resourceFork: resourceFork?.row)
        }
    }

    struct Tree {
        let nodeSize: Int
        let firstLeafNode: UInt32
        let totalNodes: UInt32
        let volume: CopyingHFSVolume
        let fork: Fork
        let extents: [Extent]

        init(volume: CopyingHFSVolume, fork: Fork, forkID: UInt32, label: String) throws {
            self.volume = volume
            self.fork = fork
            extents = fork.extents + (volume.overflow[UInt64(forkID) << 8] ?? [])
            let head = try volume.readFork(fork: fork, extents: extents, offset: 0, count: 512)
            guard head[8] == 1 else { throw KaitoError.malformed("hfs+ \(label) header node kind") }
            nodeSize = Int(HFSBytes.u16(head, 14 + 18))
            guard nodeSize >= 512, nodeSize <= 1 << 16, nodeSize & (nodeSize - 1) == 0 else { throw KaitoError.malformed("hfs+ \(label) node size") }
            firstLeafNode = HFSBytes.u32(head, 14 + 10)
            totalNodes = HFSBytes.u32(head, 14 + 22)
            guard UInt64(totalNodes) * UInt64(nodeSize) <= fork.logicalSize else { throw KaitoError.malformed("hfs+ \(label) node count") }
        }

        func node(_ number: UInt32) throws -> [UInt8] {
            guard number < totalNodes else { throw KaitoError.malformed("hfs+ node \(number) out of range") }
            return try volume.readFork(fork: fork, extents: extents, offset: UInt64(number) * UInt64(nodeSize), count: nodeSize)
        }

        func records(in node: [UInt8]) throws -> (kind: Int8, forwardLink: UInt32, records: [ArraySlice<UInt8>]) {
            let count = Int(HFSBytes.u16(node, 10))
            guard count <= (nodeSize - 14) / 2 else { throw KaitoError.malformed("hfs+ node record count") }
            var offsets: [Int] = []
            for index in 0...count {
                let offset = Int(HFSBytes.u16(node, nodeSize - 2 * (index + 1)))
                guard offset >= 14, offset <= nodeSize - 2 * (count + 1) else { throw KaitoError.malformed("hfs+ node record offset") }
                if let last = offsets.last, offset < last { throw KaitoError.malformed("hfs+ node record order") }
                offsets.append(offset)
            }
            var result: [ArraySlice<UInt8>] = []
            for index in 0..<count { result.append(node[offsets[index]..<offsets[index + 1]]) }
            return (Int8(bitPattern: node[8]), HFSBytes.u32(node, 0), result)
        }

        func forEachLeafRecord(budget: inout UInt64, limit: UInt64, _ body: ([UInt8]) throws -> Void) throws {
            var number = firstLeafNode
            var visited = Set<UInt32>()
            while number != 0 {
                try checkCancellation(every: visited.count)
                guard visited.insert(number).inserted else { throw KaitoError.malformed("hfs+ leaf chain cycle") }
                budget = try Checked.add(budget, UInt64(nodeSize))
                try Checked.size(budget, limit: limit)
                let data = try node(number)
                let (kind, next, records) = try self.records(in: data)
                guard kind == -1 else { throw KaitoError.malformed("hfs+ leaf chain reaches a non-leaf node") }
                for (index, record) in records.enumerated() {
                    try checkCancellation(every: index)
                    try body(Array(record))
                }
                number = next
            }
        }
    }

    let source: any ByteSource
    let baseOffset: UInt64
    let blockSize: UInt64
    let extentsFile: Fork
    let catalogFile: Fork
    let attributesFile: Fork
    var overflow: [UInt64: [Extent]] = [:]

    init(source: any ByteSource, baseOffset: UInt64) throws {
        self.source = source
        self.baseOffset = baseOffset
        let b = try readByteRange(source: source, offset: Checked.add(baseOffset, 1024), count: 512)
        guard HFSVolumeHeader.isPlausible(b) else { throw KaitoError.unsupportedFormat }
        blockSize = UInt64(HFSBytes.u32(b, 40))
        extentsFile = Fork(b, 112 + 80)
        catalogFile = Fork(b, 112 + 160)
        attributesFile = Fork(b, 112 + 240)
        guard try Checked.add(baseOffset, Checked.mul(UInt64(HFSBytes.u32(b, 44)), blockSize)) <= source.length + blockSize else {
            throw KaitoError.truncated
        }
    }

    func readFork(fork: Fork, extents: [Extent], offset: UInt64, count: Int) throws -> [UInt8] {
        guard try Checked.add(offset, UInt64(count)) <= max(fork.logicalSize, UInt64(fork.totalBlocks) * blockSize) else {
            throw KaitoError.truncated
        }
        var result = [UInt8](repeating: 0, count: count)
        var filled = 0
        var cursor = offset
        while filled < count {
            guard let (physical, available) = locate(extents: extents, offset: cursor) else { throw KaitoError.truncated }
            let take = Int(min(UInt64(count - filled), available))
            let bytes = try readByteRange(source: source, offset: Checked.add(baseOffset, physical), count: take)
            result.replaceSubrange(filled..<(filled + take), with: bytes)
            filled += take
            cursor += UInt64(take)
        }
        return result
    }

    private func locate(extents: [Extent], offset: UInt64) -> (UInt64, UInt64)? {
        var position: UInt64 = 0
        for extent in extents {
            let length = UInt64(extent.blockCount) * blockSize
            if offset < position + length {
                let inExtent = offset - position
                return (UInt64(extent.startBlock) * blockSize + inExtent, length - inExtent)
            }
            position += length
        }
        return nil
    }

    func loadOverflowExtents(limits: ReadLimits, budget: inout UInt64) throws {
        guard extentsFile.logicalSize > 0, !extentsFile.extents.isEmpty else { return }
        let tree = try Tree(volume: self, fork: extentsFile, forkID: 3, label: "extents")
        try tree.forEachLeafRecord(budget: &budget, limit: limits.maxMetadataSize) { b in
            guard b.count >= 12, HFSBytes.u16(b, 0) == 10 else { throw KaitoError.malformed("hfs+ extents key") }
            let forkType = UInt64(b[2]), fileID = UInt64(HFSBytes.u32(b, 4))
            guard b.count >= 12 + 64 else { throw KaitoError.malformed("hfs+ extents record") }
            let extents = (0..<8).map { Extent(startBlock: HFSBytes.u32(b, 12 + $0 * 8), blockCount: HFSBytes.u32(b, 16 + $0 * 8)) }
                .filter { $0.blockCount > 0 }
            overflow[fileID << 8 | forkType, default: []].append(contentsOf: extents)
        }
    }

    func decmpfsAttributes(limits: ReadLimits, budget: inout UInt64) throws -> [UInt32: Tests.AttributeRow] {
        guard attributesFile.firstExtentHasBlocks else { return [:] }
        let tree = try Tree(volume: self, fork: attributesFile, forkID: 8, label: "attributes")
        guard tree.nodeSize >= 4096 else { throw KaitoError.malformed("hfs+ attributes node size") }
        let expectedName = Array("com.apple.decmpfs".utf8)
        var attributes: [UInt32: Tests.AttributeRow] = [:]
        var retainedSize: UInt64 = 0
        try tree.forEachLeafRecord(budget: &budget, limit: limits.maxTotalMetadataSize) { b in
            guard b.count >= 14 else { throw KaitoError.malformed("hfs+ attributes key") }
            let keyLength = Int(HFSBytes.u16(b, 0))
            guard keyLength >= 12, 2 + keyLength <= b.count, HFSBytes.u16(b, 2) == 0 else {
                throw KaitoError.malformed("hfs+ attributes key length or pad")
            }
            let nameLength = Int(HFSBytes.u16(b, 12))
            guard nameLength <= 255, 14 + nameLength * 2 <= 2 + keyLength else { throw KaitoError.malformed("hfs+ attributes name length") }
            var dataOffset = 2 + keyLength
            if dataOffset & 1 == 1 { dataOffset += 1 }
            guard dataOffset <= b.count else { throw KaitoError.malformed("hfs+ attributes key padding") }
            guard nameLength == expectedName.count,
                  (0..<nameLength).allSatisfy({ HFSBytes.u16(b, 14 + $0 * 2) == UInt16(expectedName[$0]) }) else { return }
            guard dataOffset + 4 <= b.count else { throw KaitoError.malformed("hfs+ decmpfs attribute record") }
            let fileID = HFSBytes.u32(b, 4)
            let recordType = HFSBytes.u32(b, dataOffset)
            let startBlock = HFSBytes.u32(b, 8)
            if attributes[fileID] == nil {
                guard attributes.count < limits.maxEntryCount else { throw KaitoError.limitExceeded("hfs+ decmpfs attribute count") }
            }
            if startBlock != 0 || recordType == 0x20 || recordType == 0x30 {
                if startBlock == 0, recordType == 0x20, dataOffset + 88 > b.count { throw KaitoError.malformed("hfs+ decmpfs fork attribute") }
                attributes[fileID] = .fork
                return
            }
            if case .fork? = attributes[fileID] { return }
            guard attributes[fileID] == nil else { throw KaitoError.malformed("hfs+ duplicate decmpfs attribute") }
            guard recordType == 0x10 else { throw KaitoError.malformed("hfs+ decmpfs attribute record type") }
            guard dataOffset + 16 <= b.count else { throw KaitoError.malformed("hfs+ decmpfs inline record") }
            let size = UInt64(HFSBytes.u32(b, dataOffset + 12))
            guard size <= 65_536, size <= UInt64(b.count - dataOffset - 16) else { throw KaitoError.malformed("hfs+ decmpfs attribute size") }
            try Checked.size(size, limit: limits.maxMetadataSize)
            retainedSize = try Checked.add(retainedSize, size)
            try Checked.size(retainedSize, limit: limits.maxTotalMetadataSize)
            attributes[fileID] = .inline(Array(b[(dataOffset + 16)..<(dataOffset + 16 + Int(size))]))
        }
        return attributes
    }

    func catalogItems(limits: ReadLimits, budget: inout UInt64) throws -> [Item] {
        let tree = try Tree(volume: self, fork: catalogFile, forkID: 4, label: "catalog")
        var items: [Item] = []
        try tree.forEachLeafRecord(budget: &budget, limit: limits.maxMetadataSize) { b in
            guard b.count >= 8 else { throw KaitoError.malformed("hfs+ catalog record") }
            let keyLength = Int(HFSBytes.u16(b, 0))
            guard keyLength >= 6, 2 + keyLength <= b.count else { throw KaitoError.malformed("hfs+ catalog key length") }
            let parentID = HFSBytes.u32(b, 2)
            let nameLength = Int(HFSBytes.u16(b, 6))
            guard nameLength <= 255, 8 + nameLength * 2 <= 2 + keyLength else { throw KaitoError.malformed("hfs+ catalog name length") }
            let units = (0..<nameLength).map { HFSBytes.u16(b, 8 + $0 * 2) }
            let name = String(decoding: units, as: UTF16.self)
            var o = 2 + keyLength
            if o & 1 == 1 { o += 1 }
            guard o + 2 <= b.count else { throw KaitoError.malformed("hfs+ catalog data") }
            let recordType = HFSBytes.u16(b, o)
            switch recordType {
            case 1, 2:
                let isFolder = recordType == 1
                guard o + (isFolder ? 88 : 248) <= b.count else { throw KaitoError.malformed("hfs+ \(isFolder ? "folder" : "file") record") }
                items.append(Item(
                    isFolder: isFolder, parentID: parentID, name: name, nodeID: HFSBytes.u32(b, o + 8),
                    modificationDate: HFSBytes.date(HFSBytes.u32(b, o + 16)), createDate: HFSBytes.u32(b, o + 12),
                    fileMode: HFSBytes.u16(b, o + 42), ownerFlags: b[o + 41], special: HFSBytes.u32(b, o + 44),
                    fileType: Array(b[(o + 48)..<(o + 52)]), creator: Array(b[(o + 52)..<(o + 56)]),
                    dataFork: isFolder ? nil : Fork(b, o + 88), resourceFork: isFolder ? nil : Fork(b, o + 168)))
            case 3, 4:
                break
            default:
                throw KaitoError.malformed("hfs+ catalog record type \(recordType)")
            }
        }
        return items
    }

    // MARK: 一覧

    private struct Catalog {
        var children: [UInt32: [Item]] = [:]
        var inodes: [UInt32: Item] = [:]
        var privateDataID: UInt32?
        var privateDirectoryID: UInt32?
        var rootName: String?
        var attributes: [UInt32: Tests.AttributeRow] = [:]
    }

    private func entries(limits: ReadLimits) throws -> [ArchiveEntry] {
        var budget: UInt64 = 0, attributeBudget: UInt64 = 0
        try loadOverflowExtents(limits: limits, budget: &budget)
        let items = try catalogItems(limits: limits, budget: &budget)
        var catalog = Catalog()
        if items.contains(where: { $0.ownerFlags & 0x20 != 0 }) {
            catalog.attributes = try decmpfsAttributes(limits: limits, budget: &attributeBudget)
        }
        for item in items {
            if item.isFolder {
                if item.nodeID == 2 { catalog.rootName = item.name }
                if item.parentID == 2 {
                    if item.name == "\0\0\0\0HFS+ Private Data" { catalog.privateDataID = item.nodeID }
                    if item.name == ".HFS+ Private Directory Data\r" { catalog.privateDirectoryID = item.nodeID }
                }
            }
            catalog.children[item.parentID, default: []].append(item)
        }
        if let id = catalog.privateDataID {
            for item in catalog.children[id] ?? [] where !item.isFolder && item.name.hasPrefix("iNode") {
                if let number = UInt32(item.name.dropFirst(5)) { catalog.inodes[number] = item }
            }
        }
        var entries: [ArchiveEntry] = [], visited = Set<UInt32>()
        try Self.walk(catalog, limits: limits, folderID: 2, components: [], depth: 0, entries: &entries, visited: &visited)
        return entries
    }

    private static func walk(_ catalog: Catalog, limits: ReadLimits, folderID: UInt32, components: [String], depth: Int,
                             entries: inout [ArchiveEntry], visited: inout Set<UInt32>) throws {
        guard visited.insert(folderID).inserted else { throw KaitoError.malformed("hfs+ folder tree cycle") }
        guard depth <= limits.maxPathComponentCount else { throw KaitoError.limitExceeded("hfs+ path depth") }
        for item in (catalog.children[folderID] ?? []).sorted(by: { $0.name < $1.name }) {
            if folderID == 2, item.nodeID == catalog.privateDataID || item.nodeID == catalog.privateDirectoryID { continue }
            guard entries.count < limits.maxEntryCount else { throw KaitoError.limitExceeded("hfs+ entry count") }
            let path = components + [item.name]
            guard !item.name.isEmpty, item.name != ".", item.name != "..", !item.name.utf8.contains(0x2F) else {
                throw KaitoError.malformed("hfs+ item name")
            }
            var specific: [String: String] = [:]
            if let rootName = catalog.rootName { specific["volumeName"] = rootName }
            func append(_ path: [String], kind: EntryKind, size: UInt64?, packed: UInt64?, date: Date?, mode: UInt16?, method: String) {
                let name = path.joined(separator: "/")
                entries.append(ArchiveEntry(
                    index: entries.count, rawName: RawName(bytes: Array(name.utf8), declaredEncoding: .utf8, isDirectoryHint: kind == .directory),
                    name: name, pathComponents: path, kind: kind, uncompressedSize: size, compressedSize: packed, modificationDate: date,
                    posixPermissions: mode, isEncrypted: false, solidGroup: -1, crc32: nil, methodDescription: method, formatSpecific: specific))
            }
            if item.isFolder {
                if item.fileType == Array("fdrp".utf8), item.creator == Array("MACS".utf8) { specific["directoryHardLink"] = String(item.special) }
                append(path, kind: .directory, size: 0, packed: 0, date: item.modificationDate,
                       mode: item.fileMode & 0o7777 == 0 ? nil : item.fileMode & 0o7777, method: "HFS+ (stored)")
                try walk(catalog, limits: limits, folderID: item.nodeID, components: path, depth: depth + 1, entries: &entries, visited: &visited)
                continue
            }
            var target = item
            if item.fileType == Array("hlnk".utf8), item.creator == Array("hfs+".utf8) {
                specific["hardLink"] = String(item.special)
                if let inode = catalog.inodes[item.special] { target = inode } else { specific["danglingHardLink"] = "true" }
            }
            let isSymlink = target.fileMode & 0o170000 == 0o120000
            let compressed = target.ownerFlags & 0x20 != 0
            if compressed { specific["hfsCompressed"] = "true" }
            if target.fileType.contains(where: { $0 != 0 }) {
                specific["macType"] = String(decoding: target.fileType.map { $0 < 0x20 || $0 > 0x7E ? 0x3F : $0 }, as: UTF8.self)
                specific["macCreator"] = String(decoding: target.creator.map { $0 < 0x20 || $0 > 0x7E ? 0x3F : $0 }, as: UTF8.self)
            }
            if isSymlink { specific["linkTargetStoredAsData"] = "true" }
            let dataSize = target.dataFork?.logicalSize ?? 0
            try Checked.size(dataSize, limit: limits.maxEntrySize)
            var method = "HFS+ (stored)"
            var size: UInt64? = dataSize, packedSize: UInt64? = dataSize
            if compressed {
                method = "HFS+ decmpfs"
                size = nil; packedSize = nil
                if case .inline(let bytes) = catalog.attributes[target.nodeID], let header = try? DecmpfsHeader(attribute: bytes) {
                    try Checked.size(header.uncompressedSize, limit: limits.maxEntrySize)
                    size = header.uncompressedSize
                    packedSize = header.usesResourceFork ? target.resourceFork?.logicalSize ?? 0 : UInt64(bytes.count - 16)
                    method = header.methodDescription
                    specific["decmpfsType"] = String(header.compressionType)
                }
            }
            append(path, kind: isSymlink ? .symlink : .file, size: size, packed: packedSize, date: target.modificationDate,
                   mode: target.fileMode & 0o7777, method: method)
            if let resource = target.resourceFork, resource.logicalSize > 0, !isSymlink, !compressed {
                try Checked.size(resource.logicalSize, limit: limits.maxEntrySize)
                specific["fork"] = "resource"
                append(path + ["..namedfork", "rsrc"], kind: .file, size: resource.logicalSize, packed: resource.logicalSize,
                       date: target.modificationDate, mode: target.fileMode & 0o7777, method: "HFS+ (stored)")
            }
        }
    }

    static func trace(_ source: any ByteSource, at baseOffset: UInt64, limits: ReadLimits) -> Tests.Trace {
        let counting = CallCountingByteSource(source)
        var trace = Tests.Trace()
        do {
            let volume = try CopyingHFSVolume(source: counting, baseOffset: baseOffset)
            var budget: UInt64 = 0, attributeBudget: UInt64 = 0
            trace.overflow = Tests.Outcome {
                try volume.loadOverflowExtents(limits: limits, budget: &budget)
                return [:]
            }
            if case .success = trace.overflow {
                trace.overflow = .success(volume.overflow.mapValues { $0.map { [$0.startBlock, $0.blockCount] } })
            }
            trace.items = Tests.Outcome { try volume.catalogItems(limits: limits, budget: &budget).map(\.row) }
            trace.attributes = Tests.Outcome { try volume.decmpfsAttributes(limits: limits, budget: &attributeBudget) }
            trace.budgets = [budget, attributeBudget]
        } catch { trace.header = String(describing: error) }
        trace.entries = Tests.Outcome {
            try CopyingHFSVolume(source: counting, baseOffset: baseOffset).entries(limits: limits).map { Tests.EntryRow($0) }
        }
        trace.reads = counting.readRanges
        trace.readCount = counting.readCount
        return trace
    }
}

// MARK: - 合成 volume

/// TN1150 の配置で作る、partition 表の無い HFS+ volume。
struct HFSVolumeBuilder {
    /// 葉 node に入れる record。
    typealias Node = [[UInt8]]
    typealias Extent = (start: UInt32, count: UInt32)

    struct Item {
        var units: [UInt16]
        var id: UInt32
        var parent: UInt32 = 2
        var isFolder = false
        var type: UInt32 = 0
        var creator: UInt32 = 0
        var special: UInt32 = 1
        var size: UInt64 = 0
        var resource: UInt64 = 0
        var ownerFlags: UInt8 = 0
        var date: UInt32 = 3_800_000_000
        var mode: UInt16 = 0o100644
        /// key の末尾に足す 0 の数。奇数なら data の前にもう 1 byte 入る。
        var keyPadding = 0

        static func folder(_ name: String, id: UInt32, parent: UInt32 = 2, type: UInt32 = 0, creator: UInt32 = 0, special: UInt32 = 0,
                           mode: UInt16 = 0o040755) -> Item {
            Item(units: Array(name.utf16), id: id, parent: parent, isFolder: true, type: type, creator: creator, special: special, mode: mode)
        }

        static func file(_ name: String, id: UInt32, parent: UInt32 = 2, type: UInt32 = 0, creator: UInt32 = 0, special: UInt32 = 1,
                         size: UInt64 = 0, resource: UInt64 = 0, ownerFlags: UInt8 = 0, date: UInt32 = 3_800_000_000,
                         mode: UInt16 = 0o100644) -> Item {
            Item(units: Array(name.utf16), id: id, parent: parent, type: type, creator: creator, special: special, size: size,
                 resource: resource, ownerFlags: ownerFlags, date: date, mode: mode)
        }

        var record: [UInt8] {
            var record = HFSVolumeBuilder.catalogKey(parent: parent, units: units, padding: keyPadding)
            var data = [UInt8](repeating: 0, count: isFolder ? 88 : 248)
            func put<T: FixedWidthInteger>(_ value: T, at offset: Int) {
                data.replaceSubrange(offset..<(offset + MemoryLayout<T>.size), with: HFSVolumeBuilder.bigEndian(value))
            }
            put(UInt16(isFolder ? 1 : 2), at: 0)
            put(id, at: 8)
            put(date, at: 12)
            put(date, at: 16)
            data[41] = ownerFlags
            put(mode, at: 42)
            put(special, at: 44)
            put(type, at: 48)
            put(creator, at: 52)
            if !isFolder {
                // 本文は volume の先頭 block（0 埋めの boot block）を指す。
                for (offset, size) in [(88, size), (168, resource)] where size > 0 {
                    put(size, at: offset)
                    put(UInt32(1), at: offset + 12)
                    put(UInt32(1), at: offset + 20)
                }
            }
            record += data
            return record
        }
    }

    var nodeSize = 4_096
    var blockSize = 4_096
    var catalog: [Node]
    var attributes: [Node] = []
    var extents: [Node] = []
    /// catalog の file を 1 block おきに置き、9 個目からの extent を extents overflow file に書く。
    var scattersCatalog = false

    init(catalog: [Node]) { self.catalog = catalog }

    static func bigEndian<T: FixedWidthInteger>(_ value: T) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }

    static func catalogKey(parent: UInt32, units: [UInt16], padding: Int = 0) -> [UInt8] {
        var key = bigEndian(UInt16(6 + units.count * 2 + padding))
        key += bigEndian(parent)
        key += bigEndian(UInt16(units.count))
        for unit in units { key += bigEndian(unit) }
        key += [UInt8](repeating: 0, count: padding + padding % 2)
        return key
    }

    static func thread(id: UInt32, parent: UInt32, units: [UInt16]) -> [UInt8] {
        var record = catalogKey(parent: id, units: [])
        record += bigEndian(UInt32(3) << 16)
        record += bigEndian(parent)
        record += bigEndian(UInt16(units.count))
        for unit in units { record += bigEndian(unit) }
        return record
    }

    static func attribute(file: UInt32, name: String, startBlock: UInt32 = 0, type: UInt32 = 0x10, keyPadding: Int = 0, payload: [UInt8]) -> [UInt8] {
        let units = Array(name.utf16)
        var record = bigEndian(UInt16(12 + units.count * 2 + keyPadding))
        record += [0, 0]
        record += bigEndian(file)
        record += bigEndian(startBlock)
        record += bigEndian(UInt16(units.count))
        for unit in units { record += bigEndian(unit) }
        record += [UInt8](repeating: 0, count: keyPadding + keyPadding % 2)
        record += bigEndian(type)
        if type == 0x10 {
            record += [UInt8](repeating: 0, count: 8)
            record += bigEndian(UInt32(payload.count))
        } else {
            record += [0, 0, 0, 0]
        }
        record += payload
        if record.count % 2 == 1 { record.append(0) }
        return record
    }

    static func extent(file: UInt32, forkType: UInt8, start: UInt32, extents: [Extent]) -> [UInt8] {
        var record: [UInt8] = [0, 10, forkType, 0]
        record += bigEndian(file)
        record += bigEndian(start)
        for index in 0..<8 {
            let extent = index < extents.count ? extents[index] : (start: 0, count: 0)
            record += bigEndian(extent.start)
            record += bigEndian(extent.count)
        }
        return record
    }

    /// record を順に、入るだけ葉 node に詰める。
    static func leaves(_ records: [[UInt8]], nodeSize: Int) -> [Node] {
        var nodes: [Node] = [], used = nodeSize
        for record in records {
            if used + record.count + 2 > nodeSize {
                nodes.append([])
                used = 16
            }
            nodes[nodes.count - 1].append(record)
            used += record.count + 2
        }
        return nodes
    }

    /// header node と、鎖でつないだ葉 node。
    private func tree(_ nodes: [Node]) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: (nodes.count + 1) * nodeSize)
        func put<T: FixedWidthInteger>(_ value: T, at offset: Int) {
            bytes.replaceSubrange(offset..<(offset + MemoryLayout<T>.size), with: Self.bigEndian(value))
        }
        let first = UInt32(nodes.isEmpty ? 0 : 1)
        bytes[8] = 1
        put(UInt16(3), at: 10)
        put(UInt16(nodes.isEmpty ? 0 : 1), at: 14)
        put(first, at: 16)
        put(first, at: 24)
        put(UInt32(nodes.count), at: 28)
        put(UInt16(nodeSize), at: 32)
        put(UInt32(nodes.count + 1), at: 36)
        for (index, node) in nodes.enumerated() {
            let start = (index + 1) * nodeSize
            put(UInt32(index + 1 == nodes.count ? 0 : index + 2), at: start)
            put(UInt32(index), at: start + 4)
            bytes[start + 8] = 0xFF
            bytes[start + 9] = 1
            put(UInt16(node.count), at: start + 10)
            var offset = 14
            for (position, record) in node.enumerated() {
                put(UInt16(offset), at: start + nodeSize - 2 * (position + 1))
                bytes.replaceSubrange((start + offset)..<(start + offset + record.count), with: record)
                offset += record.count
            }
            precondition(offset + 2 * (node.count + 1) <= nodeSize)
            put(UInt16(offset), at: start + nodeSize - 2 * (node.count + 1))
        }
        return bytes
    }

    func data() -> Data {
        precondition(nodeSize % blockSize == 0)
        var bytes = [UInt8](repeating: 0, count: (1_536 + blockSize - 1) / blockSize * blockSize)
        func place(_ file: [UInt8], scattered: Bool) -> [Extent] {
            let start = UInt32(bytes.count / blockSize), count = file.count / blockSize
            guard scattered else {
                bytes += file
                return [(start: start, count: UInt32(count))]
            }
            var extents: [Extent] = []
            for index in 0..<count {
                extents.append((start: UInt32(bytes.count / blockSize), count: 1))
                bytes += file[(index * blockSize)..<((index + 1) * blockSize)]
                bytes += [UInt8](repeating: 0xAA, count: blockSize)
            }
            return extents
        }
        func put<T: FixedWidthInteger>(_ value: T, at offset: Int) {
            bytes.replaceSubrange(offset..<(offset + MemoryLayout<T>.size), with: Self.bigEndian(value))
        }
        func putFork(_ file: [UInt8], _ extents: [Extent], at offset: Int) {
            put(UInt64(file.count), at: offset)
            put(UInt32(file.count / blockSize), at: offset + 12)
            for (index, extent) in extents.prefix(8).enumerated() {
                put(extent.start, at: offset + 16 + index * 8)
                put(extent.count, at: offset + 20 + index * 8)
            }
        }
        let catalogFile = tree(catalog)
        let catalogExtents = place(catalogFile, scattered: scattersCatalog)
        putFork(catalogFile, catalogExtents, at: 1_024 + 272)
        var records: [[UInt8]] = []
        for start in stride(from: 8, to: catalogExtents.count, by: 8) {
            let group = Array(catalogExtents[start..<min(start + 8, catalogExtents.count)])
            records.append(Self.extent(file: 4, forkType: 0, start: UInt32(start), extents: group))
        }
        let overflow = Self.leaves(records, nodeSize: nodeSize) + extents
        if !overflow.isEmpty {
            let file = tree(overflow)
            putFork(file, place(file, scattered: false), at: 1_024 + 192)
        }
        if !attributes.isEmpty {
            let file = tree(attributes)
            putFork(file, place(file, scattered: false), at: 1_024 + 352)
        }
        put(UInt16(0x482B), at: 1_024)
        put(UInt16(4), at: 1_026)
        put(UInt32(blockSize), at: 1_024 + 40)
        put(UInt32(bytes.count / blockSize), at: 1_024 + 44)
        return Data(bytes)
    }
}
