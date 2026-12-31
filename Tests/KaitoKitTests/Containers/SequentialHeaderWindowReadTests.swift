import Darwin
import Foundation
import Synchronization
@testable import KaitoKit
import XCTest

/// cpio・ar・ARJ の header 走査を固定する。走査の読み方（pread の大きさと回数）を変えても、一覧・本文・誤りの種類と文言・
/// 上限の境界が変わらないことを、切り詰めと変異を加えた書庫で確かめる。
///
/// 固定した digest は、窓を入れる前の reader の結果を `transcript` の形に書き出して求めた。
///
/// KAITOKIT_SEQUENTIAL_HEADER_PROBE=1 の release 実行では、件数の多い書庫の open（pread の回数と byte 数も）と reopen、
/// 欠けた member の救済、sum 付き cpio の読み出しの時間を `KAITOKIT-PROBE` 行で出す。
final class SequentialHeaderWindowReadTests: XCTestCase {
    private typealias Cpio = CpioArchiveBuilder

    private enum Kind: String, CaseIterable {
        case newc, crc, odc, binLittle, binBig, ar, arj

        var variant: Cpio.Variant? {
            switch self {
            case .newc: .newc
            case .crc: .crc
            case .odc: .odc
            case .binLittle: .binLittle
            case .binBig: .binBig
            case .ar, .arj: nil
            }
        }

        func open(_ source: any ByteSource, _ options: ReaderOptions) throws -> any FormatReader {
            switch self {
            case .ar: try ArReader(source: source, options: options)
            case .arj: try ARJReader(source: source, options: options)
            default: try CpioReader(source: source, options: options)
            }
        }
    }

    // MARK: - 切り詰め

    /// 書庫の中の member 一つの範囲。`data` は本文の始まり、`next` は次の header の位置。
    private struct Member {
        let name: String
        let payload: [UInt8]
        let start, data, next: Int
    }

    /// member が first と last だけの書庫。指定しなければ本文は 5 byte（奇数なので詰め物が付く）。
    private func twoMembers(_ kind: Kind, payloads: [(String, [UInt8])] = [("first", [1, 2, 3, 4, 5]), ("last", [6, 7, 8, 9, 10])])
        -> (bytes: [UInt8], members: [Member]) {
        var members: [Member] = []
        func add(_ name: String, _ payload: [UInt8], start: Int, end: Int, padding: Int) {
            members.append(Member(name: name, payload: payload, start: start, data: end - padding - payload.count, next: end))
        }
        switch kind {
        case .ar:
            var builder = ArArchiveBuilder()
            for (name, payload) in payloads {
                let start = builder.extended(name, payload: payload)
                add(name, payload, start: start, end: builder.bytes.count, padding: (name.utf8.count + payload.count) % 2)
            }
            return (builder.bytes, members)
        case .arj:
            var bytes = SequentialARJHeader(name: "two.arj", fileType: 2).bytes
            for (name, payload) in payloads {
                let start = bytes.count
                bytes += SequentialARJHeader(name: name, payload: payload).bytes + payload
                add(name, payload, start: start, end: bytes.count, padding: 0)
            }
            return (bytes + SequentialARJHeader.endMarker, members)
        default:
            var builder = Cpio()
            let alignment = kind == .odc ? 1 : (kind == .binLittle || kind == .binBig ? 2 : 4)
            for (name, payload) in payloads {
                let start = builder.record(name, payload: payload, variant: kind.variant!)
                add(name, payload, start: start, end: builder.bytes.count,
                    padding: (alignment - payload.count % alignment) % alignment)
            }
            return (builder.bytes, members)
        }
    }

    func testTruncationAtEveryByteOfTheFirstAndLastHeaders() throws {
        for kind in Kind.allCases {
            let (bytes, members) = twoMembers(kind)
            for latency in [InputLatency.low, .high] {
                for cut in 0...bytes.count {
                    let label = "\(kind) latency=\(latency) cut=\(cut)"
                    let source = DataByteSource(data: Data(bytes.prefix(cut)))
                    var options = ReaderOptions()
                    options.inputLatency = latency
                    try assertStrict(kind, members, cut: cut, total: bytes.count, label) { try kind.open(source, options) }
                    options.recoverDamagedArchives = true
                    if kind == .arj {
                        // ARJ は救済の指定を見ない。
                        try assertStrict(kind, members, cut: cut, total: bytes.count, label) { try kind.open(source, options) }
                    } else {
                        try assertRecovered(kind, members, cut: cut, label) { try kind.open(source, options) }
                    }
                }
            }
        }
    }

    /// magic が揃わず形式を認めない長さ。
    private func isUnrecognized(_ kind: Kind, cut: Int) -> Bool {
        switch kind {
        case .ar: cut < 8
        case .arj: cut < SequentialARJHeader(name: "two.arj", fileType: 2).bytes.count - 2    // 終端の拡張 header size の手前まで
        case .binLittle, .binBig: cut < 2
        default: cut < 6
        }
    }

    private func assertStrict(_ kind: Kind, _ members: [Member], cut: Int, total: Int, _ label: String,
                              _ open: () throws -> any FormatReader) throws {
        // 誤りにならない長さ。cpio と ar は member の境目でも終われ、ar は最後の詰め物が無くてもよい。
        var boundaries: [Int]
        switch kind {
        case .arj: boundaries = [total]
        case .ar: boundaries = [8, members[0].next, members[1].next, members[1].data + members[1].payload.count]
        default: boundaries = [members[0].next, members[1].next]
        }
        guard boundaries.contains(cut) else {
            XCTAssertThrowsError(try open(), label) {
                XCTAssertEqual($0 as? KaitoError, isUnrecognized(kind, cut: cut) ? .unsupportedFormat : .truncated, label)
            }
            return
        }
        let reader = try open()
        let expected = members.filter { $0.next <= cut || cut == boundaries.last }
        XCTAssertEqual(reader.entries.map(\.name), expected.map(\.name), label)
        for (entry, member) in zip(reader.entries, expected) {
            XCTAssertFalse(entry.isIncomplete, label)
            XCTAssertEqual(try reader.stream(for: entry, limits: ReadLimits()).readAll(), Data(member.payload), label)
        }
    }

    private func assertRecovered(_ kind: Kind, _ members: [Member], cut: Int, _ label: String,
                                 _ open: () throws -> any FormatReader) throws {
        guard !isUnrecognized(kind, cut: cut) else {
            XCTAssertThrowsError(try open(), label) { XCTAssertEqual($0 as? KaitoError, .unsupportedFormat, label) }
            return
        }
        let reader = try open()
        // 名前まで揃った member だけを、実在する本文とともに残す。ar は最後の詰め物の欠けを許す。
        let expected = members.filter { $0.data <= cut }
        XCTAssertEqual(reader.entries.map(\.name), expected.map(\.name), label)
        for (entry, member) in zip(reader.entries, expected) {
            let end = kind == .ar ? member.data + member.payload.count : member.next
            XCTAssertEqual(entry.isIncomplete, end > cut, label)
            let available = Data(member.payload.prefix(cut - member.data))
            XCTAssertEqual(entry.uncompressedSize, UInt64(available.count), label)
            XCTAssertEqual(try reader.stream(for: entry, limits: ReadLimits()).readAll(), available, label)
        }
    }

    // MARK: - 変異と上限

    /// 形式ごとの記録の種類（link・特殊 file・symbol 表・文字列表・拡張 header・連結書庫・末尾の未知の byte）を並べた書庫。
    private func richArchive(_ kind: Kind) -> [UInt8] {
        let long = (0..<300).map { UInt8(truncatingIfNeeded: $0 &* 7) }
        switch kind {
        case .ar:
            var builder = ArArchiveBuilder()
            builder.member("/", payload: [0, 0, 0, 0])
            builder.member("//", payload: Array("sub/long-member-name.o/\nsecond-long-name.o/\n".utf8))
            builder.member("/0", payload: [1, 2, 3])
            builder.member("/24", payload: [4, 5], date: "", uid: "", gid: "", mode: "")
            builder.extended("has space.txt", payload: [6, 7, 8, 9], padding: 3)
            builder.member("plain", payload: long)
            builder.member("foo/", payload: [10])
            return builder.bytes
        case .arj:
            var bytes = SequentialARJHeader(name: "rich.arj", comment: "main", fileType: 2).bytes
            for header in [
                SequentialARJHeader(name: "DATA", fileType: 3),
                SequentialARJHeader(name: "DATA\\FIRST.TXT", comment: "note", payload: [1, 2, 3], extended: [3, 40]),
                SequentialARJHeader(name: "LABEL", fileType: 4),
                SequentialARJHeader(name: "dir/text", payload: [13, 10], fileType: 1, flags: 0x10),
                SequentialARJHeader(name: "PART", payload: [9], flags: 0x0C, extra: [1, 2, 3, 4]),
                SequentialARJHeader(name: "NONE", method: 8),
                SequentialARJHeader(name: "LAST.BIN", payload: long),
            ] {
                bytes += header.bytes + header.payload
            }
            return bytes + SequentialARJHeader.endMarker + [42, 43]
        default:
            let variant = kind.variant!
            var builder = Cpio()
            builder.record("dir", variant: variant, mode: 0o040755)
            builder.record("dir/first", payload: [1, 2, 3, 4, 5], variant: variant)
            builder.record("link", payload: Array("dir/first".utf8), variant: variant, mode: 0o120777)
            builder.record("hard", variant: variant, ino: 4, nlink: 2)
            builder.record("hard2", payload: [9], variant: variant, ino: 4, nlink: 2)
            builder.record("fifo", variant: variant, mode: 0o010600)
            builder.trailer(variant)
            builder.bytes += Array(repeating: 0, count: 19)
            builder.record("second/last", payload: long, variant: variant)
            builder.trailer(variant)
            return builder.bytes + [42, 43]
        }
    }

    /// 開いた結果を一行にする。timezone で変わる ARJ の日時は有無だけを書く。
    private func outcome(_ kind: Kind, _ bytes: Data, _ options: ReaderOptions) -> String {
        do {
            let reader = try kind.open(DataByteSource(data: bytes), options)
            // String.Encoding の表示名は実行環境の言語で変わる（xctest を日本語で動かすと「欧米（ISO Latin 1）」）ので、番号を書く。
            let codec = reader.nameCodec?.foundationEncoding.map { "foundation \($0.rawValue)" } ?? "nil"
            let lines = reader.entries.map { entry -> String in
                let date = kind == .arj ? "\(entry.modificationDate != nil)" : "\(String(describing: entry.modificationDate?.timeIntervalSince1970))"
                let content: String
                do { content = try reader.stream(for: entry, limits: options.limits).readAll().base64EncodedString() }
                catch { content = String(describing: error) }
                let specific = entry.formatSpecific.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
                let fields: [String] = [
                    entry.name, "\(entry.rawName.bytes)", "\(entry.pathComponents)", entry.kind.rawValue,
                    "\(entry.uncompressedSize ?? 0)/\(entry.compressedSize ?? 0)", date, "\(entry.posixPermissions ?? 0xFFFF)",
                    "\(entry.isEncrypted)", "\(entry.crc32 ?? 0)", entry.methodDescription, "\(entry.isIncomplete)",
                    specific.joined(separator: ","), content,
                ]
                return fields.joined(separator: "|")
            }
            return ([codec] + lines).joined(separator: ";")
        } catch { return String(describing: error) }
    }

    private func transcript(_ kind: Kind, _ cases: [(bytes: Data, limits: ReadLimits)]) -> String {
        cases.map { item in
            [false, true].map { recover in
                var options = ReaderOptions(encodingPolicy: .fixed(.isoLatin1), limits: item.limits, recoverDamagedArchives: recover)
                options.inputLatency = .low
                let low = outcome(kind, item.bytes, options)
                options.inputLatency = .high
                XCTAssertEqual(outcome(kind, item.bytes, options), low, "\(kind) recover=\(recover)")
                return low
            }.joined(separator: "\n")
        }.joined(separator: "\n")
    }

    func testOutcomesOfCutAndMutatedArchivesAreUnchanged() {
        let expected: [Kind: String] = [
            .newc: "6f1ca495bf075f9564b8efc91658e7172d346198803252fd1a77874435c52d73",
            .crc: "c12564faa09e2b04a83b4f3539b5c9bfdce204f87cb52ecc52bef9c8285ff0a1",
            .odc: "d645ad0ded647f7c8d88bd054eb21aa57e52430ce2f219cf45d350043fe1b1a5",
            .binLittle: "13a9a125afc049955bb78aa56059b3f22ab80167f52b8622257389abe1e318ef",
            .binBig: "689a8fc41010d3d1c34934eed522f107a575a338848726784770f896e8529958",
            .ar: "1bda11ea8f5649418cad765cdf5a60628deaf9c6dd44a3fb39ef19cc2ec392bd",
            .arj: "f5a9296862d6868ab20f648f245575fbe906e1f922238909636a4b58fdb0b711",
        ]
        let limits = ReadLimits(maxEntrySize: 1 << 20, maxMetadataSize: 1 << 16)
        for kind in Kind.allCases {
            let bytes = Data(richArchive(kind))
            var random = ZipDeterministicRandom(state: 39)
            let cases = stride(from: 0, through: bytes.count, by: 3).map { Data(bytes.prefix($0)) }
                + (0..<400).map { random.mutate(bytes, operation: $0 % 4) }
            XCTAssertEqual(Data(transcript(kind, cases.map { ($0, limits) }).utf8).sha256Hex, expected[kind], "\(kind)")
        }
    }

    /// 上限の値を一つずつ上げ、どの値で何の誤りから成功に変わるかを固定する。
    func testLimitBoundariesAreUnchanged() {
        let expected: [Kind: String] = [
            .newc: "95c6eb80b6ba5ebd3a21bc9c266d57aa828ca32e1fe13643e1057c432263cc59",
            .crc: "cba0f788d7cff0faa9ea105d78c3ffd162e651effc300230ff0d4844e4d32608",
            .odc: "2e34611f11a210baabca3014359ac4bb2e9b3767bca8eb1181b8665083fc7b7a",
            .binLittle: "cb0c166d058abeb7554c88c45d5d54219033918b62ea13bfbe725f9fd2737dd9",
            .binBig: "c822897df25546b1434ae6ea28f471640bc678ca45c3eef047a28695be7c2bb0",
            .ar: "5bfe267d85d6de37c50b524756c992216b276e8d20a92e8ddc1e3966cc4cb2c9",
            .arj: "54a9ea32dbf0a46b8ec3ee0a8db72d2aa52444911b41f636efc348671bf4396d",
        ]
        for kind in Kind.allCases {
            let bytes = Data(richArchive(kind))
            var limits: [ReadLimits] = []
            limits += (0...9).map { ReadLimits(maxEntryCount: $0) }
            limits += (0...3).map { ReadLimits(maxPathComponentCount: $0) }
            limits += ([0, 1, 2, 3, 4, 5, 8, 9, 10, 299, 300, 301] as [UInt64]).map { ReadLimits(maxEntrySize: $0) }
            limits += (Array(0...60) + Array(108...112)).map { ReadLimits(maxMetadataSize: $0) }
            limits += stride(from: UInt64(0), through: 9_000, by: 23).map { ReadLimits(maxTotalMetadataSize: $0) }
            XCTAssertEqual(Data(transcript(kind, limits.map { (bytes, $0) }).utf8).sha256Hex, expected[kind], "\(kind)")
        }
    }

    /// 拡張 header を含めた長さが 44,304 byte（basic header の上限と 16 個の拡張 header から決めた上限）を超えると、
    /// 続きの byte があっても truncated。
    func testARJHeaderLongerThanTheWorstCaseIsTruncated() throws {
        let fixed = SequentialARJHeader(name: "A", payload: [7]).bytes.count
        for (length, isAccepted) in [(44_303, true), (44_304, true), (44_305, false), (60_000, false)] {
            let header = SequentialARJHeader(name: "A", payload: [7], extended: [length - fixed - 6])
            XCTAssertEqual(header.bytes.count, length)
            let bytes = SequentialARJHeader(name: "main", fileType: 2).bytes + header.bytes + header.payload + SequentialARJHeader.endMarker
                + Array(repeating: 0, count: 50_000)
            for latency in [InputLatency.low, .high] {
                var options = ReaderOptions()
                options.inputLatency = latency
                let source = DataByteSource(data: Data(bytes))
                if isAccepted {
                    let reader = try ARJReader(source: source, options: options)
                    XCTAssertEqual(try reader.stream(for: reader.entries[0], limits: ReadLimits()).readAll(), Data([7]))
                } else {
                    XCTAssertThrowsError(try ARJReader(source: source, options: options)) {
                        XCTAssertEqual($0 as? KaitoError, .truncated, "\(length)")
                    }
                }
            }
        }
        for (extended, isAccepted) in [(Array(repeating: 1, count: 16), true), (Array(repeating: 1, count: 17), false)] {
            let bytes = SequentialARJHeader(name: "main", fileType: 2, extended: extended).bytes + SequentialARJHeader.endMarker
            if isAccepted {
                XCTAssertEqual(try ARJReader(source: DataByteSource(data: Data(bytes)), options: ReaderOptions()).entries, [])
            } else {
                XCTAssertThrowsError(try ARJReader(source: DataByteSource(data: Data(bytes)), options: ReaderOptions())) {
                    XCTAssertEqual($0 as? KaitoError, .truncated)
                }
            }
        }
    }

    // MARK: - 走査が読む範囲

    /// 同じ大きさの本文を並べた書庫を直接 reader で開き、走査が読み始める位置（先頭・各 header・終端）と実際の読み出しを返す。
    /// ARJ が main header を探す先頭からの読み出しは除く。
    private func walk(_ kind: Kind, count: Int, payload size: Int, latency: InputLatency = .low) throws
        -> (headers: [UInt64], reads: [Range<UInt64>], length: UInt64) {
        let payload = [UInt8](repeating: 0x5A, count: size)
        var headers: [Int] = []
        let bytes: Data
        switch kind {
        case .ar:
            var builder = ArArchiveBuilder()
            headers.append(0)
            for index in 0..<count { headers.append(builder.extended("dir/page-\(index).jpg", payload: payload)) }
            headers.append(builder.bytes.count)
            bytes = builder.data
        case .arj:
            var result = SequentialARJHeader(name: "walk.arj", fileType: 2).bytes
            headers.append(0)
            for index in 0..<count {
                headers.append(result.count)
                result += SequentialARJHeader(name: "dir/page-\(index).jpg", payload: payload).bytes + payload
            }
            headers.append(result.count)
            bytes = Data(result + SequentialARJHeader.endMarker)
        default:
            var builder = Cpio()
            for index in 0..<count { headers.append(builder.record("dir/page-\(index).jpg", payload: payload, variant: kind.variant!)) }
            headers.append(builder.bytes.count)
            builder.trailer(kind.variant!)
            bytes = builder.data
        }
        let source = CallCountingByteSource(DataByteSource(data: bytes))
        var options = ReaderOptions()
        options.inputLatency = latency
        let reader = try kind.open(source, options)
        XCTAssertEqual(reader.entries.map(\.name), (0..<count).map { "dir/page-\($0).jpg" }, "\(kind)")
        return (headers.map(UInt64.init), Array(source.readRanges.dropFirst(kind == .arj ? 1 : 0)), source.length)
    }

    /// 大きな本文の間に header が散っていても、record ごとに読む範囲は header の近くに限られる。
    func testSparseWalkReadsOnlyNearTheHeaders() throws {
        for kind in Kind.allCases {
            let (headers, reads, _) = try walk(kind, count: 30, payload: 200_000)
            for read in reads {
                XCTAssertTrue(headers.contains { $0 <= read.lowerBound && read.upperBound <= $0 + 44_304 }
                    || read.upperBound <= 44_304, "\(kind) \(read)")
            }
        }
    }

    func testCpioHeadersAreReadThroughAWindow() throws {
        for kind in [Kind.newc, .crc, .odc, .binLittle, .binBig] { try assertWindowedWalk(kind) }
        // 窓が無ければ record ごとに NUL の確認・magic・固定部・名前の 4 回を読む。
        for kind in [Kind.newc, .crc, .odc] { try assertFewerFileReads(kind, than: 8_000) }
    }

    /// 窓を通した走査。隣り合う header を一度に読み、どの byte も二度読まず、離れた header には窓を一つずつ使う。
    private func assertWindowedWalk(_ kind: Kind) throws {
        let window = UInt64(16 << 10)
        let dense = try walk(kind, count: 2_000, payload: 64)
        XCTAssertLessThanOrEqual(UInt64(dense.reads.count), dense.length / window + 1, "\(kind)")
        assertDisjoint(dense.reads, maximum: window, "\(kind) dense")
        XCTAssertLessThanOrEqual(dense.reads.reduce(0) { $0 + $1.count }, Int(dense.length), "\(kind)")

        let sparse = try walk(kind, count: 40, payload: 200_000)
        XCTAssertLessThanOrEqual(sparse.reads.count, sparse.headers.count, "\(kind)")
        assertDisjoint(sparse.reads, maximum: window, "\(kind) sparse")
        for read in sparse.reads { XCTAssertTrue(sparse.headers.contains(read.lowerBound), "\(kind) \(read)") }

        // 二つ目の header を窓の末尾のどこで跨いでも、前の窓へは戻らない。
        let lead = try Int(XCTUnwrap(walk(kind, count: 1, payload: 0).headers.last))
        for back in 0...180 {
            let straddling = try walk(kind, count: 2, payload: (16 << 10) - lead - back)
            assertDisjoint(straddling.reads, maximum: window, "\(kind) back=\(back)")
        }

        // 遅い入力では、密な並びを大きな窓でまとめる。
        XCTAssertEqual(try walk(kind, count: 2_000, payload: 64, latency: .high).reads.count, 1, "\(kind)")
    }

    private func assertDisjoint(_ reads: [Range<UInt64>], maximum: UInt64, _ label: String) {
        for (previous, next) in zip(reads, reads.dropFirst()) {
            XCTAssertLessThanOrEqual(previous.upperBound, next.lowerBound, "\(label): \(previous) \(next)")
        }
        for read in reads { XCTAssertLessThanOrEqual(read.upperBound - read.lowerBound, maximum, label) }
    }

    func testARJHeadersAreReadThroughAWindow() throws {
        try assertWindowedWalk(.arj)
        try assertFewerFileReads(.arj, than: 2_000)
    }

    /// file から開いたときの pread を、形式の判定を含めて数える。
    private func assertFewerFileReads(_ kind: Kind, than base: Int) throws {
        let bytes = try XCTUnwrap(probeArchives(count: 2_000, payload: Array(repeating: 0x5A, count: 64)).first {
            $0.name == (kind == .ar ? "ar-plain" : kind == .arj ? "arj" : "cpio-\(kind)")
        }).bytes
        let directory = try TestFixtures.makeTemporaryDirectory(label: "sequential-walk")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("walk.bin")
        try bytes.write(to: url)
        let count = Mutex(0)
        let reader = try FileByteSource.$testingDidRead.withValue({ _, _, _ in count.withLock { $0 += 1 } }) {
            try ArchiveReader.open(url: url)
        }
        XCTAssertEqual(reader.entries.count, 2_000)
        XCTAssertLessThan(count.withLock { $0 }, base / 20, "\(kind)")
    }

    func testArHeadersAreReadThroughAWindow() throws {
        try assertWindowedWalk(.ar)
        try assertFewerFileReads(.ar, than: 2_000)
    }

    /// 文字列表は走査位置より前にあるので、窓を巻き戻さずに一度だけ別に読む。
    func testArStringTableIsReadOnceOutsideTheWindow() throws {
        var builder = ArArchiveBuilder()
        let names = (0..<2_000).map { "member-with-a-long-name-\($0).o" }
        builder.member("//", payload: Array(names.map { $0 + "/\n" }.joined().utf8))
        var reference = 0
        for name in names {
            builder.member("/\(reference)", payload: [1, 2])
            reference += name.utf8.count + 2
        }
        let source = CallCountingByteSource(DataByteSource(data: builder.data))
        let reader = try ArReader(source: source, options: ReaderOptions())
        XCTAssertEqual(reader.entries.map(\.name), names)
        let table = UInt64(68)..<UInt64(68 + reference)
        XCTAssertEqual(source.readRanges.filter { $0 == table }.count, 1)
        let reads = source.readRanges.filter { $0 != table }
        assertDisjoint(reads, maximum: 16 << 10, "ar")
        XCTAssertLessThanOrEqual(reads.count, builder.bytes.count / (16 << 10) + 1)
    }

    // MARK: - 読めない byte

    /// open が失敗するのは、走査が求めた byte が読めないときだけである。窓が求めの外まで読むことは結果に現れない。
    func testOpenFailsOnlyForFaultsInRequestedBytes() throws {
        let payloads: [(String, [UInt8])] = [("first", Array(repeating: 1, count: 151)), ("last", Array(repeating: 2, count: 93))]
        for kind in Kind.allCases {
            let (bytes, members) = twoMembers(kind, payloads: payloads)
            let requested: [Range<Int>]
            switch kind {
            // main header を探す走査が、先頭の 1 MiB あまりを窓を通さずに一度に読む。
            case .arj: requested = [bytes.indices]
            case .ar: requested = [0..<8] + members.map { $0.start..<$0.data }
            default:
                // 固定部は variant に依らず 110 byte を一度に求めるので、短い固定部では本文の先頭にも掛かる。
                let headerSize = kind == .odc ? 76 : (kind == .binLittle || kind == .binBig ? 26 : 110)
                requested = members.flatMap {
                    [$0.start..<min($0.start + 110, bytes.count), $0.start..<$0.start + headerSize + $0.name.utf8.count + 1]
                }
            }
            let expected = requested.reduce(into: IndexSet()) { $0.insert(integersIn: $1) }
            let source = FailingByteSource(DataByteSource(data: Data(bytes)))
            for latency in [InputLatency.low, .high] {
                for recover in [false, true] {
                    let label = "\(kind) latency=\(latency) recover=\(recover)"
                    var options = ReaderOptions(recoverDamagedArchives: recover)
                    options.inputLatency = latency
                    source.fail(at: .max)
                    let entries = try kind.open(source, options).entries
                    XCTAssertEqual(entries.map(\.name), members.map(\.name), label)
                    var failed = IndexSet()
                    for offset in bytes.indices {
                        source.fail(at: offset)
                        do {
                            let reader = try kind.open(source, options)
                            XCTAssertEqual(reader.entries, entries, "\(label) offset=\(offset)")
                            for (entry, member) in zip(reader.entries, members) {
                                let stream = try reader.stream(for: entry, limits: ReadLimits())
                                if (member.data..<member.data + member.payload.count).contains(offset) {
                                    XCTAssertThrowsError(try stream.readAll(), "\(label) offset=\(offset)") { XCTAssertEqual($0 as? KaitoError, .io(EIO)) }
                                } else {
                                    XCTAssertEqual(try stream.readAll(), Data(member.payload), "\(label) offset=\(offset)")
                                }
                            }
                        } catch {
                            XCTAssertEqual(error as? KaitoError, .io(EIO), "\(label) offset=\(offset)")
                            failed.insert(offset)
                        }
                    }
                    XCTAssertEqual(Array(failed.rangeView), Array(expected.rangeView), label)
                }
            }
        }
    }

    /// ARJ の先頭の走査より後ろの member では、header の byte だけが open を失敗させる。
    func testARJOpenIgnoresPayloadFaultsBeyondTheMainHeaderScan() throws {
        let scanned = Int(FormatDetector.maximumSFXScanSize) + ARJHeader.maximumBasicSize + 8
        var bytes = SequentialARJHeader(name: "main.arj", fileType: 2).bytes
        var members: [(header: Range<Int>, payload: [UInt8])] = []
        for (name, payload) in [("lead", Array(repeating: 1, count: scanned)), ("first", Array(repeating: 2, count: 40_001)),
                                ("last", Array(repeating: 3, count: 20_000))] as [(String, [UInt8])] {
            let header = SequentialARJHeader(name: name, payload: payload).bytes
            members.append((bytes.count..<bytes.count + header.count, payload))
            bytes += header + payload
        }
        bytes += SequentialARJHeader.endMarker
        let source = FailingByteSource(DataByteSource(data: Data(bytes)))
        for latency in [InputLatency.low, .high] {
            var options = ReaderOptions()
            options.inputLatency = latency
            source.fail(at: .max)
            let entries = try ARJReader(source: source, options: options).entries
            XCTAssertEqual(entries.count, members.count)
            for (index, member) in members.enumerated().dropFirst() {
                let label = "latency=\(latency) \(entries[index].name)"
                let data = member.header.upperBound..<member.header.upperBound + member.payload.count
                var failed: [Int] = []
                for offset in Array(member.header) + [data.lowerBound, data.lowerBound + 1, data.lowerBound + 9_000, data.upperBound - 1] {
                    source.fail(at: offset)
                    do {
                        let reader = try ARJReader(source: source, options: options)
                        XCTAssertEqual(reader.entries, entries, label)
                        XCTAssertThrowsError(try reader.stream(for: entries[index], limits: ReadLimits()).readAll(), label) {
                            XCTAssertEqual($0 as? KaitoError, .io(EIO), label)
                        }
                        let other = members.count - index       // 1 と 2 を入れ替える
                        XCTAssertEqual(try reader.stream(for: entries[other], limits: ReadLimits()).readAll(), Data(members[other].payload), label)
                    } catch {
                        XCTAssertEqual(error as? KaitoError, .io(EIO), label)
                        failed.append(offset)
                    }
                }
                XCTAssertEqual(failed, Array(member.header), label)
            }
        }
    }

    // MARK: - 欠けた member の救済

    /// 最後の member の本文が途中で切れた ar と cpio。
    private func cutArchives(payload: [UInt8], keeping count: Int) -> [(kind: Kind, bytes: Data)] {
        var ar = ArArchiveBuilder()
        ar.member("first", payload: [1, 2, 3])
        let arData = ar.member("last", payload: payload) + 60
        var archives: [(kind: Kind, bytes: Data)] = [(.ar, Data(ar.bytes.prefix(arData + count)))]
        for kind in [Kind.newc, .crc, .odc] {
            var cpio = Cpio()
            cpio.record("first", payload: [1, 2, 3], variant: kind.variant!)
            let start = cpio.record("last", payload: payload, variant: kind.variant!)
            let data = kind == .odc ? start + 76 + 5 : (start + 110 + 5 + 3) / 4 * 4
            archives.append((kind, Data(cpio.bytes.prefix(data + count))))
        }
        return archives
    }

    private func read(_ stream: EntryStream, chunk: Int) -> (data: Data, error: KaitoError?) {
        var result = Data(), buffer = [UInt8](repeating: 0, count: chunk)
        while true {
            do {
                let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
                if count == 0 { return (result, nil) }
                result.append(contentsOf: buffer.prefix(count))
            } catch { return (result, error as? KaitoError) }
        }
    }

    func testIncompleteMembersReturnTheirAvailablePrefix() throws {
        var random = ZipDeterministicRandom(state: 69)
        let payload = (0..<200_000).map { _ in UInt8(truncatingIfNeeded: random.next(256)) }
        let options = ReaderOptions(recoverDamagedArchives: true)
        for count in [0, 1, 4_095, (128 << 10) + 17, payload.count - 1] {
            for (kind, bytes) in cutArchives(payload: payload, keeping: count) {
                let label = "\(kind) keeping=\(count)"
                XCTAssertThrowsError(try ArchiveReader.open(data: bytes), label) { XCTAssertEqual($0 as? KaitoError, .truncated, label) }
                let reader = try ArchiveReader.open(data: bytes, options: options)
                let entry = reader.entries[1]
                XCTAssertTrue(entry.isIncomplete, label)
                XCTAssertEqual(entry.uncompressedSize, UInt64(count), label)
                let expected = Data(payload.prefix(count))
                XCTAssertEqual(try reader.read(entry), expected, label)
                for chunk in [count < 5_000 ? 1 : 333, 65_536, 1 << 20] {
                    let stream = try reader.stream(entry)
                    XCTAssertEqual(stream.remaining, count == 0 ? 0 : .max, label)
                    let result = read(stream, chunk: chunk)
                    XCTAssertEqual(result.data, expected, "\(label) chunk=\(chunk)")
                    XCTAssertNil(result.error, label)
                    XCTAssertEqual(stream.remaining, 0, label)
                }
                XCTAssertEqual(try reader.read(reader.entries[0]), Data([1, 2, 3]), label)
            }
        }
    }

    /// 読む側の上限と、範囲に触れると失敗する source の誤りと、その前に渡した byte 数。
    func testIncompleteMembersKeepLimitAndInputErrors() throws {
        let payload = [UInt8](repeating: 7, count: 10_000)
        for (kind, bytes) in cutArchives(payload: payload, keeping: 6_000) {
            let source = FailingByteSource(DataByteSource(data: bytes))
            let reader = try kind.open(source, ReaderOptions(recoverDamagedArchives: true))
            let entry = reader.entries[1]
            for (limits, readAllCount, chunkCount) in [
                (ReadLimits(maxInMemorySize: 5_999), nil, 6_000), (ReadLimits(maxInMemorySize: 6_000), 6_000, 6_000),
                (ReadLimits(maxEntrySize: 5_999), nil, 5_999), (ReadLimits(maxEntrySize: 6_000), 6_000, 6_000),
            ] as [(ReadLimits, Int?, Int)] {
                if let readAllCount {
                    XCTAssertEqual(try reader.stream(for: entry, limits: limits).readAll().count, readAllCount, "\(kind)")
                } else {
                    assertLimitExceeded { try reader.stream(for: entry, limits: limits).readAll() }
                }
                let result = read(try reader.stream(for: entry, limits: limits), chunk: 1_000)
                XCTAssertEqual(result.data.count, chunkCount, "\(kind)")
                if chunkCount == 6_000 { XCTAssertNil(result.error, "\(kind)") }
                else { XCTAssertEqual(result.error, .limitExceeded("entry size"), "\(kind)") }
            }
            source.fail(at: bytes.count - 2_500)
            let result = read(try reader.stream(for: entry, limits: ReadLimits()), chunk: 1_000)
            XCTAssertEqual(result.data, Data(payload.prefix(3_000)), "\(kind)")
            XCTAssertEqual(result.error, .io(EIO), "\(kind)")
        }
    }

    /// 宣言した長さより手前で 0 byte を返す source は、読めた分を渡した後に truncated（ZIP・LHA・RAR5 の無圧縮と同じ）。
    func testIncompleteMembersReportASourceThatEndsEarly() throws {
        let payload = [UInt8](repeating: 7, count: 10_000)
        for (kind, bytes) in cutArchives(payload: payload, keeping: 6_000) {
            let source = EndingByteSource(DataByteSource(data: bytes))
            let reader = try kind.open(source, ReaderOptions(recoverDamagedArchives: true))
            source.end(at: bytes.count - 2_500)
            let result = read(try reader.stream(for: reader.entries[1], limits: ReadLimits()), chunk: 1_000)
            XCTAssertEqual(result.data, Data(payload.prefix(3_500)), "\(kind)")
            XCTAssertEqual(result.error, .truncated, "\(kind)")
        }
    }

    // MARK: - cpio の sum

    func testCpioSumMatchesTheByteLoop() throws {
        var random = ZipDeterministicRandom(state: 87)
        let bytes = (0..<70_000).map { _ in UInt8(truncatingIfNeeded: random.next(256)) }
        let full = [UInt8](repeating: 0xFF, count: 70_000)
        for data in [bytes, full] {
            for (offset, length) in [(0, 0), (0, 1), (1, 15), (3, 16), (5, 17), (7, 63), (2, 64), (9, 65), (11, 257), (13, 69_987)] {
                let expected = data[offset..<(offset + length)].reduce(UInt32(0)) { $0 &+ UInt32($1) }
                for chunk in [1, 3, 31, 4_096, 65_536] where length < 1_000 || chunk > 3 {
                    let sum = try CpioSumDecompressor(source: DataByteSource(data: Data(data)), offset: UInt64(offset), length: UInt64(length))
                    var output: [UInt8] = []
                    // 整列していない領域へも書く。
                    var buffer = [UInt8](repeating: 0, count: chunk + 1)
                    while !sum.isFinished {
                        let count = try buffer.withUnsafeMutableBytes { try sum.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[1...])) }
                        output += buffer[1..<(1 + count)]
                    }
                    XCTAssertEqual(try sum.read(into: UnsafeMutableRawBufferPointer(start: nil, count: 0)), 0)
                    XCTAssertEqual(output, Array(data[offset..<(offset + length)]))
                    XCTAssertEqual(sum.value, expected, "offset=\(offset) length=\(length) chunk=\(chunk)")
                }
            }
        }
    }

    /// 和は 32 bit で折り返す。16,843,010 byte の 0xFF で 2^32 を超える。
    func testCpioSumWrapsAt32Bits() throws {
        let count = 16_843_010
        let sum = try CpioSumDecompressor(source: RepeatingByteSource(byte: 0xFF, length: UInt64(count)), offset: 0, length: UInt64(count))
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while !sum.isFinished { _ = try buffer.withUnsafeMutableBytes { try sum.read(into: $0) } }
        XCTAssertEqual(sum.value, UInt32(truncatingIfNeeded: count * 255))
        XCTAssertLessThan(sum.value, 1_000)
    }

    // MARK: - 計測（KAITOKIT_SEQUENTIAL_HEADER_PROBE）

    func testProbe() throws {
        guard TestEnvironment.flag("KAITOKIT_SEQUENTIAL_HEADER_PROBE") else {
            throw XCTSkip("set KAITOKIT_SEQUENTIAL_HEADER_PROBE=1; run in release")
        }
        let directory = try TestFixtures.makeTemporaryDirectory(label: "sequential-probe")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("probe.bin")
        for (layout, count, size) in [("100000x64", 100_000, 64), ("200x64k", 200, 65_536)] {
            for (name, bytes) in probeArchives(count: count, payload: [UInt8](repeating: 0x5A, count: size)) {
                try bytes.write(to: url)
                let reads = Mutex((count: 0, bytes: 0))
                let reader = try FileByteSource.$testingDidRead.withValue({ _, _, read in
                    reads.withLock { $0.count += 1; $0.bytes += read }
                }) { try ArchiveReader.open(url: url) }
                XCTAssertEqual(reader.entries.count, count)
                let label = "\(name)-\(layout)"
                let total = reads.withLock { $0 }
                print("KAITOKIT-PROBE\tsequential\t\(label)\topen_reads\t\(total.count)\topen_bytes\t\(total.bytes)")
                try report(label, "open") { _ = try ArchiveReader.open(url: url) }
                try report(label, "reopen") { _ = try reader.reopen() }
            }
        }
        let payload = [UInt8](repeating: 0x5A, count: 20 << 20)
        for (kind, bytes) in cutArchives(payload: payload, keeping: payload.count - 1_200_000) where kind != .odc {
            try bytes.write(to: url)
            try report("\(kind)-cut-20m", "recover") {
                let reader = try ArchiveReader.open(url: url, options: ReaderOptions(recoverDamagedArchives: true))
                XCTAssertEqual(try reader.read(reader.entries[1]).count, payload.count - 1_200_000)
            }
        }
        for variant in [Cpio.Variant.newc, .crc] {
            var builder = Cpio()
            builder.record("large", payload: Array(repeating: 0x5A, count: 64 << 20), variant: variant)
            let reader = try ArchiveReader.open(data: builder.data)
            var buffer = [UInt8](repeating: 0, count: 256 << 10)
            try report("cpio-\(variant)-64m", "stream") {
                let stream = try reader.stream(reader.entries[0])
                while try buffer.withUnsafeMutableBytes({ try stream.read(into: $0) }) > 0 {}
            }
        }
    }

    private func probeArchives(count: Int, payload: [UInt8]) -> [(name: String, bytes: Data)] {
        let names = (0..<count).map { "dir/page-\($0).jpg" }
        // device は rdev の 16 進表記、crc は check の 16 進表記を entry ごとに作る。
        let kinds: [(name: String, variant: Cpio.Variant, mode: UInt32)] = [
            ("cpio-newc", .newc, 0o100644), ("cpio-crc", .crc, 0o100644), ("cpio-odc", .odc, 0o100644), ("cpio-device", .newc, 0o020600),
        ]
        var archives: [(name: String, bytes: Data)] = []
        for kind in kinds {
            var builder = Cpio()
            for entry in names { builder.record(entry, payload: payload, variant: kind.variant, mode: kind.mode) }
            builder.trailer(kind.variant)
            archives.append((kind.name, builder.data))
        }
        var plain = ArArchiveBuilder(), extended = ArArchiveBuilder()
        for index in 0..<count { plain.member("page-\(index).o", payload: payload) }
        for entry in names { extended.extended(entry, payload: payload) }
        var arj = SequentialARJHeader(name: "probe.arj", fileType: 2).bytes
        for entry in names { arj += SequentialARJHeader(name: entry, payload: payload, flags: 0x10).bytes + payload }
        archives += [("ar-plain", plain.data), ("ar-extended", extended.data), ("arj", Data(arj + SequentialARJHeader.endMarker))]
        return archives
    }

    /// 最初の一回を暖機として捨て、続く 9 回の中央値を出す。
    private func report(_ label: String, _ metric: String, _ body: () throws -> Void) throws {
        var samples: [UInt64] = []
        for _ in 0..<10 {
            let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            try body()
            samples.append(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start)
        }
        let median = Double(samples.dropFirst().sorted()[4]) / 1e6
        print("KAITOKIT-PROBE\tsequential\t\(label)\t\(metric)_ms\t\(String(format: "%.3f", median))")
    }
}

// MARK: - 書庫と source

/// ARJ の header 一つ。main header（file type 2）は本文を持たない。
private struct SequentialARJHeader {
    static let endMarker: [UInt8] = [0x60, 0xEA, 0, 0]
    var name: String
    var comment = ""
    var payload: [UInt8] = []
    var fileType: UInt8 = 0
    var flags: UInt8 = 0
    var method: UInt8 = 0
    /// first header の末尾に足す byte（extended file position など）。
    var extra: [UInt8] = []
    /// 拡張 header の本文の長さ。
    var extended: [Int] = []

    var bytes: [UInt8] {
        var basic: [UInt8] = [UInt8(30 + extra.count), 11, 1, 0, flags, method, fileType, 0]
        basic.appendLittleEndian(UInt32(0x585D6000))        // 2024-02-29 12:00:00
        basic.appendLittleEndian(UInt32(payload.count))
        basic.appendLittleEndian(UInt32(payload.count))
        basic.appendLittleEndian(CRC32.checksum(payload))
        basic += [0, 0, 0x20, 0, 0, 0] + extra + Array(name.utf8) + [0] + Array(comment.utf8) + [0]
        var result: [UInt8] = [0x60, 0xEA]
        result.appendLittleEndian(UInt16(basic.count))
        result += basic
        result.appendLittleEndian(CRC32.checksum(basic))
        for count in extended {
            result.appendLittleEndian(UInt16(count))
            result += Array(repeating: 0xA5, count: count) + [0, 0, 0, 0]
        }
        return result + [0, 0]
    }
}

/// 指定した位置に触れる読み出しをすべて EIO にする source。
private final class FailingByteSource: ByteSource, @unchecked Sendable {
    private let base: any ByteSource
    private let lock = NSLock()
    private var failure = UInt64.max
    var length: UInt64 { base.length }

    init(_ base: any ByteSource) { self.base = base }
    func fail(at offset: Int) { lock.withLock { failure = UInt64(offset) } }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        let failure = lock.withLock { failure }
        guard failure < offset || failure - offset >= UInt64(buffer.count) else { throw KaitoError.io(EIO) }
        return try base.read(into: buffer, at: offset)
    }
}

/// 長さを変えずに、指定した位置から先で 0 byte を返す source。
private final class EndingByteSource: ByteSource, @unchecked Sendable {
    private let base: any ByteSource
    private let lock = NSLock()
    private var end = UInt64.max
    var length: UInt64 { base.length }

    init(_ base: any ByteSource) { self.base = base }
    func end(at offset: Int) { lock.withLock { end = UInt64(offset) } }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        let end = lock.withLock { end }
        guard offset < end else { return 0 }
        let count = Int(min(UInt64(buffer.count), end - offset))
        return try base.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<count]), at: offset)
    }
}

private struct RepeatingByteSource: ByteSource {
    let byte: UInt8
    let length: UInt64

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        guard offset < length else { return 0 }
        let count = min(buffer.count, Int(length - offset))
        UnsafeMutableRawBufferPointer(rebasing: buffer[..<count]).initializeMemory(as: UInt8.self, repeating: byte)
        return count
    }
}
