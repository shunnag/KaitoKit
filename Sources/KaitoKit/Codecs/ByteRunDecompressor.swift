import Foundation

/// 連続しない区間の並びを順に返す（CFB の sector 列、HFS+ の extent 列、ISO 9660 の section 列、UDF の extent 列）。
/// 長さ 0 の区間は無いものとして扱うので、最後の byte を返した時点で終わる。
///
/// 一回の `read(into:)` は区間をまたいで buffer を満たす。途中の区間で失敗したら、それまでの byte を返して次の呼出しで
/// throw する。throw した後の状態は未規定なので、instance を破棄する。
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
    /// `segments[index]` の中で次に返す位置。
    private var position: UInt64 = 0
    /// 途中まで返した後に起きた、次の呼出しで投げる失敗。
    private var pendingError: (any Error)?

    init(source: any ByteSource, segments: [Segment]) {
        self.source = source
        self.segments = segments.filter { $0.length > 0 }
        // 途中で止まる stream もあるので、`CopyDecompressor` と同じく最初の範囲の先頭 16 MiB だけを一度通知する。
        for case .range(let range) in self.segments {
            if range.offset <= source.length, range.length <= source.length - range.offset {
                hintByteRange(source: source, offset: range.offset, count: min(range.length, 16 << 20))
            }
            break
        }
    }

    convenience init(source: any ByteSource, runs: [(offset: UInt64, length: UInt64)]) {
        self.init(source: source, segments: runs.map { .range(ByteRange(offset: $0.offset, length: $0.length)) })
    }

    var isFinished: Bool { index == segments.count }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !isFinished else { return 0 }
        if let pendingError { throw pendingError }
        var written = 0
        while written < buffer.count, !isFinished {
            let segment = segments[index]
            do {
                let count = try copy(segment, into: UnsafeMutableRawBufferPointer(rebasing: buffer[written...]))
                written += count
                position += UInt64(count)
            } catch {
                guard written > 0 else { throw error }
                pendingError = error
                break
            }
            if position == segment.length { index += 1; position = 0 }
        }
        return written
    }

    /// `segment` の `position` から 1 byte 以上を buffer の先頭に写す。範囲の検査と誤りは `CopyDecompressor` と同じ。
    private func copy(_ segment: Segment, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let requested = Int(min(UInt64(buffer.count), segment.length - position))
        let destination = UnsafeMutableRawBufferPointer(rebasing: buffer[..<requested])
        switch segment {
        case .range(let range):
            guard try Checked.add(range.offset, range.length) <= source.length else { throw KaitoError.truncated }
            let count = try source.read(into: destination, at: range.offset + position)
            guard count >= 0, count <= requested else {
                throw KaitoError.malformed("ByteSource returned an invalid byte count")
            }
            guard count > 0 else { throw KaitoError.truncated }
            return count
        case .zero:
            destination.initializeMemory(as: UInt8.self, repeating: 0)
            return requested
        case .inline(let bytes):
            bytes.withUnsafeBytes {
                destination.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[Int(position)..<(Int(position) + requested)]))
            }
            return requested
        }
    }
}
