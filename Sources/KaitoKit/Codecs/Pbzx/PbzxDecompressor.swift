import Foundation

// 参照資料: Apple の flat package（pkgbuild --compression latest）と OTA が使う pbzx container を、
// macOS 27.2 の `pkgbuild` / `xar` の出力から黒箱で計測したもの（2026-09-20、
// Documentation/verification/2026-09-20-pbzx.md）。Apple の文書も第三者実装の source も参照していない。
//
//   0      4  "pbzx"
//   4      8  BE64: chunk の展開後サイズの上限（pkgbuild は 0x01000000 = 16 MiB）
//   12     -  chunk の列。各 chunk は
//              BE64 展開後サイズ U、BE64 格納長 L、L byte の本文。
//              本文が XZ 署名で始まれば XZ stream（展開後 U byte）、そうでなければ L == U の生 byte。
//   最後の chunk は U が上限より小さくてよい。chunk の間や末尾に padding は無い。
struct PbzxHeader: Equatable {
    static let magic: [UInt8] = [0x70, 0x62, 0x7A, 0x78]
    static let size = 12
    /// 各 chunk の展開後サイズの上限。
    let chunkSize: UInt64

    init(prefix: [UInt8], limits: ReadLimits) throws {
        guard prefix.count >= Self.size else { throw KaitoError.truncated }
        guard Array(prefix[..<4]) == Self.magic else { throw KaitoError.unsupportedFormat }
        let chunkSize = BigEndian.uint64(prefix, at: 4)
        guard chunkSize > 0 else { throw KaitoError.malformed("pbzx chunk size is zero") }
        // chunk 全体を memory で扱うわけではないが、XZ の辞書と同じ上限で法外な宣言を拒否する。
        try Checked.size(chunkSize, limit: max(limits.maxDictionarySize, 16 * 1_024 * 1_024))
        self.chunkSize = chunkSize
    }

    init(source: any ByteSource, limits: ReadLimits) throws {
        let count = try Checked.toInt(min(UInt64(Self.size), source.length))
        try self.init(prefix: readByteRange(source: source, offset: 0, count: count), limits: limits)
    }

    /// `offset` にある chunk header。本文が source に収まることも確かめる。
    func chunkHeader(at offset: UInt64, in source: any ByteSource) throws -> (unpacked: UInt64, stored: UInt64) {
        guard try Checked.add(offset, 16) <= source.length else { throw KaitoError.truncated }
        let bytes = try readByteRange(source: source, offset: offset, count: 16)
        let unpacked = BigEndian.uint64(bytes, at: 0)
        let stored = BigEndian.uint64(bytes, at: 8)
        guard unpacked <= chunkSize else {
            throw KaitoError.malformed("pbzx chunk exceeds the declared chunk size")
        }
        guard try Checked.add(Checked.add(offset, 16), stored) <= source.length else {
            throw KaitoError.truncated
        }
        return (unpacked, stored)
    }
}

/// chunk 表を一度歩いた結果。合計サイズと並列の単位の両方をここから作る。
struct PbzxChunkIndex: Sendable {
    struct Chunk: Sendable {
        /// chunk header の offset。
        let offset: UInt64
        let unpacked: UInt64
        let stored: UInt64
        var body: UInt64 { offset + 16 }
    }

    let chunks: [Chunk]
    /// 各 chunk を並列に復号する葉の作業領域。求めていないか、XZ の枠が壊れていれば nil で、直列に任せる。
    let scratchSizes: [UInt64]?
    /// 展開後サイズの合計。
    let contentSize: UInt64

    /// 葉の作業領域には本文の XZ の枠の走査が要るので、並列に復号するときだけ `measuresScratch` を渡す。
    init(source: any ByteSource, limits: ReadLimits, measuresScratch: Bool) throws {
        let header = try PbzxHeader(source: source, limits: limits)
        var chunks: [Chunk] = []
        var total: UInt64 = 0
        var cursor = UInt64(PbzxHeader.size)
        while cursor < source.length {
            let (unpacked, stored) = try header.chunkHeader(at: cursor, in: source)
            total = try Checked.add(total, unpacked)
            try Checked.size(total, limit: limits.maxEntrySize)
            guard chunks.count < limits.maxMetadataRecordCount else {
                throw KaitoError.limitExceeded("pbzx chunk count")
            }
            chunks.append(Chunk(offset: cursor, unpacked: unpacked, stored: stored))
            cursor = try Checked.add(Checked.add(cursor, 16), stored)
        }
        self.chunks = chunks
        contentSize = total
        // 単位が二つ無ければ並列にならない。
        scratchSizes = measuresScratch && chunks.count >= 2
            ? try? chunks.map { try Self.scratchSize(of: $0, source: source, limits: limits) } : nil
    }

    private static func scratchSize(of chunk: Chunk, source: any ByteSource, limits: ReadLimits) throws -> UInt64 {
        var scratch: UInt64 = 1_048_576
        let probe = try readByteRange(source: source, offset: chunk.body, count: Int(min(6, chunk.stored)))
        if probe == [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00] {
            let view = try BoundedByteSource(source: source, baseOffset: chunk.body, length: chunk.stored)
            let layout = try XZResourceValidator.validate(source: view, dictionaryLimit: limits.maxDictionarySize)
            let dictionary = layout.streams.flatMap(\.blocks).map(\.dictionarySize).max() ?? 0
            // native XZ decoder の辞書と入力、filter scratch、layout の上限を予約する。
            scratch = try Checked.add(Checked.add(dictionary, chunk.stored), scratch)
            // RISC-V の filter buffer（256 KiB + 16 byte）は固定分に収まらない。
            if layout.hasRISCVFilter { scratch = try Checked.add(scratch, 256 * 1_024 + 16) }
        }
        return scratch
    }
}

/// pbzx の chunk 列を一つの出力として復号する。chunk ごとに宣言サイズを検証する。
final class PbzxDecompressor: Decompressor {
    private let source: any ByteSource
    private let limits: ReadLimits
    private let header: PbzxHeader
    private var cursor: UInt64 = UInt64(PbzxHeader.size)
    private var current: (any Decompressor)?
    private var currentExpected: UInt64 = 0
    private var currentProduced: UInt64 = 0
    private var chunkCount: UInt64 = 0
    private var terminalError: (any Error)?
    private(set) var isFinished = false

    init(source: any ByteSource, limits: ReadLimits) throws {
        self.source = source
        self.limits = limits
        header = try PbzxHeader(source: source, limits: limits)
    }

    /// chunk 表を歩いて展開後サイズの合計を求める（open 時の宣言サイズ）。
    static func contentSize(source: any ByteSource, limits: ReadLimits) throws -> UInt64 {
        try PbzxChunkIndex(source: source, limits: limits, measuresScratch: false).contentSize
    }

    /// `index` は同じ source と上限で、葉の作業領域も求めたもの。無ければここで走査する。
    static func parallel(source: any ByteSource, limits: ReadLimits, workers: Int,
                         index: PbzxChunkIndex? = nil) throws -> any Decompressor {
        if workers > 1, let units = try? parallelUnits(source: source, limits: limits, index: index),
           let decoder = ParallelIndependentDecompressor(units: units, limits: limits, workers: workers) {
            return decoder
        }
        return try PbzxDecompressor(source: source, limits: limits)
    }

    /// 並列に復号できなければ空。
    static func parallelUnits(source: any ByteSource, limits: ReadLimits,
                              index: PbzxChunkIndex? = nil) throws -> [ParallelIndependentDecompressor.Unit] {
        let index = try index ?? PbzxChunkIndex(source: source, limits: limits, measuresScratch: true)
        guard let scratchSizes = index.scratchSizes else { return [] }
        return try zip(index.chunks, scratchSizes).map { chunk, scratch in
            try .init(outputSize: chunk.unpacked, scratchBytes: scratch) {
                // header を共有し、元の chunk 検証とエラーをそのまま使う。
                let single = try ConcatenatedByteSource(segments: [
                    SourceSegment(source: source, offset: 0, length: UInt64(PbzxHeader.size)),
                    SourceSegment(source: source, offset: chunk.offset, length: 16 + chunk.stored)
                ], maximumLength: source.length, label: "pbzx chunk")
                return try PbzxDecompressor(source: single, limits: limits)
            }
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if let terminalError { throw terminalError }
        guard !buffer.isEmpty, !isFinished else { return 0 }
        do {
            while true {
                if let decoder = current {
                    let count = try decoder.read(into: buffer)
                    if count > 0 {
                        currentProduced += UInt64(count)
                        guard currentProduced <= currentExpected else {
                            throw KaitoError.malformed("pbzx chunk is longer than declared")
                        }
                        return count
                    }
                    guard decoder.isFinished, currentProduced == currentExpected else {
                        throw KaitoError.malformed("pbzx chunk is shorter than declared")
                    }
                    current = nil
                    continue
                }
                guard cursor < source.length else {
                    isFinished = true
                    return 0
                }
                chunkCount += 1
                guard chunkCount <= UInt64(limits.maxMetadataRecordCount) else {
                    throw KaitoError.limitExceeded("pbzx chunk count")
                }
                let (unpacked, stored) = try header.chunkHeader(at: cursor, in: source)
                let body = try Checked.add(cursor, 16)
                cursor = try Checked.add(body, stored)
                currentExpected = unpacked
                currentProduced = 0
                if unpacked == 0 {
                    guard stored == 0 else { throw KaitoError.malformed("pbzx empty chunk has a body") }
                    continue
                }
                let probe = try readByteRange(source: source, offset: body, count: Int(min(6, stored)))
                if probe == [0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00] {
                    current = try XZDecompressor(source: source, offset: body, compressedSize: stored, limits: limits)
                } else {
                    guard stored == unpacked else {
                        throw KaitoError.malformed("pbzx raw chunk sizes differ")
                    }
                    current = try CopyDecompressor(source: source, offset: body, compressedSize: stored)
                }
            }
        } catch {
            terminalError = error
            throw error
        }
    }
}
