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
    private static let signature: [UInt8] = [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]

    private var input: ChunkedSourceInput
    private var stream = compression_stream(
        dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
        dst_size: 0,
        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
        src_size: 0,
        state: nil
    )
    private var streamWasInitialized = false
    private var finished = false
    private let recorder: CompressedTarMapRecorder?
    private var nativeRISCV: XZNativeDecompressor?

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
            nativeRISCV = XZNativeDecompressor(
                source: prepared.window, layout: prepared.layout, limits: limits, recorder: recorder
            )
            return
        }
        try initializeStream()
    }

    deinit {
        if streamWasInitialized {
            compression_stream_destroy(&stream)
        }
    }

    var isFinished: Bool { nativeRISCV?.isFinished ?? finished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if let nativeRISCV { return try nativeRISCV.read(into: buffer) }
        guard !buffer.isEmpty, !finished else { return 0 }
        let outputCapacity = min(buffer.count, Self.chunkSize)
        var totalProduced = 0

        while totalProduced < outputCapacity {
            if input.availableCount == 0 {
                try input.refill()
            }
            let availableInput = input.availableCount
            guard availableInput > 0 else { throw KaitoError.truncated }
            let availableOutput = outputCapacity - totalProduced
            let flags = input.isSourceExhausted
                ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                : 0

            let status: compression_status = try input.withUnsafeBytes { inputBytes in
                guard let inputBase = inputBytes.baseAddress,
                      let outputBase = buffer.baseAddress else {
                    throw KaitoError.malformed("XZ buffer has no storage")
                }
                stream.src_ptr = inputBase.assumingMemoryBound(to: UInt8.self)
                stream.src_size = availableInput
                stream.dst_ptr = outputBase
                    .assumingMemoryBound(to: UInt8.self)
                    .advanced(by: totalProduced)
                stream.dst_size = availableOutput
                defer {
                    stream.src_ptr = UnsafePointer<UInt8>(bitPattern: 1)!
                    stream.dst_ptr = UnsafeMutablePointer<UInt8>(bitPattern: 1)!
                }
                return compression_stream_process(&stream, flags)
            }

            guard stream.src_size <= availableInput,
                  stream.dst_size <= availableOutput else {
                throw KaitoError.malformed("Compression returned invalid XZ buffer accounting")
            }
            let consumed = availableInput - stream.src_size
            let produced = availableOutput - stream.dst_size
            if let recorder, recorder.isRecording {
                let offset = try currentCompressedOffset()
                input.withUnsafeBytes {
                    recorder.consumeXZ(UnsafeRawBufferPointer(rebasing: $0[..<consumed]), at: offset)
                }
            }
            input.consume(consumed)
            totalProduced += produced

            switch status {
            case COMPRESSION_STATUS_END:
                let nextOffset = try currentCompressedOffset()
                if let nextStream = try nextStreamOffset(after: nextOffset) {
                    try restartStream(at: nextStream)
                    continue
                }
                finished = true
                return totalProduced

            case COMPRESSION_STATUS_OK:
                if totalProduced > 0 { return totalProduced }
                if consumed == 0 {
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

    private func initializeStream() throws {
        let status = compression_stream_init(
            &stream,
            COMPRESSION_STREAM_DECODE,
            COMPRESSION_LZMA
        )
        guard status != COMPRESSION_STATUS_ERROR else {
            throw KaitoError.malformed("Compression could not initialize XZ decoding")
        }
        streamWasInitialized = true
    }

    private func restartStream(at offset: UInt64) throws {
        if streamWasInitialized {
            compression_stream_destroy(&stream)
            streamWasInitialized = false
        }
        stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        input.reset(to: offset)
        try initializeStream()
    }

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
        guard remaining >= UInt64(Self.signature.count),
              try readByteRange(
                source: input.source,
                offset: cursor,
                count: Self.signature.count
              ) == Self.signature else {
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
