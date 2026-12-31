import Foundation
@testable import KaitoKit
import XCTest

/// zstd・lzip・pbzx を単一 entry として開く reader が枠を歩く回数と、枠から決める合計サイズ・直列と並列の選択・
/// 誤りの順を確かめる。
final class SingleFileOpenScanCountTests: XCTestCase {
    // MARK: - 入力

    private static let body = ParallelXZTestSupport.random(64 * 1_024)
    /// 先読みの 4 KiB より大きいので、枠を歩くと block ごとに一度 source を読む。
    private static let zstdBlockSize = 16 * 1_024
    private static let skippable = join(little(0x184d_2a50, 4), little(3, 4), Data([1, 2, 3]))

    private static func join(_ parts: Data...) -> Data { parts.reduce(Data(), +) }

    private static func little(_ value: UInt64, _ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    private static func big(_ value: Int) -> Data {
        Data((0..<8).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    /// 生の block だけの frame。declared でなければ展開後サイズを書かず、128 KiB の window を宣言する。
    private static func zstdFrame(_ contents: Data? = nil, declared: Bool = true) -> Data {
        let body = contents ?? Self.body
        precondition(body.count % zstdBlockSize == 0)
        var frame = little(ZstdFrameHeader.magic, 4)
        frame.append(declared ? join(Data([0xa0]), little(UInt64(body.count), 4)) : Data([0x00, 0x38]))
        for start in stride(from: 0, to: body.count, by: zstdBlockSize) {
            let last = start + zstdBlockSize == body.count
            frame.append(little(UInt64(zstdBlockSize << 3) | (last ? 1 : 0), 3))
            frame.append(body[start..<(start + zstdBlockSize)])
        }
        return frame
    }

    private static func pbzx(_ chunks: Data...) -> Data {
        chunks.reduce(join(Data(PbzxHeader.magic), big(1 << 20)), +)
    }

    private static func rawChunk() -> Data { join(big(body.count), big(body.count), body) }

    /// 展開後 9,000 byte の XZ chunk 二つ。
    private static func xzChunks() throws -> Data { Data(try TestFixtures.base64("pbzx/text.pbzx").dropFirst(PbzxHeader.size)) }

    // MARK: - 補助

    private struct Outcome: Equatable {
        var bytes = Data()
        var error: KaitoError?
    }

    private func outcome(_ make: () throws -> EntryStream) -> Outcome {
        var result = Outcome(), buffer = [UInt8](repeating: 0, count: 10_007)
        do {
            let stream = try make()
            while true {
                let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
                if count == 0 { return result }
                result.bytes.append(contentsOf: buffer.prefix(count))
            }
        } catch {
            XCTAssertTrue(error is KaitoError, "\(error)")
            result.error = error as? KaitoError
            return result
        }
    }

    private func failure(_ body: () throws -> Void) -> KaitoError? {
        do { try body(); return nil } catch { return error as? KaitoError }
    }

    private func openReader(_ format: ArchiveFormat, _ source: any ByteSource, limits: ReadLimits = ReadLimits(),
                            threads: Int) throws -> SingleFileReader {
        try SingleFileReader(source: source, format: format,
                             options: ReaderOptions(limits: limits, decodeThreads: threads), fallbackFileName: nil)
    }

    private func isParallel(_ stream: EntryStream) throws -> Bool {
        try XCTUnwrap(Mirror(reflecting: stream).descendant("decompressor")) is ParallelIndependentDecompressor
    }

    // MARK: - 選択と誤り

    private struct Case {
        let name: String
        let format: ArchiveFormat
        let bytes: Data
        var limits = ReadLimits()
        let size: Int?
        let parallel: Bool
    }

    private func cases() throws -> [Case] {
        let size = Self.body.count
        let frame = Self.zstdFrame(), unsized = Self.zstdFrame(declared: false), skip = Self.skippable
        let member = try TestFixtures.base64("lzip/text.lz")
        let memberSize = Int(try LzipMemberIndex(source: DataByteSource(member), limits: ReadLimits()).totalDataSize)
        let raw = Self.rawChunk(), xz = try Self.xzChunks(), mixedSize = 2 * size + 18_000
        var badXZ = xz
        // 最初の XZ stream header の CRC32。chunk 表は正しいまま、XZ の枠だけが壊れる。
        badXZ[16 + 8] ^= 1
        return [
            Case(name: "zstd 宣言あり", format: .zstd, bytes: Self.join(frame, frame, frame), size: 3 * size, parallel: true),
            Case(name: "zstd 一つ", format: .zstd, bytes: frame, size: size, parallel: false),
            Case(name: "zstd skippable を挟む", format: .zstd, bytes: Self.join(skip, frame, skip, skip, frame, skip),
                 size: 2 * size, parallel: true),
            Case(name: "zstd 一つと skippable", format: .zstd, bytes: Self.join(skip, frame, skip), size: size, parallel: false),
            Case(name: "zstd skippable だけ", format: .zstd, bytes: Self.join(skip, skip), size: 0, parallel: false),
            Case(name: "zstd 先頭が宣言なし", format: .zstd, bytes: Self.join(unsized, frame, frame), size: nil, parallel: false),
            Case(name: "zstd 途中が宣言なし", format: .zstd, bytes: Self.join(frame, unsized, frame), size: nil, parallel: false),
            Case(name: "zstd 末尾が宣言なし", format: .zstd, bytes: Self.join(frame, frame, unsized), size: nil, parallel: false),
            Case(name: "zstd 記録数の上限ちょうど", format: .zstd, bytes: Self.join(frame, skip, frame, frame),
                 limits: ReadLimits(maxMetadataRecordCount: 3), size: 3 * size, parallel: true),
            Case(name: "zstd 記録数の上限超過", format: .zstd, bytes: Self.join(frame, frame, frame),
                 limits: ReadLimits(maxMetadataRecordCount: 2), size: 3 * size, parallel: false),
            Case(name: "zstd 予算不足", format: .zstd, bytes: Self.join(frame, frame),
                 limits: ReadLimits(parallelDecodeMemory: 1), size: 2 * size, parallel: false),
            Case(name: "lzip 三つ", format: .lzip, bytes: Self.join(member, member, member), size: 3 * memberSize,
                 parallel: true),
            Case(name: "lzip 一つ", format: .lzip, bytes: member, size: memberSize, parallel: false),
            Case(name: "lzip 予算不足", format: .lzip, bytes: Self.join(member, member),
                 limits: ReadLimits(parallelDecodeMemory: 1), size: 2 * memberSize, parallel: false),
            Case(name: "pbzx 生と XZ", format: .pbzx, bytes: Self.pbzx(raw, xz, raw), size: mixedSize, parallel: true),
            Case(name: "pbzx 一つ", format: .pbzx, bytes: Self.pbzx(raw), size: size, parallel: false),
            Case(name: "pbzx chunk なし", format: .pbzx, bytes: Self.pbzx(), size: 0, parallel: false),
            Case(name: "pbzx 壊れた XZ の枠", format: .pbzx, bytes: Self.pbzx(raw, badXZ, raw), size: mixedSize, parallel: false),
            Case(name: "pbzx 予算不足", format: .pbzx, bytes: Self.pbzx(raw, raw),
                 limits: ReadLimits(parallelDecodeMemory: 1), size: 2 * size, parallel: false)
        ]
    }

    /// 同じ reader の一つ目の stream も二つ目の stream も、同じ decoder を選び、直列の decoder と同じ結果を返す。
    func testEveryStreamSelectsTheSameDecoderAndOutput() throws {
        for item in try cases() {
            let source = DataByteSource(item.bytes), size = item.size.map(UInt64.init)
            let expected = outcome {
                let serial = try SingleFileReader.makeDecompressor(format: item.format, source: source, limits: item.limits)
                return try EntryStream(decompressor: serial, length: size, expectedCRC32: nil, entryIndex: 0, limits: item.limits)
            }
            XCTAssertEqual(expected.error == nil, item.name != "pbzx 壊れた XZ の枠", item.name)
            for threads in [1, 2, 8] {
                let reader = try openReader(item.format, source, limits: item.limits, threads: threads)
                XCTAssertEqual(reader.entries[0].uncompressedSize, size, item.name)
                for turn in 1...2 {
                    let label = "\(item.name) threads=\(threads) stream=\(turn)"
                    let stream = try reader.stream(for: reader.entries[0], limits: item.limits)
                    XCTAssertEqual(try isParallel(stream), threads > 1 && item.parallel, label)
                    XCTAssertEqual(outcome { stream }, expected, label)
                }
                let staging = try reader.stagingStream(limits: item.limits, recorder: nil)
                XCTAssertEqual(try isParallel(staging), threads > 1 && item.parallel, item.name)
                XCTAssertEqual(outcome { staging }, expected, item.name)
            }
        }
    }

    /// 展開用の stream は open 時より狭い maxEntrySize を使う。収まるなら同じ選択をし、収まらないなら
    /// その上限で枠を歩いたときの誤りになる。
    func testStreamLimitsThatDifferFromTheOpenLimits() throws {
        let member = try TestFixtures.base64("lzip/text.lz")
        let memberSize = try LzipMemberIndex(source: DataByteSource(member), limits: ReadLimits()).totalDataSize
        let frame = Self.zstdFrame(), raw = Self.rawChunk(), size = UInt64(Self.body.count)
        let inputs: [(format: ArchiveFormat, bytes: Data, unit: UInt64)] = [
            (.zstd, Self.join(frame, frame, frame), size), (.lzip, Self.join(member, member, member), memberSize),
            (.pbzx, Self.pbzx(raw, raw, raw), size)
        ]
        for (format, bytes, unit) in inputs {
            for threads in [1, 8] {
                let reader = try openReader(format, DataByteSource(bytes), threads: threads)
                let entry = reader.entries[0], whole = outcome { try reader.stream(for: entry, limits: ReadLimits()) }
                XCTAssertNil(whole.error)
                XCTAssertEqual(whole.bytes.count, Int(3 * unit))
                let exact = try reader.stream(for: entry, limits: ReadLimits(maxEntrySize: 3 * unit))
                XCTAssertEqual(try isParallel(exact), threads > 1, "\(format)")
                XCTAssertEqual(outcome { exact }, whole, "\(format)")
                // lzip は後ろの member から足すので、二つ目で超えた合計を報告する。他は stream が全体の長さで拒む。
                for (limit, reported) in [(3 * unit - 1, 3 * unit), (2 * unit - 1, format == .lzip ? 2 * unit : 3 * unit)] {
                    XCTAssertEqual(outcome { try reader.stream(for: entry, limits: ReadLimits(maxEntrySize: limit)) },
                                   Outcome(error: .limitExceeded("size \(reported) exceeds limit \(limit)")), "\(format)")
                }
                // 記録数の上限だけが違う stream は、その上限で歩いた結果に従う。
                let limits = ReadLimits(maxMetadataRecordCount: 2)
                let counted = outcome { try reader.stream(for: entry, limits: limits) }
                switch format {
                case .zstd:
                    XCTAssertFalse(try isParallel(reader.stream(for: entry, limits: limits)))
                    XCTAssertEqual(counted, whole)
                case .lzip:
                    XCTAssertEqual(counted, Outcome(error: .limitExceeded("lzip member count")))
                default:
                    XCTAssertFalse(try isParallel(reader.stream(for: entry, limits: limits)))
                    XCTAssertEqual(counted, Outcome(bytes: Self.join(Self.body, Self.body),
                                                    error: .limitExceeded("pbzx chunk count")))
                }
                // 辞書の上限が違う stream も同じ。
                let narrow = outcome { try reader.stream(for: entry, limits: ReadLimits(maxDictionarySize: 4_096)) }
                switch format {
                case .zstd: XCTAssertEqual(narrow, Outcome(error: .limitExceeded("size \(size) exceeds limit 4096")))
                case .lzip: XCTAssertEqual(narrow.error, .limitExceeded("size 1048576 exceeds limit 4096"))
                default: XCTAssertEqual(narrow, whole)
                }
                XCTAssertEqual(outcome { try reader.stream(for: entry, limits: ReadLimits()) }, whole, "\(format)")
            }
        }
        // open 時に記録数を超えた zstd も、広い上限の stream では並列に戻る。
        let reader = try openReader(.zstd, DataByteSource(Self.join(frame, frame, frame)),
                                    limits: ReadLimits(maxMetadataRecordCount: 2), threads: 8)
        XCTAssertTrue(try isParallel(reader.stream(for: reader.entries[0], limits: ReadLimits())))
    }

    func testOpenReportsTheFirstStructureOrLimitError() throws {
        let frame = Self.zstdFrame(), unsized = Self.zstdFrame(declared: false), size = UInt64(Self.body.count)
        let raw = Self.rawChunk(), member = try TestFixtures.base64("lzip/text.lz")
        var badMember = member
        badMember[0] ^= 1
        let noFrame = Data([1, 2, 3, 4]), one = ReadLimits(maxMetadataRecordCount: 1), limit = 2 * size - 1
        let overTotal = KaitoError.limitExceeded("size \(2 * size) exceeds limit \(limit)")
        let inputs: [(name: String, format: ArchiveFormat, bytes: Data, limits: ReadLimits, error: KaitoError)] = [
            ("zstd 空", .zstd, Data(), ReadLimits(), .truncated),
            ("zstd 半端な末尾", .zstd, Self.join(frame, Data([1, 2, 3])), ReadLimits(), .truncated),
            ("zstd 切断", .zstd, Self.join(frame, Data(frame.dropLast())), ReadLimits(), .truncated),
            ("zstd magic", .zstd, Self.join(frame, noFrame), ReadLimits(), .malformed("zstd frame magic")),
            ("zstd 宣言なしの後の magic", .zstd, Self.join(unsized, noFrame), ReadLimits(), .malformed("zstd frame magic")),
            ("zstd 記録数超過の後の magic", .zstd, Self.join(frame, frame, noFrame), one, .malformed("zstd frame magic")),
            ("zstd 合計", .zstd, Self.join(frame, frame, noFrame), ReadLimits(maxEntrySize: limit), overTotal),
            ("zstd 宣言なしの後の合計", .zstd, Self.join(unsized, frame, frame), ReadLimits(maxEntrySize: limit), overTotal),
            ("lzip 記録数", .lzip, Self.join(member, member), one, .limitExceeded("lzip member count")),
            ("lzip 先頭の magic", .lzip, Self.join(badMember, member), one, .malformed("lzip member magic is missing")),
            ("lzip 途中の magic", .lzip, Self.join(member, badMember), one, .malformed("lzip member magic is missing")),
            ("pbzx 記録数", .pbzx, Self.pbzx(raw, raw), one, .limitExceeded("pbzx chunk count")),
            ("pbzx 記録数より先の切断", .pbzx, Self.pbzx(raw, Data([0])), one, .truncated),
            ("pbzx 記録数より先の合計", .pbzx, Self.pbzx(raw, raw),
             ReadLimits(maxEntrySize: limit, maxMetadataRecordCount: 1), overTotal),
            ("pbzx chunk の上限", .pbzx, Self.pbzx(raw, Self.join(Self.big((1 << 20) + 1), Self.big(0))), ReadLimits(),
             .malformed("pbzx chunk exceeds the declared chunk size"))
        ]
        for item in inputs {
            for threads in [1, 8] {
                XCTAssertEqual(failure {
                    _ = try openReader(item.format, DataByteSource(item.bytes), limits: item.limits, threads: threads)
                }, item.error, "\(item.name) threads=\(threads)")
            }
        }
    }

    func testEntriesOfOtherReadersAreRejected() throws {
        let archive = DataByteSource(Self.zstdFrame())
        let reader = try openReader(.zstd, archive, threads: 1)
        let renamed = try SingleFileReader(source: archive, format: .zstd, options: ReaderOptions(), fallbackFileName: "other")
        let tar = try TarReader(source: DataByteSource(TarTestSupport.makeTar(entries: [
            HandTarEntry(name: "a"), HandTarEntry(name: "b")
        ])), options: ReaderOptions())
        for foreign in [renamed.entries[0], tar.entries[0], tar.entries[1]] {
            XCTAssertEqual(failure { _ = try reader.stream(for: foreign, limits: ReadLimits()) },
                           .notFound("single-file entry index \(foreign.index)"))
        }
    }

    // MARK: - ZstdInput の補充

    /// 指定した回だけ失敗し、他は 1,000 byte ずつ返す。
    private final class InterruptedSource: ByteSource, @unchecked Sendable {
        let bytes: Data
        let failures: Set<Int>
        private let lock = NSLock()
        private var calls = 0
        var length: UInt64 { UInt64(bytes.count) }
        init(_ bytes: Data, failures: Set<Int>) { self.bytes = bytes; self.failures = failures }
        func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
            let call = lock.withLock { calls += 1; return calls }
            if failures.contains(call) { throw KaitoError.io(5) }
            let start = Int(offset), count = min(1_000, buffer.count, bytes.count - start)
            bytes.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[start..<(start + count)])) }
            return count
        }
    }

    /// 先読みの補充が途中で失敗しても位置は進まず、半端に読んだ byte も返さない。次の呼出しは同じ位置から読む。
    func testZstdInputRefillFailureKeepsThePosition() throws {
        let bytes = Data(Self.body.prefix(9_000))
        // 4,096 byte の補充は 5 回の読出し。最初の補充の 3 回目、二度目の補充の先頭、最後の短い補充で失敗する。
        let input = try ZstdInput(source: InterruptedSource(bytes, failures: [3, 9, 15]), offset: 0, size: UInt64(bytes.count))
        var actual = Data(), failures = 0
        while input.remaining > 0 {
            let position = input.position
            do { actual.append(try input.byte()) } catch {
                XCTAssertEqual(error as? KaitoError, .io(5))
                XCTAssertEqual(input.position, position)
                failures += 1
            }
        }
        XCTAssertEqual(failures, 3)
        XCTAssertEqual(actual, bytes)
        XCTAssertEqual(failure { _ = try input.byte() }, .truncated)
    }

    // MARK: - 読出し回数

    /// 一つの stream が source を読む回数。作るときと、最後まで読むときに分ける。
    private struct StreamReads: Equatable {
        let creating: Int
        let draining: Int
    }

    private func reads(_ source: CallCountingByteSource, _ make: () throws -> any Decompressor) throws -> StreamReads {
        source.reset()
        let decoder = try make(), created = source.readCount
        _ = try drain(decoder, bufferSize: 65_537)
        return StreamReads(creating: created, draining: source.readCount - created)
    }

    /// reader を開く回数と、続けて作る二つの stream の回数。`streamLimits` は stream にだけ渡す。
    private func readerReads(_ format: ArchiveFormat, _ bytes: Data, threads: Int = 8,
                             streamLimits: ReadLimits = ReadLimits()) throws -> (opening: Int, streams: [StreamReads]) {
        let source = CallCountingByteSource(DataByteSource(bytes))
        let reader = try openReader(format, source, threads: threads), opened = source.readCount
        return (opened, try (0..<2).map { _ in
            source.reset()
            let stream = try reader.stream(for: reader.entries[0], limits: streamLimits), created = source.readCount
            _ = try drain(stream, bufferSize: 65_537)
            return StreamReads(creating: created, draining: source.readCount - created)
        })
    }

    func testZstdStreamReadCounts() throws {
        let frame = Self.zstdFrame(), unsized = Self.zstdFrame(declared: false), blocks = Self.body.count / Self.zstdBlockSize
        // 宣言のない frame では、並列の単位を集める走査はその header で止まる。
        for (bytes, frames, rescan) in [(frame, 1, blocks), (Self.join(frame, frame, frame), 3, 3 * blocks),
                                        (Self.join(frame, unsized, frame), 3, blocks + 1)] {
            let source = CallCountingByteSource(DataByteSource(bytes))
            let fresh = try reads(source) { try ZstdDecompressor.parallel(source: source, limits: ReadLimits(), workers: 8) }
            XCTAssertEqual(fresh.creating, rescan)
            // reader の stream は open 時の索引を使い、作るときに source を読まない。
            let reused = StreamReads(creating: 0, draining: fresh.draining)
            let actual = try readerReads(.zstd, bytes)
            XCTAssertEqual(actual.opening, frames * blocks)
            XCTAssertEqual(actual.streams, [reused, reused])
        }
    }

    func testLzipStreamReadCounts() throws {
        let member = try TestFixtures.base64("lzip/text.lz")
        for members in [1, 3] {
            let bytes = (0..<members).reduce(Data()) { data, _ in data + member }
            let source = CallCountingByteSource(DataByteSource(bytes))
            // 先頭の header と、member ごとの trailer と header。
            let scan = 1 + 2 * members
            XCTAssertEqual(try LzipMemberIndex(source: source, limits: ReadLimits()).members.count, members)
            XCTAssertEqual(source.readCount, scan)
            // 本文は member ごとに一度で読める長さ。並列の単位も直列の decoder も、同じ索引を使う。
            let fresh = try reads(source) { try LzipDecompressor.parallel(source: source, limits: ReadLimits(), workers: 8) }
            XCTAssertEqual(fresh, StreamReads(creating: scan, draining: members))
            for threads in [1, 8] {
                let actual = try readerReads(.lzip, bytes, threads: threads), reused = StreamReads(creating: 0, draining: members)
                XCTAssertEqual(actual.opening, scan)
                XCTAssertEqual(actual.streams, [reused, reused])
            }
        }
    }

    func testPbzxStreamReadCounts() throws {
        let raw = Self.rawChunk(), xz = try Self.xzChunks()
        for (bytes, count) in [(Self.pbzx(raw), 1), (Self.pbzx(raw, xz, raw), 4)] {
            let source = CallCountingByteSource(DataByteSource(bytes))
            let fresh = try reads(source) { try PbzxDecompressor.parallel(source: source, limits: ReadLimits(), workers: 8) }
            let actual = try readerReads(.pbzx, bytes), reused: StreamReads
            if count == 1 {
                // 並列にならない chunk 数なら本文は読まない。直列の decoder は自分で header を読む。
                XCTAssertEqual(fresh.creating, 3)
                XCTAssertEqual(actual.opening, 2)
                reused = StreamReads(creating: 1, draining: fresh.draining)
            } else {
                // chunk 表に加えて、本文の先頭と XZ の枠も open 時に一度だけ読む。
                XCTAssertGreaterThan(fresh.creating, 1 + 2 * count)
                XCTAssertEqual(actual.opening, fresh.creating)
                reused = StreamReads(creating: 0, draining: fresh.draining)
            }
            XCTAssertEqual(actual.streams, [reused, reused])
            // 直列でだけ読む reader は本文を先に読まない。
            XCTAssertEqual(try readerReads(.pbzx, bytes, threads: 1).opening, 1 + count)
        }
    }

    /// maxEntrySize だけが open 時より狭く、合計が収まる stream も、open 時の索引を使う。open 時と同じ上限の
    /// stream（作るときの回数は上の test が固定する）と同じ回数しか読まない。
    func testStreamsWithANarrowerEntryLimitReadAsOften() throws {
        let frame = Self.zstdFrame(), unsized = Self.zstdFrame(declared: false), raw = Self.rawChunk()
        let member = try TestFixtures.base64("lzip/text.lz"), size = UInt64(Self.body.count)
        let memberSize = try LzipMemberIndex(source: DataByteSource(member), limits: ReadLimits()).totalDataSize
        let inputs: [(format: ArchiveFormat, bytes: Data, total: UInt64)] = [
            (.zstd, Self.join(frame, frame, frame), 3 * size), (.zstd, Self.join(frame, unsized, frame), 3 * size),
            (.lzip, Self.join(member, member, member), 3 * memberSize),
            (.pbzx, Self.pbzx(raw, try Self.xzChunks(), raw), 2 * size + 18_000)
        ]
        for (format, bytes, total) in inputs {
            for threads in [1, 8] {
                let same = try readerReads(format, bytes, threads: threads)
                let narrow = try readerReads(format, bytes, threads: threads, streamLimits: ReadLimits(maxEntrySize: total))
                XCTAssertEqual(narrow.streams, same.streams, "\(format) threads=\(threads)")
            }
        }
    }

    /// 展開量の上限を付けて container を開くと、展開用の stream の maxEntrySize だけが狭くなる。読む回数は変わらない。
    func testExpansionLimitDoesNotAddReads() throws {
        let tar = try TarTestSupport.makeTar(entries: [HandTarEntry(name: "a.bin", contents: Data(Self.body.prefix(64_000)))])
        let half = 2 * Self.zstdBlockSize
        let bytes = Self.join(Self.zstdFrame(Data(tar.prefix(half))), Self.zstdFrame(Data(tar.dropFirst(half))))
        func count(_ expansion: ArchiveExpansionLimit?) throws -> Int {
            let source = CallCountingByteSource(DataByteSource(bytes))
            var options = ReaderOptions(decodeThreads: 8)
            options.expansionLimit = expansion
            let archive = try ArchiveReader.open(source: source, sourceURL: URL(fileURLWithPath: "/tmp/bundle.tar.zst"),
                                                 options: options)
            XCTAssertEqual(archive.entries.map(\.name), ["a.bin"])
            return source.readCount
        }
        let limit = ArchiveExpansionLimit(minimumAllowance: UInt64(tar.count), maximumRatio: 1)
        XCTAssertEqual(try count(limit), try count(nil))
    }

    /// 公開 API で開き、stream を作り、最初の 1 byte を読むまでの回数。
    /// 単位が一つの入力は thread 数によらず直列で、並列の単位を集める走査が加わらない。
    func testArchiveReaderReadsUntilTheFirstByte() throws {
        let tar = try TarTestSupport.makeTar(entries: [HandTarEntry(name: "a.bin", contents: Data(Self.body.prefix(64_000)))])
        let packedTar = Self.zstdFrame(tar)
        let member = try TestFixtures.base64("lzip/text.lz")
        let inputs: [(name: String, bytes: Data)] = [
            ("body.zst", Self.zstdFrame()), ("bundle.tar.zst", packedTar),
            ("text.lz", member), ("bundle.tar.lz", try TestFixtures.base64("lzip/bundle.tar.lz")),
            ("Payload", Self.pbzx(Self.rawChunk()))
        ]
        for item in inputs {
            func count(threads: Int) throws -> Int {
                let source = CallCountingByteSource(DataByteSource(item.bytes))
                let archive = try ArchiveReader.open(source: source, sourceURL: URL(fileURLWithPath: "/tmp/" + item.name),
                                                     options: ReaderOptions(decodeThreads: threads))
                let entry = try XCTUnwrap(archive.entries.first { $0.uncompressedSize ?? 0 > 0 })
                var byte: UInt8 = 0
                let stream = try archive.stream(entry)
                XCTAssertEqual(try withUnsafeMutableBytes(of: &byte) { try stream.read(into: $0) }, 1, item.name)
                return source.readCount
            }
            XCTAssertEqual(try count(threads: 8), try count(threads: 1), item.name)
        }
    }
}
