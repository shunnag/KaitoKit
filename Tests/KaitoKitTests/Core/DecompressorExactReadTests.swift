import Foundation
@testable import KaitoKit
import XCTest

/// decoder の出力を宣言長で打ち切る側の読み方と終端検査（7z の filter が入力に対して行う）と、形式の reader が共有する
/// 小さな helper（誤りの読み替え、一覧の index、metadata の見積り）。
final class DecompressorExactReadTests: XCTestCase {
    // MARK: - 7z filter の終端検査

    /// 宣言長の後に byte が残る入力も、0 byte を返すのに終わらない入力も、呼出側の同じ error になる。
    func testFiltersRejectInputBeyondTheDeclaredSize() throws {
        for (label, message, make) in Self.filters {
            for end in [ScriptedDecompressor.End.extraByte, .extraByteAndFinished, .stalled] {
                let input = ScriptedDecompressor(Self.payload, end: end)
                XCTAssertEqual(Self.failure { try Self.readToEnd(make(input)) }, .malformed(message), "\(label), \(end)")
                XCTAssertEqual(input.probeSizes, [1], "\(label), \(end)")
            }
        }
    }

    /// 終端を 0 byte の読み出しで初めて知らせる decoder は受け付け、既に終わった decoder は読まない。
    func testFiltersAcceptInputThatEndsAtTheDeclaredSize() throws {
        for (label, _, make) in Self.filters {
            for (end, probes) in [(ScriptedDecompressor.End.finished, []), (.finishesOnRead, [1])] {
                let input = ScriptedDecompressor(Self.payload, end: end)
                let decoder = try make(input)
                XCTAssertEqual(try Self.readToEnd(decoder), Self.payload, "\(label), \(end)")
                XCTAssertTrue(decoder.isFinished, "\(label), \(end)")
                XCTAssertEqual(input.probeSizes, probes, "\(label), \(end)")
            }
        }
    }

    /// 終端の読み出しが投げた error は、呼出側の error に置き換えない。
    func testFiltersPropagateTheErrorOfTheFinalRead() throws {
        for (label, _, make) in Self.filters {
            let input = ScriptedDecompressor(Self.payload, end: .failing(.checksumMismatch(entry: 7)))
            XCTAssertEqual(Self.failure { try Self.readToEnd(make(input)) }, .checksumMismatch(entry: 7), label)
        }
    }

    /// BCJ2 は main・call・jump・range の順に終端を調べ、最初の違反を返す。
    func testBCJ2ReportsTheFirstUnfinishedStream() throws {
        let labels = ["main", "call", "jump", "range"]
        for first in labels.indices {
            let streams = labels.indices.map { index in
                ScriptedDecompressor(index == 0 ? Self.payload : index == 3 ? [0, 0, 0, 0, 0] : [],
                                     end: index >= first ? .extraByte : .finishesOnRead)
            }
            let decoder = try BCJ2Decompressor(main: streams[0], call: streams[1], jump: streams[2], range: streams[3],
                                               expectedSize: UInt64(Self.payload.count))
            XCTAssertEqual(Self.failure { try Self.readToEnd(decoder) },
                           .malformed("BCJ2 \(labels[first]) stream exceeds its declared size"))
            XCTAssertEqual(streams.map(\.probeSizes.count), labels.indices.map { $0 <= first ? 1 : 0 }, labels[first])
        }
    }

    // MARK: - readExactly

    func testReadExactlyJoinsShortReads() throws {
        for maximumRead in [1, 3, 10, 64] {
            let decoder = ScriptedDecompressor(Self.payload, end: .finished, maximumRead: maximumRead)
            XCTAssertEqual(try Self.readExactly(Self.payload.count, from: decoder), Self.payload)
            XCTAssertTrue(decoder.isFinished)
        }
        // 要求した分だけを読み、残りは decoder に置く。空の buffer では読まない。
        let decoder = ScriptedDecompressor(Self.payload, end: .finished)
        XCTAssertEqual(try Self.readExactly(4, from: decoder), Array("exac".utf8))
        XCTAssertEqual(try Self.readExactly(0, from: decoder), [])
        XCTAssertEqual(try Self.readExactly(6, from: decoder), Array("t read".utf8))
        XCTAssertEqual(decoder.probeSizes, [])
    }

    func testReadExactlyReportsAShortStreamAsTruncated() {
        for end in [ScriptedDecompressor.End.finished, .finishesOnRead, .stalled] {
            let decoder = ScriptedDecompressor(Self.payload, end: end, maximumRead: 3)
            XCTAssertEqual(Self.failure { try Self.readExactly(Self.payload.count + 1, from: decoder) }, .truncated, "\(end)")
        }
        // 渡した範囲より多い byte 数を返す decoder も受け付けない。
        XCTAssertEqual(Self.failure { try Self.readExactly(4, from: OverreportingDecompressor()) }, .truncated)
        let failing = ScriptedDecompressor(Self.payload, end: .failing(.checksumMismatch(entry: 7)))
        XCTAssertEqual(Self.failure { try Self.readExactly(Self.payload.count + 1, from: failing) }, .checksumMismatch(entry: 7))
    }

    // MARK: - requireEnd

    func testRequireEndThrowsTheCallersErrorOnlyForUnfinishedOutput() throws {
        let callers = KaitoError.malformed("caller")
        for (end, expected, probes) in [
            (ScriptedDecompressor.End.finished, nil, []),
            (.finishesOnRead, nil, [1]),
            (.extraByte, callers, [1]),
            (.extraByteAndFinished, callers, [1]),
            (.stalled, callers, [1]),
            (.failing(.io(5)), .io(5), [1]),
        ] as [(ScriptedDecompressor.End, KaitoError?, [Int])] {
            let decoder = ScriptedDecompressor(Self.payload, end: end)
            XCTAssertEqual(try Self.readExactly(Self.payload.count, from: decoder), Self.payload)
            var evaluated = 0
            func error() -> KaitoError { evaluated += 1; return callers }
            XCTAssertEqual(Self.failure { try decoder.requireEnd(orThrow: error()) }, expected, "\(end)")
            XCTAssertEqual(decoder.probeSizes, probes, "\(end)")
            // 呼出側の error は、投げるときだけ組み立てる。
            XCTAssertEqual(evaluated, expected == callers ? 1 : 0, "\(end)")
        }
    }

    /// 足りない出力は終端検査より先に `.truncated` になる。
    func testShortOutputIsReportedBeforeTheEndCheck() {
        for end in [ScriptedDecompressor.End.finished, .finishesOnRead, .stalled] {
            let decoder = ScriptedDecompressor(Self.payload, end: end)
            XCTAssertEqual(Self.failure {
                _ = try Self.readExactly(Self.payload.count + 1, from: decoder)
                try decoder.requireEnd(orThrow: .malformed("caller"))
            }, .truncated, "\(end)")
        }
    }

    // MARK: - 誤りの読み替え

    /// 暗号化された入力の構造の破損だけを、誤った password として報告する。
    func testOnlyStructuralErrorsBecomeWrongPassword() {
        for error: KaitoError in [.malformed("x"), .truncated, .checksumMismatch(entry: 3)] {
            XCTAssertEqual(KaitoError.wrongPasswordIfStructural(error) as? KaitoError, .wrongPassword, "\(error)")
        }
        for error: KaitoError in [.unsupportedFormat, .unsupportedMethod("x"), .passwordRequired, .wrongPassword,
                                  .limitExceeded("x"), .io(5), .notFound("x")] {
            XCTAssertEqual(KaitoError.wrongPasswordIfStructural(error) as? KaitoError, error, "\(error)")
        }
        XCTAssertTrue(KaitoError.wrongPasswordIfStructural(CancellationError()) is CancellationError)
    }

    // MARK: - 一覧の index と metadata の見積り

    /// 同じ index でも、別の一覧の entry は受け付けない。
    func testRecordIndexAcceptsOnlyEntriesOfTheList() throws {
        func entries(_ names: [String]) throws -> [ArchiveEntry] {
            try ArchiveReader.open(data: TarTestSupport.makeTar(entries: names.map { HandTarEntry(name: $0) })).entries
        }
        let list = try entries(["a", "b"]), other = try entries(["a", "c", "d"])
        XCTAssertEqual(try list.map { try list.recordIndex(of: $0, label: "udf") }, [0, 1])
        for foreign in other.dropFirst() {
            XCTAssertEqual(Self.failure { try list.recordIndex(of: foreign, label: "udf") },
                           .notFound("udf entry index \(foreign.index)"))
        }
        XCTAssertEqual(Self.failure { try [ArchiveEntry]().recordIndex(of: list[0], label: "hfs+") }, .notFound("hfs+ entry index 0"))
    }

    func testEntryChargeMatchesTheCpioAndXarFormula() throws {
        let name = "dir/é", components = ["dir", "é"], specific = ["uid": "501", "linkPath": "日本"]
        // 固定分 256 + 元の名前 5 + 名前 6 + String 2 × 16 + component 3 + 2 + key と値 (3 + 3) + (8 + 6)。
        XCTAssertEqual(MemoryLayout<String>.stride, 16)
        let budget = MetadataBudget(ReadLimits(maxTotalMetadataSize: 648))
        for total: UInt64 in [324, 648] {
            try budget.chargeEntry(rawNameByteCount: 5, name: name, pathComponents: components, formatSpecific: specific)
            XCTAssertEqual(budget.total, total)
        }
        XCTAssertEqual(Self.failure {
            try budget.chargeEntry(rawNameByteCount: 0, name: "", pathComponents: [], formatSpecific: [:])
        }, .limitExceeded("size 904 exceeds limit 648"))
    }

    // MARK: - 補助

    /// branch 命令を含まないので、BCJ と BCJ2 は素通しにする。
    private static let payload = Array("exact read".utf8)

    private typealias Filter = (label: String, message: String, make: @Sendable (any Decompressor) throws -> any Decompressor)

    private static let filters: [Filter] = [
        ("BCJ", "BCJ input exceeds its declared size", {
            try BCJFilterDecompressor(input: $0, filter: .x86, expectedSize: UInt64(payload.count))
        }),
        ("Swap", "Swap input exceeds its declared size", {
            // Swap2 を二重に掛けると元の順に戻る。
            try SwapFilterDecompressor(
                input: SwapFilterDecompressor(input: $0, width: 2, expectedSize: UInt64(payload.count)),
                width: 2, expectedSize: UInt64(payload.count))
        }),
        ("Delta", "Delta input exceeds its declared size", {
            // 距離が入力より長いので、値は変わらない。
            try DeltaFilterDecompressor(input: $0, distance: 256, expectedSize: UInt64(payload.count))
        }),
        ("BCJ2", "BCJ2 main stream exceeds its declared size", {
            try BCJ2Decompressor(main: $0, call: ScriptedDecompressor([], end: .finished),
                                 jump: ScriptedDecompressor([], end: .finished),
                                 range: ScriptedDecompressor([0, 0, 0, 0, 0], end: .finished),
                                 expectedSize: UInt64(payload.count))
        }),
    ]

    private static func readToEnd(_ decoder: any Decompressor) throws -> [UInt8] {
        Array(try drain(decoder, bufferSize: 64))
    }

    private static func readExactly(_ count: Int, from decoder: any Decompressor) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: count)
        try buffer.withUnsafeMutableBytes { try decoder.readExactly(into: $0) }
        return buffer
    }

    private static func failure<T>(_ body: () throws -> T) -> KaitoError? {
        do {
            _ = try body()
            return nil
        } catch {
            return error as? KaitoError
        }
    }
}

/// 渡された範囲より 1 byte 多く書いたと報告する decoder。範囲外には書かない。
private final class OverreportingDecompressor: Decompressor {
    let isFinished = false
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int { buffer.count + 1 }
}

/// 決めた byte 列を `maximumRead` byte ずつ返し、その後の読み出しへの応答を `End` で選ぶ decoder。
private final class ScriptedDecompressor: Decompressor {
    enum End {
        /// 最後の byte と同時に終わる。
        case finished
        /// 0 byte の読み出しで初めて終わる。
        case finishesOnRead
        /// もう 1 byte 返し、まだ終わらない。
        case extraByte
        /// もう 1 byte 返して終わる。
        case extraByteAndFinished
        /// 0 byte を返すが終わらない。
        case stalled
        case failing(KaitoError)
    }

    private let bytes: [UInt8]
    private let end: End
    private let maximumRead: Int
    private var offset = 0
    private(set) var isFinished: Bool
    /// byte 列を出し切った後の読み出しが渡した buffer の大きさ。
    private(set) var probeSizes: [Int] = []

    init(_ bytes: [UInt8], end: End, maximumRead: Int = .max) {
        self.bytes = bytes
        self.end = end
        self.maximumRead = maximumRead
        if case .finished = end, bytes.isEmpty { isFinished = true } else { isFinished = false }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if offset < bytes.count {
            let count = min(buffer.count, maximumRead, bytes.count - offset)
            buffer.copyBytes(from: bytes[offset..<(offset + count)])
            offset += count
            if offset == bytes.count, case .finished = end { isFinished = true }
            return count
        }
        probeSizes.append(buffer.count)
        switch end {
        case .finished: return 0
        case .finishesOnRead:
            isFinished = true
            return 0
        case .stalled: return 0
        case .extraByte, .extraByteAndFinished:
            if case .extraByteAndFinished = end { isFinished = true }
            buffer[0] = 0xAA
            return 1
        case let .failing(error): throw error
        }
    }
}
