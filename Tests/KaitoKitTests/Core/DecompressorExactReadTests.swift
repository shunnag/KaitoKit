import Foundation
@testable import KaitoKit
import XCTest

/// decoder の出力を宣言長で打ち切る側の終端検査。7z の filter（BCJ・Swap・Delta・BCJ2）が入力に対して行う。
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

    private static func failure<T>(_ body: () throws -> T) -> KaitoError? {
        do {
            _ = try body()
            return nil
        } catch {
            return error as? KaitoError
        }
    }
}

/// 決めた byte 列を一度に返し、その後の読み出しへの応答を `End` で選ぶ decoder。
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
    private var offset = 0
    private(set) var isFinished: Bool
    /// byte 列を出し切った後の読み出しが渡した buffer の大きさ。
    private(set) var probeSizes: [Int] = []

    init(_ bytes: [UInt8], end: End) {
        self.bytes = bytes
        self.end = end
        if case .finished = end, bytes.isEmpty { isFinished = true } else { isFinished = false }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if offset < bytes.count {
            let count = min(buffer.count, bytes.count - offset)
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
