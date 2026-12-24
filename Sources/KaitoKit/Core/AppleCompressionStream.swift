import Compression

/// Apple Compression の復号用 `compression_stream` を一つ持ち、初期化・一回分の処理・破棄を受け持つ。
/// END・OK・ERROR の扱いとエラーの文言は形式ごとに違うので、呼出側が決める。
final class AppleCompressionStream {
    /// 一回の処理の結果。入力はまだ進めていない。呼出側が消費された範囲を使い終えてから進める。
    struct Step {
        let status: compression_status
        let consumed: Int
        let produced: Int
    }

    private let algorithm: compression_algorithm
    private var stream = AppleCompressionStream.idle
    private var isInitialized = false

    /// buffer を渡していないときの値。Compression は nil でない pointer を求める。
    private static var idle: compression_stream {
        compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
    }

    /// Compression が初期化できなければ nil。
    init?(decoding algorithm: compression_algorithm) {
        self.algorithm = algorithm
        guard start() else { return nil }
    }

    deinit { destroy() }

    /// 破棄してから、同じ algorithm で新しい stream を始める。Compression が初期化できなければ false。
    func restart() -> Bool {
        destroy()
        stream = Self.idle
        return start()
    }

    /// `input` を `output` へ一回だけ復号する。buffer の pointer は戻る前に外す。base の無い buffer は空として渡す。
    /// - Parameter finalize: `input` より後の入力が無いとき true。
    /// - Returns: Compression が報告した残りが、渡した長さを超えていれば nil。
    func process(_ input: UnsafeRawBufferPointer, into output: UnsafeMutableRawBufferPointer, finalize: Bool) -> Step? {
        let idle = Self.idle
        stream.src_ptr = input.baseAddress?.assumingMemoryBound(to: UInt8.self) ?? idle.src_ptr
        stream.src_size = input.count
        stream.dst_ptr = output.baseAddress?.assumingMemoryBound(to: UInt8.self) ?? idle.dst_ptr
        stream.dst_size = output.count
        defer {
            stream.src_ptr = idle.src_ptr
            stream.dst_ptr = idle.dst_ptr
        }
        let status = compression_stream_process(&stream, finalize ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
        guard stream.src_size <= input.count, stream.dst_size <= output.count else { return nil }
        return Step(status: status, consumed: input.count - stream.src_size, produced: output.count - stream.dst_size)
    }

    private func start() -> Bool {
        isInitialized = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, algorithm) != COMPRESSION_STATUS_ERROR
        return isInitialized
    }

    private func destroy() {
        guard isInitialized else { return }
        compression_stream_destroy(&stream)
        isInitialized = false
    }
}
