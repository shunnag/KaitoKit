// CAB の folder の展開を、統合する前の二つの復号器の写し（このファイルの末尾）と比べる。比べるのは read 一回ごとの byte 数、
// 中身、誤り、入力の読み出しの範囲と順序で、誤りまでに返した byte も含む。
// KAITOKIT_CAB_DECODE_PROBE=1 で、方式ごとの読み出しの時間と確保の回数を `KAITOKIT-PROBE` 行で出す。
// KAITOKIT_CAB_DECODE_PROBE_DIR=<dir> は、同じ cabinet を外の道具で測るために書き出す（どちらも無ければ skip）。
import Foundation
@testable import KaitoKit
import Synchronization
import XCTest
import zlib

final class CabFolderDecoderDifferentialTests: XCTestCase {
    // MARK: - cabinet

    /// 書き換えて組み立て直せる cabinet。予約領域と前後の cabinet の名前は持たない。
    private struct Cabinet {
        struct Block {
            var payload: Data
            var size: Int
            /// nil なら組み立てる時に計算する。
            var checksum: UInt32?
        }
        struct Folder {
            var type: UInt16
            var blocks: [Block]
        }
        struct File {
            var name: String
            var folder: Int
            var offset: Int
            var size: Int
        }
        var folders: [Folder]
        var files: [File]

        init(folders: [Folder], files: [File]) { self.folders = folders; self.files = files }

        init(parsing data: Data) throws {
            let layout = try Layout(DataByteSource(data))
            let bytes = [UInt8](data)
            folders = zip(layout.folders, layout.blocks).map { folder, blocks in
                Folder(type: folder.typeCompress, blocks: blocks.map {
                    Block(payload: Data(bytes[Int($0.dataOffset)..<(Int($0.dataOffset) + Int($0.compressedSize))]),
                          size: Int($0.uncompressedSize), checksum: $0.checksum)
                })
            }
            files = layout.files.enumerated().map { index, file in
                File(name: "file\(index)", folder: Int(file.folderIndex), offset: Int(file.folderOffset), size: Int(file.size))
            }
        }

        var data: Data {
            var table: [UInt8] = []
            for file in files {
                table.appendLittleEndian(UInt32(file.size))
                table.appendLittleEndian(UInt32(file.offset))
                table.appendLittleEndian(UInt16(file.folder))
                table.appendLittleEndian(UInt16(0x5A21))
                table.appendLittleEndian(UInt16(0x6000))
                table.appendLittleEndian(UInt16(0x20))
                table += file.name.utf8
                table.append(0)
            }
            let filesOffset = 36 + folders.count * 8
            var records: [UInt8] = [], body: [UInt8] = []
            for folder in folders {
                records.appendLittleEndian(UInt32(filesOffset + table.count + body.count))
                records.appendLittleEndian(UInt16(folder.blocks.count))
                records.appendLittleEndian(folder.type)
                for block in folder.blocks {
                    var header: [UInt8] = []
                    header.appendLittleEndian(UInt32(0))
                    header.appendLittleEndian(UInt16(block.payload.count))
                    header.appendLittleEndian(UInt16(block.size))
                    let checksum = block.checksum ?? (try! CabDataBlock(header, dataOffset: 0)).computedChecksum([UInt8](block.payload))
                    body.appendLittleEndian(checksum)
                    body += header[4...]
                    body += block.payload
                }
            }
            var header = Array("MSCF".utf8) + [0, 0, 0, 0]
            header.appendLittleEndian(UInt32(filesOffset + table.count + body.count))
            header.appendLittleEndian(UInt32(0))
            header.appendLittleEndian(UInt32(filesOffset))
            header.appendLittleEndian(UInt32(0))
            header += [3, 1]
            header.appendLittleEndian(UInt16(folders.count))
            header.appendLittleEndian(UInt16(files.count))
            header += [UInt8](repeating: 0, count: 6)
            return Data(header + records + table + body)
        }
    }

    /// 本体と同じ構造体で読んだ割付け。写しの復号器に渡す。
    private struct Layout {
        var folders: [CabFolder] = []
        var files: [CabFile] = []
        var blocks: [[CabDataBlock]] = []
        let hasNextCabinet: Bool

        init(_ source: any ByteSource) throws {
            let bytes = try readByteRange(source: source, offset: 0, count: Checked.toInt(source.length))
            let header = try CabHeader(Array(bytes[..<36]))
            var offset = 36, folderReserve = 0, dataReserve = 0
            if header.flags & 4 != 0 {
                folderReserve = Int(bytes[38]); dataReserve = Int(bytes[39])
                offset += 4 + Int(LittleEndian.uint16(bytes, at: 36))
            }
            for flag: UInt16 in [1, 2] where header.flags & flag != 0 {
                for _ in 0..<2 { offset = try XCTUnwrap(bytes[offset...].firstIndex(of: 0)) + 1 }
            }
            hasNextCabinet = header.flags & 2 != 0
            for _ in 0..<header.folderCount {
                let folder = CabFolder(Array(bytes[offset..<(offset + 8)]))
                offset += 8 + folderReserve
                var position = Int(folder.dataOffset), size: UInt64 = 0, list: [CabDataBlock] = []
                for _ in 0..<folder.blockCount {
                    let block = try CabDataBlock(Array(bytes[position..<(position + 8)]), dataOffset: UInt64(position + 8 + dataReserve), folderOffset: size)
                    position += 8 + dataReserve + Int(block.compressedSize)
                    size += UInt64(block.uncompressedSize)
                    list.append(block)
                }
                folders.append(folder); blocks.append(list)
            }
            offset = Int(header.filesOffset)
            for _ in 0..<header.fileCount {
                let end = try XCTUnwrap(bytes[(offset + 16)...].firstIndex(of: 0))
                files.append(CabFile(Array(bytes[offset..<(offset + 16)]), name: Array(bytes[(offset + 16)..<end])))
                offset = end + 1
            }
        }
    }

    // MARK: - 比較

    /// 読み出しの範囲を記録する入力。`failing` に触れる読み出しは誤りになり、一回に `maximum` byte までしか返さない。
    private final class RecordingSource: ByteSource {
        struct State {
            var failing: Range<UInt64>?
            var maximum = Int.max
            var ranges: [Range<UInt64>] = []
        }
        private let base: DataByteSource
        let state = Mutex(State())
        init(_ data: Data) { base = DataByteSource(data) }
        var length: UInt64 { base.length }
        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            let maximum = try state.withLock { state in
                let range = offset..<(offset + UInt64(buffer.count))
                state.ranges.append(range)
                if let failing = state.failing, failing.overlaps(range) { throw KaitoError.io(5) }
                return state.maximum
            }
            return try base.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer.prefix(maximum)), at: offset)
        }
    }

    /// 入力の条件。open の後に効かせる。
    private struct Fault {
        var failing: Range<UInt64>?
        var maximum = Int.max
    }

    private struct Outcome: Equatable {
        var bytes = Data()
        var counts: [Int] = []
        var error: String?
    }

    /// 一つの cabinet を読む順序。`reads` は一つの entry を読む回数の上限で、途中でやめた後の読み飛ばしを試す。
    private struct Plan {
        let order: [Int]
        let buffer: Int
        var reads = Int.max
    }

    private func outcomes(_ plan: Plan, _ stream: (Int) throws -> EntryStream) -> [Outcome] {
        var bytes = [UInt8](repeating: 0, count: plan.buffer)
        return plan.order.map { index in
            var outcome = Outcome()
            do {
                let stream = try stream(index)
                while outcome.counts.count < plan.reads {
                    let count = try bytes.withUnsafeMutableBytes { try stream.read(into: $0) }
                    if count == 0 { break }
                    outcome.counts.append(count)
                    outcome.bytes.append(contentsOf: bytes.prefix(count))
                }
            } catch { outcome.error = String(describing: error) }
            return outcome
        }
    }

    private func plans(_ count: Int, buffers: [Int]) -> [Plan] {
        let forward = Array(0..<count)
        return buffers.map { Plan(order: forward + forward.reversed(), buffer: $0) }
            + [Plan(order: forward + forward, buffer: 97, reads: 2), Plan(order: forward.reversed() + forward, buffer: 32_768, reads: 1)]
    }

    /// 開けない cabinet は比べず false を返す。
    @discardableResult
    private func compare(_ data: Data, buffers: [Int] = [4_093, 1 << 17], fault: Fault = Fault(), _ label: String,
                         file: StaticString = #filePath, line: UInt = #line) throws -> [Outcome]? {
        let subject = RecordingSource(data), reference = RecordingSource(data)
        guard (try? CabReader(source: subject, options: ReaderOptions())) != nil else { return nil }
        let layout = try Layout(DataByteSource(data))
        var last: [Outcome] = []
        for plan in plans(layout.files.count, buffers: buffers) {
            let name = "\(label) buffer=\(plan.buffer) reads=\(plan.reads)"
            subject.state.withLock { $0 = RecordingSource.State() }
            let reader = try CabReader(source: subject, options: ReaderOptions())
            for source in [subject, reference] {
                source.state.withLock { $0 = RecordingSource.State(failing: fault.failing, maximum: fault.maximum) }
            }
            let actual = outcomes(plan) { try reader.stream(for: reader.entries[$0], limits: ReadLimits()) }
            let folders = ReferenceFolders(layout: layout, source: reference)
            let expected = outcomes(plan) { try folders.stream($0) }
            XCTAssertEqual(actual.map(\.error), expected.map(\.error), name, file: file, line: line)
            XCTAssertEqual(actual.map(\.counts), expected.map(\.counts), name, file: file, line: line)
            XCTAssertTrue(actual.map(\.bytes) == expected.map(\.bytes), name, file: file, line: line)
            XCTAssertEqual(subject.state.withLock { $0.ranges }, reference.state.withLock { $0.ranges }, name, file: file, line: line)
            if plan.reads == .max { last = Array(expected.prefix(layout.files.count)) }
        }
        return last
    }

    // MARK: - fixture

    private static func fixtures() throws -> [(name: String, data: Data)] {
        var fixtures: [(name: String, data: Data)] = []
        for name in ["stored", "mszip", "reserve", "next", "multiblock", "utf8", "quantum"] {
            fixtures.append((name: name, data: try TestFixtures.base64("container/cab-\(name).cab")))
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: TestFixtures.url("cab-lzx").path).filter { $0.hasSuffix(".cab.b64") }
        XCTAssertEqual(names.count, 14)
        for name in names.sorted() {
            fixtures.append((name: "lzx-" + name.dropLast(8), data: try TestFixtures.base64("cab-lzx/" + name.dropLast(4))))
        }
        return fixtures
    }

    /// 保存方式の、大きさの違う block の列。file は block の境界と重なったり、またいだり、空だったりする。
    private static func storedCabinet() -> Cabinet {
        var random = ZipDeterministicRandom(state: 0x4341_4220)
        let sizes = [1, 700, 32_768, 5, 0, 0, 1_000, 32_768, 3]
        let blocks = sizes.map { size in
            Cabinet.Block(payload: Data((0..<size).map { _ in UInt8(random.next(256)) }), size: size)
        }
        let files = [(0, 1), (1, 700), (0, 20_000), (20_000, 0), (30_000, 10_000), (33_469, 5), (33_474, 1_000), (40_000, 27_242), (67_242, 3)]
        return Cabinet(folders: [Cabinet.Folder(type: 0, blocks: blocks)], files: files.enumerated().map { index, file in
            Cabinet.File(name: "stored\(index)", folder: 0, offset: file.0, size: file.1)
        })
    }

    /// MSZIP の短い block の列。block をまたぐ match は、履歴を戻せなければ展開できない。
    private static func shortMSZIPCabinet() throws -> Cabinet {
        try mszipCabinet(sizes: [100, 5_000, 1, 32_768, 20_000, 20_000, 32_768, 9_000]) { total in
            [(0, 100), (90, 5_100), (5_100, 1), (30_000, 40_000), (total - 9_000, 9_000), (0, total)]
        }
    }

    private static func mszipCabinet(sizes: [Int], files: (Int) -> [(Int, Int)]) throws -> Cabinet {
        let phrase = Data("the quick brown fox jumps over the lazy dog. ".utf8)
        var plain = Data()
        while plain.count < 120_000 { plain += phrase + Data(String(plain.count).utf8) }
        var blocks: [Cabinet.Block] = [], offset = 0
        for size in sizes {
            let dictionary = plain[max(0, offset - 32_768)..<offset]
            blocks.append(Cabinet.Block(payload: try mszip(plain[offset..<(offset + size)], dictionary: dictionary), size: size))
            offset += size
        }
        return Cabinet(folders: [Cabinet.Folder(type: 1, blocks: blocks)], files: files(offset).enumerated().map { index, file in
            Cabinet.File(name: "mszip\(index)", folder: 0, offset: file.0, size: file.1)
        })
    }

    private static func mszip(_ plain: Data, dictionary: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit2_(&stream, 9, Z_DEFLATED, -MAX_WBITS, 9, Z_DEFAULT_STRATEGY, ZLIB_VERSION,
                            Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw KaitoError.malformed("deflateInit2") }
        defer { deflateEnd(&stream) }
        if !dictionary.isEmpty {
            let status = [UInt8](dictionary).withUnsafeBufferPointer { deflateSetDictionary(&stream, $0.baseAddress, uInt($0.count)) }
            guard status == Z_OK else { throw KaitoError.malformed("deflateSetDictionary") }
        }
        var input = [UInt8](plain), output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(plain.count))) + 64)
        let status = input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                stream.next_in = source.baseAddress; stream.avail_in = uInt(source.count)
                stream.next_out = destination.baseAddress; stream.avail_out = uInt(destination.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { throw KaitoError.malformed("deflate") }
        return Data([0x43, 0x4B]) + Data(output.prefix(Int(stream.total_out)))
    }

    /// 組み立て直せる cabinet。四つの方式がそろう。
    private static func cabinets() throws -> [(name: String, cabinet: Cabinet)] {
        var cabinets = [(name: "built-stored", cabinet: storedCabinet()), (name: "built-mszip", cabinet: try shortMSZIPCabinet())]
        for (name, data) in try fixtures() where ["mszip", "multiblock", "quantum", "lzx-verbatim-w15", "lzx-mixed-blocks", "lzx-raw-w17"].contains(name) {
            cabinets.append((name: name, cabinet: try Cabinet(parsing: data)))
        }
        return cabinets
    }

    func testEveryFixtureMatchesTheFormerDecoders() throws {
        for (name, data) in try Self.fixtures() {
            // 1 byte ずつの読み出しは 2 MiB の fixture では行わない。
            let outcomes = try XCTUnwrap(compare(data, buffers: data.count < 40_000 && name != "lzx-slots-w21" ? [1, 7, 4_093, 32_768, 1 << 17] : [4_093, 1 << 17], name))
            XCTAssertTrue(outcomes.allSatisfy { $0.error == nil }, name)
        }
        for (name, cabinet) in try Self.cabinets() {
            let outcomes = try XCTUnwrap(compare(cabinet.data, buffers: [1, 7, 4_093, 32_768, 1 << 17], name))
            XCTAssertTrue(outcomes.allSatisfy { $0.error == nil }, name)
        }
    }

    // MARK: - 壊れた block

    private static func flip(_ data: inout Data, _ position: Int, _ mask: UInt8 = 0x04) {
        guard !data.isEmpty else { return }
        data[data.startIndex + min(position, data.count - 1)] ^= mask
    }

    private typealias Mutation = (name: String, apply: (inout Cabinet.Block) -> Void)

    /// block 一つの壊し方。checksum を残す・直す・無くす（0 は検査しない）の別で、checksum と展開のどちらの誤りが出るかが変わる。
    private static func mutations() -> [Mutation] {
        var mutations: [Mutation] = [
            ("checksum", { $0.checksum = ($0.checksum ?? 1) ^ 0x80 | 1 }),
            // 4 byte 離れた同じ bit の反転は、XOR の検査値を変えない。
            ("canceling", { Self.flip(&$0.payload, $0.payload.count / 2); Self.flip(&$0.payload, $0.payload.count / 2 + 4) }),
            ("signature", { Self.flip(&$0.payload, 0); $0.checksum = nil }),
            ("empty payload", { $0.payload = Data(); $0.checksum = nil }),
            ("trailing byte", { $0.payload.append(0); $0.checksum = nil }),
            ("half", { $0.payload = $0.payload.prefix($0.payload.count / 2); $0.checksum = nil }),
        ]
        for position in [0.1, 0.5, 0.9, 1] {
            for (kept, checksum) in [("kept", nil), ("fixed", nil), ("zero", UInt32(0))] as [(String, UInt32?)] {
                mutations.append(("flip \(position) \(kept)", { block in
                    Self.flip(&block.payload, Int(Double(block.payload.count) * position))
                    if kept != "kept" { block.checksum = checksum }
                }))
            }
        }
        return mutations
    }

    func testDamagedBlocksMatchTheFormerDecoders() throws {
        var compared = 0, failed = 0
        for (name, cabinet) in try Self.cabinets() {
            var original = cabinet
            // 組み立てた cabinet の検査値も固定してから壊す。
            if name.hasPrefix("built") { original = try Cabinet(parsing: cabinet.data) }
            let count = original.folders[0].blocks.count
            for index in Set([0, count / 2, count - 1]).sorted() {
                for mutation in Self.mutations() {
                    var damaged = original
                    mutation.apply(&damaged.folders[0].blocks[index])
                    guard let outcomes = try compare(damaged.data, "\(name) block \(index) \(mutation.name)") else { continue }
                    compared += 1
                    if outcomes.contains(where: { $0.error != nil }) { failed += 1 }
                }
            }
        }
        // 比較が空回りしていないこと。
        XCTAssertGreaterThan(compared, 250)
        XCTAssertGreaterThan(failed, 150)
    }

    /// 最後の block だけが壊れていても、それと交差しない file は読める。
    func testDamagedLastBlockAffectsOnlyTheFilesThatNeedIt() throws {
        for (name, cabinet) in try Self.cabinets() {
            var damaged = cabinet
            let last = damaged.folders[0].blocks.count - 1
            Self.flip(&damaged.folders[0].blocks[last].payload, 3)
            damaged.folders[0].blocks[last].checksum = 1
            let end = damaged.folders[0].blocks.dropLast().reduce(0) { $0 + $1.size }
            let outcomes = try XCTUnwrap(compare(damaged.data, buffers: [7, 1 << 17], name))
            for (file, outcome) in zip(damaged.files, outcomes) {
                let isAffected = file.size > 0 && file.offset + file.size > end
                XCTAssertEqual(outcome.error != nil, isAffected, "\(name) \(file)")
            }
        }
    }

    /// 展開後が空の CFDATA の扱いは方式ごとに違う。保存方式は長さの不一致、MSZIP と Quantum は中身の誤り、LZX は読む前の拒否。
    func testEmptyFramesMatchTheFormerDecoders() throws {
        for (name, cabinet) in try Self.cabinets() {
            let count = cabinet.folders[0].blocks.count
            for index in Set([0, count / 2, count]).sorted() {
                for payload in [Data(), Data([1, 2, 3]), Data([0x43, 0x4B, 3, 0])] {
                    for checksum in [nil, UInt32(1)] {
                        var changed = cabinet
                        changed.folders[0].blocks.insert(Cabinet.Block(payload: payload, size: 0, checksum: checksum), at: index)
                        try compare(changed.data, "\(name) empty \(index) \(payload.count) \(String(describing: checksum))")
                    }
                }
            }
        }
    }

    /// 誤りの順序を値で固定する。LZX は空の frame を本文を読む前に拒み、他の方式は先に本文を読む。
    /// checksum は、file と交差する block だけを、展開の前に調べる。
    func testErrorPrecedence() throws {
        func outcome(_ cabinet: Cabinet, unreadableBlock index: Int? = nil) throws -> [Outcome] {
            let data = cabinet.data
            let block = try index.map { try Layout(DataByteSource(data)).blocks[0][$0] }
            let failing = block.map { $0.dataOffset..<($0.dataOffset + UInt64($0.compressedSize)) }
            return try XCTUnwrap(compare(data, fault: Fault(failing: failing), "precedence"))
        }
        let unreadable = String(describing: KaitoError.io(5))
        let cabinets = Dictionary(uniqueKeysWithValues: try Self.cabinets().map { ($0.name, $0.cabinet) })
        for (name, expected) in [("lzx-mixed-blocks", String(describing: KaitoError.malformed("cab LZX empty or split frame"))),
                                 ("multiblock", unreadable), ("quantum", unreadable), ("built-stored", unreadable)] {
            var cabinet = try XCTUnwrap(cabinets[name])
            cabinet.folders[0].blocks.insert(Cabinet.Block(payload: Data([1, 2, 3, 4]), size: 0), at: 0)
            XCTAssertEqual(try outcome(cabinet, unreadableBlock: 0)[0].error, expected, name)
        }
        for name in ["multiblock", "quantum", "lzx-verbatim-w15"] {
            var cabinet = try XCTUnwrap(cabinets[name])
            let count = cabinet.folders[0].blocks.count, size = cabinet.folders[0].blocks[0].size
            // 先頭の block の検査値だけが違う。先頭と交差しない file には影響しない。
            cabinet.folders[0].blocks[0].checksum = 1
            cabinet.files = [Cabinet.File(name: "first", folder: 0, offset: 0, size: 1),
                             Cabinet.File(name: "second", folder: 0, offset: size, size: 1)]
            XCTAssertGreaterThan(count, 1)
            var outcomes = try outcome(cabinet)
            XCTAssertEqual(outcomes.map(\.error), [String(describing: KaitoError.checksumMismatch(entry: 0)), nil], name)
            // 検査値も中身も違えば検査値の誤り。中身だけなら展開の誤り。
            cabinet.folders[0].blocks[0].payload = Data(count: 200)
            outcomes = try outcome(cabinet)
            XCTAssertEqual(outcomes[0].error, String(describing: KaitoError.checksumMismatch(entry: 0)), name)
            XCTAssertNotNil(outcomes[1].error, name)
            XCTAssertNotEqual(outcomes[1].error, String(describing: KaitoError.checksumMismatch(entry: 1)), name)
        }
    }

    /// 入力が短く返すとき、途中で終わるとき、一つの block だけ読めないとき。
    func testSourceFaultsMatchTheFormerDecoders() throws {
        for (name, cabinet) in try Self.cabinets() {
            let data = cabinet.data
            try compare(data, fault: Fault(maximum: 777), "\(name) short reads")
            let blocks = try Layout(DataByteSource(data)).blocks[0]
            for index in Set([0, blocks.count / 2, blocks.count - 1]).sorted() where blocks[index].compressedSize > 0 {
                let block = blocks[index], end = block.dataOffset + UInt64(block.compressedSize)
                try compare(data, fault: Fault(failing: (end - 1)..<end, maximum: 1_000), "\(name) unreadable \(index)")
            }
            try compare(data, fault: Fault(maximum: 0), "\(name) no bytes")
        }
    }

    // MARK: - 計測

    /// 同じ CFDATA の列を指す folder を並べる。展開は folder ごとに先頭からやり直す。
    private static func probeCabinets() throws -> [(name: String, data: Data, bytes: Int)] {
        var cabinets = Dictionary(uniqueKeysWithValues: try cabinets().map { ($0.name, $0.cabinet) })
        cabinets["lzx-slots-w21"] = try Cabinet(parsing: TestFixtures.base64("cab-lzx/slots-w21.cab"))
        // 7-Zip は、重なる file や、途中に 32 KiB より短い MSZIP の block がある cabinet を受け付けない。
        cabinets["mszip-text"] = try mszipCabinet(sizes: [32_768, 32_768, 32_768, 9_000]) { [(0, $0)] }
        var random = ZipDeterministicRandom(state: 0x5052_4F42)
        let blocks = (0..<128).map { _ in
            Cabinet.Block(payload: Data((0..<32_768).map { _ in UInt8(random.next(256)) }), size: 32_768)
        }
        cabinets["stored"] = Cabinet(folders: [Cabinet.Folder(type: 0, blocks: blocks)],
                                     files: [Cabinet.File(name: "stored", folder: 0, offset: 0, size: 128 * 32_768)])
        return try [("stored", 32), ("multiblock", 200), ("mszip-text", 200), ("quantum", 500), ("lzx-verbatim-w15", 200),
                    ("lzx-slots-w21", 16)].map { name, count in
            var cabinet = try XCTUnwrap(cabinets[name])
            let folder = cabinet.folders[0], files = cabinet.files
            cabinet.folders = Array(repeating: folder, count: count)
            cabinet.files = (0..<count).flatMap { index in
                files.enumerated().map { Cabinet.File(name: "\(index)/\($0.offset)", folder: index, offset: $0.element.offset, size: $0.element.size) }
            }
            return (name: name, data: cabinet.data, bytes: cabinet.files.reduce(0) { $0 + $1.size })
        }
    }

    func testDecodeProbe() throws {
        guard ProcessInfo.processInfo.environment["KAITOKIT_CAB_DECODE_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_CAB_DECODE_PROBE=1 to measure CAB folders; run in release")
        }
        for (name, data, bytes) in try Self.probeCabinets() {
            for buffer in [4_096, 1 << 20] {
                let storage = UnsafeMutableRawBufferPointer.allocate(byteCount: buffer, alignment: 16_384)
                defer { storage.deallocate() }
                let reader = try ArchiveReader.open(data: data)
                func readEverything() throws {
                    var total = 0
                    for entry in reader.entries {
                        let stream = try reader.stream(entry)
                        while true {
                            let count = try stream.read(into: storage)
                            if count == 0 { break }
                            total += count
                        }
                    }
                    XCTAssertEqual(total, bytes, name)
                }
                // 最初の一回は暖機を兼ねて、確保の回数だけを数える。
                let allocations = try AllocationCounter.count { try readEverything() }
                var samples: [Double] = []
                for _ in 0..<9 {
                    let start = ContinuousClock.now
                    try readEverything()
                    let parts = start.duration(to: .now).components
                    samples.append(Double(parts.seconds) * 1e3 + Double(parts.attoseconds) / 1e15)
                }
                samples.sort()
                print("KAITOKIT-PROBE\tcab-decode\t\(name)\tbuffer\t\(buffer)\tms\t"
                    + String(format: "%.3f\tmin\t%.3f", samples[samples.count / 2], samples[0])
                    + "\tallocations\t\(allocations)\tbytes\t\(bytes)")
            }
        }
    }

    func testWriteProbeArchives() throws {
        guard let path = ProcessInfo.processInfo.environment["KAITOKIT_CAB_DECODE_PROBE_DIR"] else {
            throw XCTSkip("set KAITOKIT_CAB_DECODE_PROBE_DIR to write the probe archives")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, data, _) in try Self.probeCabinets() {
            let url = directory.appendingPathComponent("\(name).cab")
            try data.write(to: url)
            print("KAITOKIT-PROBE\tcab-decode\tarchive\t\(url.path)")
        }
    }

    // MARK: - 統合前の復号器

    /// `CabReader` の solid coordinator と同じ順序で、写しの復号器を folder ごとに使い回す。
    private final class ReferenceFolders {
        private let layout: Layout
        private let source: any ByteSource
        private var decoder: (any ReferenceFolderDecoder)?
        private var activeFolder: Int?

        init(layout: Layout, source: any ByteSource) { self.layout = layout; self.source = source }

        func stream(_ index: Int) throws -> EntryStream {
            let file = layout.files[index], folder = Int(file.folderIndex)
            if activeFolder != folder { decoder = nil; activeFolder = folder }
            if file.size > 0, decoder == nil || file.folderOffset < decoder!.position {
                decoder = nil
                decoder = try makeDecoder(folder)
            }
            return try EntryStream(decompressor: ReferenceRange(folders: self, offset: file.folderOffset, end: file.folderOffset + file.size, entryIndex: index),
                                   length: file.size, expectedCRC32: nil, entryIndex: index, limits: ReadLimits())
        }

        private func makeDecoder(_ index: Int) throws -> any ReferenceFolderDecoder {
            let folder = layout.folders[index], blocks = layout.blocks[index]
            let limit = ReadLimits().maxDictionarySize
            guard folder.method == 3 else {
                return ReferenceBlockDecompressor(source: source, blocks: blocks, stored: folder.method == 0,
                                                  quantum: folder.method == 2 ? try QuantumDecoder(windowBits: folder.windowBits) : nil)
            }
            return try ReferenceLZXDecompressor(
                source: source, blocks: blocks, windowBits: folder.windowBits, outputSize: blocks.reduce(0) { $0 + UInt64($1.uncompressedSize) },
                dictionarySizeLimit: limit,
                folderContinues: blocks.last?.uncompressedSize == 0 || (layout.hasNextCabinet && index == layout.folders.count - 1))
        }

        func read(offset: UInt64, end: UInt64, entryIndex: Int, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            guard offset < end, !buffer.isEmpty else { return 0 }
            guard let decoder else { throw KaitoError.malformed("cab folder decoder is unavailable") }
            do {
                try decoder.skip(to: offset, entryIndex: entryIndex)
                let count = Int(min(UInt64(buffer.count), end - offset))
                return try decoder.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<count]), entryIndex: entryIndex)
            } catch {
                self.decoder = nil
                throw error
            }
        }
    }

    private final class ReferenceRange: Decompressor {
        private let folders: ReferenceFolders
        private let end: UInt64
        private let entryIndex: Int
        private var offset: UInt64

        init(folders: ReferenceFolders, offset: UInt64, end: UInt64, entryIndex: Int) {
            self.folders = folders; self.offset = offset; self.end = end; self.entryIndex = entryIndex
        }
        var isFinished: Bool { offset == end }
        func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            let count = try folders.read(offset: offset, end: end, entryIndex: entryIndex, into: buffer)
            offset += UInt64(count)
            return count
        }
    }
}

private protocol ReferenceFolderDecoder: AnyObject {
    var position: UInt64 { get }
    func skip(to offset: UInt64, entryIndex: Int) throws
    func read(into buffer: UnsafeMutableRawBufferPointer, entryIndex: Int) throws -> Int
}

/// 保存・MSZIP・Quantum の、統合前の復号器（CabBlockDecompressor）の写し。
private final class ReferenceBlockDecompressor: ReferenceFolderDecoder {
    /// DEFLATE の参照窓（32 KiB）。MSZIP の CFDATA 1 個の展開後上限も同じ大きさ。
    private static let historyWindowSize = 32 * 1_024
    /// MSZIP の各 CFDATA が DEFLATE 本体の前に置く signature "CK"。
    private static let blockSignature: [UInt8] = [0x43, 0x4b]

    private let source: any ByteSource
    private let blocks: [CabDataBlock]
    private let quantum: QuantumDecoder?
    private let stored: Bool
    private var blockIndex = 0
    private var loadedBlock: Int?
    private var checksumVerified = false
    private var history: [UInt8] = []
    private var input: [UInt8] = []
    // 宣言超過を検出する余分な 1 byte を足す（inflateBlock の avail_out）。
    private var output = [UInt8](repeating: 0, count: ReferenceBlockDecompressor.historyWindowSize + 1)
    private var outputOffset = 0, outputEnd = 0
    private var stream = z_stream()
    private var streamWasInitialized = false
    private(set) var position: UInt64 = 0

    init(source: any ByteSource, blocks: [CabDataBlock], stored: Bool, quantum: QuantumDecoder?) {
        self.source = source; self.blocks = blocks; self.stored = stored
        self.quantum = quantum
        input.reserveCapacity(Int(UInt16.max))
        if !stored && quantum == nil { history.reserveCapacity(Self.historyWindowSize) }
    }

    deinit {
        if streamWasInitialized { _ = inflateEnd(&stream) }
    }

    func skip(to offset: UInt64, entryIndex: Int) throws {
        guard offset >= position else { throw KaitoError.malformed("cab folder decoder cannot rewind") }
        if stored, offset > position {
            // 保存方式には辞書がない。二分探索で飛ばし、定容量・多数ファイルの実測で見えた再走査を避ける。
            var lower = 0, upper = blocks.count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                let end = try Checked.add(blocks[middle].folderOffset, UInt64(blocks[middle].uncompressedSize))
                if end <= offset { lower = middle + 1 } else { upper = middle }
            }
            if loadedBlock == lower {
                outputOffset = try Checked.toInt(Checked.sub(offset, blocks[lower].folderOffset))
                position = offset
                return
            }
            blockIndex = lower; loadedBlock = nil
            outputOffset = 0; outputEnd = 0
            position = lower < blocks.count ? blocks[lower].folderOffset : offset
        }
        while position < offset {
            if outputOffset == outputEnd {
                guard blockIndex < blocks.count else { throw KaitoError.truncated }
                let block = blocks[blockIndex]
                let end = try Checked.add(block.folderOffset, UInt64(block.uncompressedSize))
                try loadBlock(entryIndex: end > offset ? entryIndex : nil)
            }
            let count = try Checked.toInt(min(try Checked.sub(offset, position), UInt64(outputEnd - outputOffset)))
            outputOffset += count
            position = try Checked.add(position, UInt64(count))
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, entryIndex: Int) throws -> Int {
        guard !buffer.isEmpty else { return 0 }
        while outputOffset == outputEnd { try loadBlock(entryIndex: entryIndex) }
        try verifyChecksum(entryIndex: entryIndex)
        let count = min(buffer.count, outputEnd - outputOffset)
        if stored {
            input.withUnsafeBytes { bytes in
                buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[outputOffset..<(outputOffset + count)]))
            }
        } else {
            output.withUnsafeBytes { bytes in
                buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[outputOffset..<(outputOffset + count)]))
            }
        }
        outputOffset += count
        position = try Checked.add(position, UInt64(count))
        return count
    }

    private func verifyChecksum(entryIndex: Int) throws {
        guard !checksumVerified, let loadedBlock else { return }
        let block = blocks[loadedBlock]
        if block.checksum != 0, block.computedChecksum(input) != block.checksum {
            throw KaitoError.checksumMismatch(entry: entryIndex)
        }
        checksumVerified = true
    }

    private func loadBlock(entryIndex: Int?) throws {
        guard blockIndex < blocks.count else { throw KaitoError.truncated }
        let block = blocks[blockIndex]
        let count = Int(block.compressedSize)
        guard try Checked.add(block.dataOffset, UInt64(count)) <= source.length else { throw KaitoError.truncated }
        input.removeAll(keepingCapacity: true)
        input.append(contentsOf: repeatElement(0, count: count))
        var filled = 0
        while filled < count {
            let offset = try Checked.add(block.dataOffset, UInt64(filled))
            let actual = try input.withUnsafeMutableBytes { bytes in
                try source.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[filled..<count]), at: offset)
            }
            guard actual > 0, actual <= count - filled else { throw KaitoError.truncated }
            filled += actual
        }
        loadedBlock = blockIndex; checksumVerified = false
        // 履歴用の先行ブロックは検証対象外。空の出力範囲もファイルの半開区間と交差しない。
        if let entryIndex, block.uncompressedSize > 0 { try verifyChecksum(entryIndex: entryIndex) }
        if stored {
            guard block.compressedSize == block.uncompressedSize else { throw KaitoError.malformed("cab stored block size") }
        } else if let quantum {
            try quantum.decode(input, size: Int(block.uncompressedSize), into: &output)
        } else {
            try inflateBlock(size: Int(block.uncompressedSize))
            let size = Int(block.uncompressedSize)
            // 短いブロックだけ以前の履歴を残す。32 KiB の出力なら連結用の複製は不要。
            if size >= Self.historyWindowSize {
                history.removeAll(keepingCapacity: true)
                history.append(contentsOf: output[(size - Self.historyWindowSize)..<size])
            } else {
                let excess = max(0, history.count + size - Self.historyWindowSize)
                if excess > 0 { history.removeFirst(excess) }
                history.append(contentsOf: output[..<size])
            }
        }
        outputOffset = 0; outputEnd = Int(block.uncompressedSize)
        blockIndex += 1
    }

    private func inflateBlock(size: Int) throws {
        guard input.starts(with: Self.blockSignature) else { throw KaitoError.malformed("cab MSZIP signature") }
        if streamWasInitialized {
            guard inflateReset(&stream) == Z_OK else { throw KaitoError.malformed("cab MSZIP reset") }
        } else {
            let status = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard status == Z_OK else { throw KaitoError.malformed("cab MSZIP initialization") }
            streamWasInitialized = true
        }
        // zlib の reset は辞書も捨てるため、CFDATA 境界をまたぐ MSZIP の参照履歴を毎回戻す。
        if !history.isEmpty {
            let status = history.withUnsafeBufferPointer { bytes in
                inflateSetDictionary(&stream, bytes.baseAddress, uInt(bytes.count))
            }
            guard status == Z_OK else { throw KaitoError.malformed("cab MSZIP dictionary") }
        }
        // 余分な 1 byte で宣言超過を検出し、出力がぴったりでも終端 marker を読む余地を残す。
        let inputCount = input.count
        let status = input.withUnsafeBytes { inputBytes in
            output.withUnsafeMutableBytes { outputBytes in
                stream.next_in = UnsafeMutablePointer(mutating: inputBytes.baseAddress!.assumingMemoryBound(to: Bytef.self).advanced(by: 2))
                stream.avail_in = uInt(inputCount - 2)
                stream.next_out = outputBytes.baseAddress!.assumingMemoryBound(to: Bytef.self)
                stream.avail_out = uInt(size + 1)
                defer { stream.next_in = nil; stream.next_out = nil }
                return inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.total_out == size, stream.avail_in == 0 else {
            throw KaitoError.malformed("cab MSZIP block stream")
        }
    }
}

/// LZX の、統合前の復号器（LZXFolderDecompressor）の写し。
private final class ReferenceLZXDecompressor: ReferenceFolderDecoder {
    private let source: any ByteSource
    private let blocks: [CabDataBlock]
    private let decoder: LZXDecoder
    private var blockIndex = 0
    private var loadedBlock: Int?
    private var checksumVerified = false
    private var input: [UInt8] = []
    private var output: [UInt8] = []
    private var outputOffset = 0
    private(set) var position: UInt64 = 0

    init(source: any ByteSource, blocks: [CabDataBlock], windowBits: Int,
         outputSize: UInt64, dictionarySizeLimit: UInt64, folderContinues: Bool = false) throws {
        self.source = source; self.blocks = blocks
        decoder = try LZXDecoder(windowBits: windowBits, outputSize: outputSize,
            dictionarySizeLimit: dictionarySizeLimit, folderContinues: folderContinues)
    }

    func skip(to offset: UInt64, entryIndex: Int) throws {
        guard offset >= position else { throw KaitoError.malformed("cab folder decoder cannot rewind") }
        while position < offset {
            if outputOffset == output.count {
                guard blockIndex < blocks.count else { throw KaitoError.truncated }
                let block = blocks[blockIndex]
                let end = try Checked.add(block.folderOffset, UInt64(block.uncompressedSize))
                try loadFrame(entryIndex: end > offset ? entryIndex : nil)
            }
            let count = Int(min(offset - position, UInt64(output.count - outputOffset)))
            outputOffset += count
            position = try Checked.add(position, UInt64(count))
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, entryIndex: Int) throws -> Int {
        guard !buffer.isEmpty else { return 0 }
        if outputOffset == output.count { try loadFrame(entryIndex: entryIndex) }
        try verifyChecksum(entryIndex: entryIndex)
        let count = min(buffer.count, output.count - outputOffset)
        output.withUnsafeBytes { bytes in
            buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[outputOffset..<(outputOffset + count)]))
        }
        outputOffset += count
        position = try Checked.add(position, UInt64(count))
        return count
    }

    private func verifyChecksum(entryIndex: Int) throws {
        guard !checksumVerified, let loadedBlock else { return }
        let block = blocks[loadedBlock]
        if block.checksum != 0, block.computedChecksum(input) != block.checksum {
            throw KaitoError.checksumMismatch(entry: entryIndex)
        }
        checksumVerified = true
    }

    private func loadFrame(entryIndex: Int?) throws {
        guard blockIndex < blocks.count else { throw KaitoError.truncated }
        let block = blocks[blockIndex]
        guard block.uncompressedSize > 0 else { throw KaitoError.malformed("cab LZX empty or split frame") }
        input = try readByteRange(source: source, offset: block.dataOffset, count: Int(block.compressedSize))
        loadedBlock = blockIndex; checksumVerified = false
        if let entryIndex { try verifyChecksum(entryIndex: entryIndex) }
        output = try decoder.decodeFrame(input: input, outputSize: Int(block.uncompressedSize))
        outputOffset = 0
        blockIndex += 1
    }
}
