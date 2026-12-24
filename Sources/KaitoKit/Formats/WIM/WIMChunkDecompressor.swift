import Foundation

/// 圧縮 resource の chunk の位置と、一つずつの展開。chunk は互いの出力を参照せず、値は作った後に変わらない。
/// 格納サイズが展開後サイズと同じ chunk は無圧縮（黒箱で確定）。
final class WIMChunkTable: Sendable {
    let source: any ByteSource
    let chunkSize: Int
    private let compression: WIMCompression
    private let originalSize: UInt64
    private let dictionarySizeLimit: UInt64
    /// 最初の chunk の位置。
    private let base: UInt64
    /// `base` から見た各 chunk の開始位置と、最後の chunk の終わり。
    private let offsets: [UInt64]

    init(source: any ByteSource, resource: WIMResourceHeader, base: UInt64, offsets: [UInt64], chunkSize: Int,
         compression: WIMCompression, dictionarySizeLimit: UInt64) {
        self.source = source; self.chunkSize = chunkSize; self.compression = compression
        originalSize = resource.originalSize
        self.dictionarySizeLimit = dictionarySizeLimit
        self.base = base; self.offsets = offsets
    }

    var count: Int { offsets.count - 1 }

    /// 展開後の byte 数。最後の chunk だけが短い。
    func outputSize(of index: Int) -> Int {
        Int(min(UInt64(chunkSize), originalSize - UInt64(index) * UInt64(chunkSize)))
    }

    /// 格納されている範囲。
    func packedRange(of index: Int) throws -> (offset: UInt64, count: Int) {
        let start = try Checked.add(base, offsets[index])
        let length = offsets[index + 1] - offsets[index]
        guard length <= UInt64(chunkSize) + 1024 * 64 else { throw KaitoError.malformed("wim compressed chunk too large") }
        return (start, Int(length))
    }

    /// 読み込んだ chunk 一つを展開する。
    func expand(_ input: [UInt8], outputSize: Int) throws -> [UInt8] {
        if input.count == outputSize { return input }
        let output: [UInt8]
        switch compression {
        case .none:
            throw KaitoError.malformed("wim stored chunk size")
        case .lzx:
            // 黒箱で確定した WIM 変種: E8 header bit 無し、変換サイズ 12,000,000、window 32 KiB。
            let decoder = try LZXDecoder(windowBits: 15, outputSize: UInt64(outputSize), dictionarySizeLimit: dictionarySizeLimit,
                                         intelHeader: false, fixedTranslationSize: 12_000_000, wimVariant: true)
            output = try decoder.decodeFrame(input: input, outputSize: outputSize)
        case .xpress:
            output = try XpressHuffmanDecoder.decode(input, outputSize: outputSize)
        }
        guard output.count == outputSize else { throw KaitoError.malformed("wim chunk expanded to \(output.count) bytes") }
        return output
    }
}

/// 圧縮 resource の chunk の範囲を順に展開する。一回の read は chunk の境界を越えない。
final class WIMChunkDecompressor: Decompressor {
    private let table: WIMChunkTable
    private let end: Int
    private var nextChunk: Int
    private var pending: [UInt8] = []
    private var pendingOffset = 0

    init(table: WIMChunkTable, chunks: Range<Int>) {
        self.table = table; nextChunk = chunks.lowerBound; end = chunks.upperBound
    }

    var isFinished: Bool { nextChunk == end && pendingOffset == pending.count }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !isFinished else { return 0 }
        if pendingOffset == pending.count {
            try decodeNextChunk()
        }
        let count = min(buffer.count, pending.count - pendingOffset)
        pending.withUnsafeBytes { bytes in
            buffer.baseAddress!.copyMemory(from: bytes.baseAddress!.advanced(by: pendingOffset), byteCount: count)
        }
        pendingOffset += count
        return count
    }

    private func decodeNextChunk() throws {
        let packed = try table.packedRange(of: nextChunk)
        let input = try readByteRange(source: table.source, offset: packed.offset, count: packed.count)
        pending = try table.expand(input, outputSize: table.outputSize(of: nextChunk))
        pendingOffset = 0
        nextChunk += 1
    }
}
