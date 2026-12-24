import Compression
import Foundation

// Implementation input: the public XZ container description and Apple's
// Compression framework streaming API. COMPRESSION_LZMA decodes XZ streams.

/// Apple Compression による streaming XZ decoder。RISC-V は native decoder に委譲する。
final class XZDecompressor: Decompressor {
    /// `makeSerial` の選択を固定・観測する。試験だけが設定する。
    struct SerialTesting: Sendable {
        /// false なら適格な配置も Compression で復号する。
        var allowsNative = true
        /// native decoder が Compression で再生した回数の記録先。
        var diagnostics: ParallelXZDecompressor.Diagnostics?
        /// 選んだ経路（native なら true）を受け取る。
        var didSelect: (@Sendable (_ native: Bool) -> Void)?
    }
    /// task-local なので `LeafDecodePool` の worker からは見えない。worker の中で decoder を作る呼出元は、
    /// 仕事を作る時点で読み、引数で渡す。
    @TaskLocal static var testingSerialSelection: SerialTesting?

    /// 復号する側。RISC-V だけを native decoder に委譲する。
    private enum Backend {
        case compression(AppleCompressionStream)
        case native(XZNativeDecompressor)
    }

    /// 検証済みの入力範囲。枠全体を歩く検証を、経路の選択と decoder の初期化で共有する。
    private struct Prepared {
        let source: any ByteSource
        let offset: UInt64
        let end: UInt64
        let window: BoundedByteSource
        let layout: XZStreamLayout
    }

    /// 入力の補充単位と、一回の read で返す出力の上限。`XZNativeDecompressor.holdback` はこの値に合わせる。
    static let chunkSize = 256 * 1_024

    private var input: ChunkedSourceInput
    private let backend: Backend
    private var finished = false
    private let recorder: CompressedTarMapRecorder?

    convenience init(source: any ByteSource, offset: UInt64 = 0, compressedSize: UInt64? = nil,
                     limits: ReadLimits, recorder: CompressedTarMapRecorder? = nil) throws {
        try self.init(
            Self.prepare(source: source, offset: offset, compressedSize: compressedSize, limits: limits, recorder: recorder),
            limits: limits, recorder: recorder
        )
    }

    /// 検証済みの配置から作り、枠を読み直さない。recorder には、走査で渡すのと同じ通知を配置から渡す。
    /// `layout` は、同じ `source` の全体を同じ `limits` の辞書上限で `XZResourceValidator.validate` が検証した結果に限る。
    convenience init(source: any ByteSource, layout: XZStreamLayout, limits: ReadLimits,
                     recorder: CompressedTarMapRecorder? = nil) throws {
        if let recorder { layout.replay(into: recorder) }
        let window = try BoundedByteSource(source: source, baseOffset: 0, length: source.length)
        try self.init(
            Prepared(source: source, offset: 0, end: window.length, window: window, layout: layout),
            limits: limits, recorder: recorder
        )
    }

    /// 入力を一度だけ検証し、直列の decoder を選ぶ。規則は `ParallelXZDecompressor` の直列の枝と同じで、
    /// LZMA2 だけの chain は KaitoKit の decoder、それ以外は Compression で復号する。
    ///
    /// 出力の合計が `maxEntrySize` を超える入力と、`expectedSize` と違う入力は Compression に残す。
    /// 長さの誤りは外側の層が復号の途中で見つけるので、それまでに返す byte 数が read の区切りで変わるため。
    ///
    /// XZ 自身の誤りでは、どちらを選んでも同じ byte 列の後に同じエラーになる。選択で結果が変わるのは次の二つ。
    /// - container の checksum（ZIP の CRC-32、xar の `extracted-checksum`）だけが合わない入力。エラーは同じだが、
    ///   それまでに返す byte 数が違うことがある。外側の層は照合に失敗した最後の read の分を返さず、Compression は
    ///   圧縮入力の窓（256 KiB）の境目で短く返すので、窓を越える入力では最後の read の長さが変わるため。
    /// - 取消済みの task での read。native は復号の途中で取消しを確かめて `CancellationError` を投げ、
    ///   Compression は確かめずに復号を続ける。
    ///
    /// - Parameter expectedSize: container が宣言する展開後の長さ。無ければ nil。
    static func makeSerial(source: any ByteSource, offset: UInt64 = 0, compressedSize: UInt64? = nil,
                           limits: ReadLimits, expectedSize: UInt64?,
                           recorder: CompressedTarMapRecorder? = nil,
                           testing: SerialTesting? = testingSerialSelection) throws -> any Decompressor {
        let prepared = try prepare(source: source, offset: offset, compressedSize: compressedSize,
                                   limits: limits, recorder: recorder)
        let native = testing?.allowsNative != false
            && selectsNative(prepared.layout, limits: limits, expectedSize: expectedSize)
        testing?.didSelect?(native)
        guard native else { return try XZDecompressor(prepared, limits: limits, recorder: recorder) }
        return NativeXZSerialDecompressor(XZNativeDecompressor(
            source: prepared.window, layout: prepared.layout, limits: limits, recorder: recorder,
            diagnostics: testing?.diagnostics
        ))
    }

    private static func selectsNative(_ layout: XZStreamLayout, limits: ReadLimits, expectedSize: UInt64?) -> Bool {
        guard XZNativeDecompressor.isEligible(layout) else { return false }
        var total: UInt64 = 0
        for stream in layout.streams {
            for block in stream.blocks {
                let (sum, overflow) = total.addingReportingOverflow(block.outputSize)
                guard !overflow, sum <= limits.maxEntrySize else { return false }
                total = sum
            }
        }
        return expectedSize == nil || expectedSize == total
    }

    private static func prepare(source: any ByteSource, offset: UInt64, compressedSize: UInt64?,
                                limits: ReadLimits, recorder: CompressedTarMapRecorder?) throws -> Prepared {
        let size: UInt64
        if let compressedSize {
            size = compressedSize
        } else {
            size = try Checked.sub(source.length, offset)
        }
        let end = try Checked.add(offset, size)
        guard end <= source.length else { throw KaitoError.truncated }
        // 入力の buffer は Compression の経路だけが確保する。先読みの通知は native の経路でも要るので、
        // `ChunkedSourceInput` の生成に任せず、ここで検証より先に行う（同じ範囲の二度目の通知は無視される）。
        hintByteRange(source: source, offset: offset, count: min(size, 16 << 20))
        let window = try BoundedByteSource(source: source, baseOffset: offset, length: size)
        let layout = try XZResourceValidator.validate(
            source: window, dictionaryLimit: limits.maxDictionarySize, recorder: recorder
        )
        return Prepared(source: source, offset: offset, end: end, window: window, layout: layout)
    }

    private init(_ prepared: Prepared, limits: ReadLimits, recorder: CompressedTarMapRecorder?) throws {
        self.recorder = recorder
        self.input = ChunkedSourceInput(
            source: prepared.source, offset: prepared.offset, endOffset: prepared.end, chunkSize: Self.chunkSize
        )
        if prepared.layout.hasRISCVFilter {
            guard XZNativeDecompressor.isEligible(prepared.layout) else {
                throw KaitoError.unsupportedMethod("XZ RISC-V filter chain")
            }
            backend = .native(XZNativeDecompressor(
                source: prepared.window, layout: prepared.layout, limits: limits, recorder: recorder
            ))
            return
        }
        guard let stream = AppleCompressionStream(decoding: COMPRESSION_LZMA) else { throw Self.initializationError }
        backend = .compression(stream)
    }

    var isFinished: Bool {
        if case .native(let decoder) = backend { return decoder.isFinished }
        return finished
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let stream: AppleCompressionStream
        switch backend {
        case .native(let decoder): return try decoder.read(into: buffer)
        case .compression(let compression): stream = compression
        }
        guard !buffer.isEmpty, !finished else { return 0 }
        let outputCapacity = min(buffer.count, Self.chunkSize)
        var totalProduced = 0

        while totalProduced < outputCapacity {
            if input.availableCount == 0 {
                try input.refill()
            }
            guard input.availableCount > 0 else { throw KaitoError.truncated }
            let inputExhausted = input.isSourceExhausted

            let result = try input.withUnsafeBytes { inputBytes in
                guard inputBytes.baseAddress != nil, buffer.baseAddress != nil else {
                    throw KaitoError.malformed("XZ buffer has no storage")
                }
                return stream.process(
                    inputBytes, into: UnsafeMutableRawBufferPointer(rebasing: buffer[totalProduced..<outputCapacity]),
                    finalize: inputExhausted
                )
            }
            guard let step = result else {
                throw KaitoError.malformed("Compression returned invalid XZ buffer accounting")
            }
            if let recorder, recorder.isRecording {
                let offset = try currentCompressedOffset()
                input.withUnsafeBytes {
                    recorder.consumeXZ(UnsafeRawBufferPointer(rebasing: $0[..<step.consumed]), at: offset)
                }
            }
            input.consume(step.consumed)
            totalProduced += step.produced

            switch step.status {
            case COMPRESSION_STATUS_END:
                let nextOffset = try currentCompressedOffset()
                if let nextStream = try nextStreamOffset(after: nextOffset) {
                    input.reset(to: nextStream)
                    guard stream.restart() else { throw Self.initializationError }
                    continue
                }
                finished = true
                return totalProduced

            case COMPRESSION_STATUS_OK:
                if totalProduced > 0 { return totalProduced }
                if step.consumed == 0 {
                    throw KaitoError.malformed("XZ stream made no progress")
                }

            case COMPRESSION_STATUS_ERROR:
                throw KaitoError.malformed("invalid XZ stream")

            default:
                throw KaitoError.malformed("Compression returned an unknown XZ status")
            }
        }
        return totalProduced
    }

    private static var initializationError: KaitoError { .malformed("Compression could not initialize XZ decoding") }

    private func currentCompressedOffset() throws -> UInt64 {
        try input.consumedSourceOffset
    }

    /// Returns the next concatenated stream offset, or nil when only valid XZ
    /// stream padding remains. XZ padding is zero-filled and four-byte aligned.
    private func nextStreamOffset(after offset: UInt64) throws -> UInt64? {
        guard offset <= input.endOffset else {
            throw KaitoError.malformed("XZ decoder consumed beyond its source range")
        }
        var cursor = offset
        var paddingCount: UInt64 = 0
        while cursor < input.endOffset {
            let remaining = try Checked.sub(input.endOffset, cursor)
            let count = try Checked.toInt(min(UInt64(Self.chunkSize), remaining))
            let bytes = try readByteRange(source: input.source, offset: cursor, count: count)
            if let firstNonzero = bytes.firstIndex(where: { $0 != 0 }) {
                paddingCount = try Checked.add(paddingCount, UInt64(firstNonzero))
                cursor = try Checked.add(cursor, UInt64(firstNonzero))
                break
            }
            paddingCount = try Checked.add(paddingCount, UInt64(count))
            cursor = try Checked.add(cursor, UInt64(count))
        }
        guard paddingCount % 4 == 0 else {
            throw KaitoError.malformed("XZ stream padding is not four-byte aligned")
        }
        guard cursor < input.endOffset else { return nil }
        let remaining = try Checked.sub(input.endOffset, cursor)
        let signature = XZStreamLayout.signature
        guard remaining >= UInt64(signature.count),
              try readByteRange(source: input.source, offset: cursor, count: signature.count) == signature else {
            throw KaitoError.malformed("XZ stream has trailing bytes")
        }
        return cursor
    }
}

/// `XZNativeDecompressor` へ渡す buffer を、両経路が一回の read で返す上限（256 KiB）で区切る。
///
/// native decoder は失敗を Compression で再生する間、渡された buffer と同じ長さの領域を read ごとに確保する。
/// entry 全体の長さの buffer（`EntryStream.readAll`）をそのまま渡すと、壊れた入力の費用が entry 長の二乗で増える。
/// どちらの経路も 256 KiB を超えて返さないので、返す byte 列は変わらない。
private final class NativeXZSerialDecompressor: Decompressor {
    private let native: XZNativeDecompressor

    init(_ native: XZNativeDecompressor) { self.native = native }

    var isFinished: Bool { native.isFinished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        try native.read(into: UnsafeMutableRawBufferPointer(
            rebasing: buffer[..<min(buffer.count, XZDecompressor.chunkSize)]))
    }
}
