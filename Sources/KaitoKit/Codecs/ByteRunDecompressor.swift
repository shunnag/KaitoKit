import Foundation

/// 連続しない区間の並びを順に返す（CFB の sector 列、HFS+ の extent 列、ISO 9660 の section 列、UDF の extent 列）。
/// 長さ 0 の区間は無いものとして扱うので、最後の byte を返した時点で終わる。
/// 失敗は latch しない。`read(into:)` が throw した後の状態は未規定なので、instance を破棄する。
final class ByteRunDecompressor: Decompressor {
    enum Segment {
        /// source の byte 範囲。
        case range(ByteRange)
        /// 記録されていない区間。#00 を返す。
        case zero(UInt64)
        /// 記述子の中に置かれた本文。
        case inline([UInt8])

        var length: UInt64 {
            switch self {
            case .range(let range): range.length
            case .zero(let count): count
            case .inline(let bytes): UInt64(bytes.count)
            }
        }
    }

    private let source: any ByteSource
    private let segments: [Segment]
    private var index = 0
    private var current: CopyDecompressor?
    private var zeroRemaining: UInt64 = 0

    init(source: any ByteSource, segments: [Segment]) {
        self.source = source
        self.segments = segments.filter { $0.length > 0 }
    }

    convenience init(source: any ByteSource, runs: [(offset: UInt64, length: UInt64)]) {
        self.init(source: source, segments: runs.map { .range(ByteRange(offset: $0.offset, length: $0.length)) })
    }

    var isFinished: Bool { index == segments.count }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !isFinished else { return 0 }
        switch segments[index] {
        case .range(let range):
            if current == nil {
                current = try CopyDecompressor(source: source, offset: range.offset, compressedSize: range.length)
            }
        case .inline(let bytes):
            if current == nil {
                current = try CopyDecompressor(source: DataByteSource(Data(bytes)), offset: 0, compressedSize: UInt64(bytes.count))
            }
        case .zero(let count):
            if zeroRemaining == 0 { zeroRemaining = count }
            let produced = Int(min(UInt64(buffer.count), zeroRemaining))
            buffer.baseAddress!.initializeMemory(as: UInt8.self, repeating: 0, count: produced)
            zeroRemaining -= UInt64(produced)
            if zeroRemaining == 0 { index += 1 }
            return produced
        }
        let count = try current!.read(into: buffer)
        if current!.isFinished { current = nil; index += 1 }
        return count
    }
}
