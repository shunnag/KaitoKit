import Foundation
private import zlib

// 参照仕様: RFC 1951、および zlib 公式マニュアルの inflate API。

/// A streaming raw-DEFLATE or RFC 1950 zlib decompressor backed by system zlib.
///
/// Failures are not latched: after `read(into:)` throws, the state is
/// unspecified and the instance must be discarded.
public final class DeflateDecompressor: Decompressor {
    private static let chunkSize = 256 * 1024

    private let streamDescription: String
    private var input: ChunkedSourceInput
    private var stream = z_stream()
    private var streamWasInitialized = false
    private var finished = false

    /// Creates a DEFLATE stream over a validated byte-source range.
    /// Set `zlibWrapped` to parse an RFC 1950 header and verify its Adler-32.
    public init(source: any ByteSource, offset: UInt64, compressedSize: UInt64, zlibWrapped: Bool = false) throws {
        let compressedEnd = try Checked.add(offset, compressedSize)
        guard compressedEnd <= source.length else {
            throw KaitoError.truncated
        }

        self.streamDescription = zlibWrapped ? "zlib" : "raw DEFLATE"
        self.input = ChunkedSourceInput(
            source: source, offset: offset, endOffset: compressedEnd, chunkSize: Self.chunkSize
        )

        let status = inflateInit2_(
            &stream,
            zlibWrapped ? MAX_WBITS : -MAX_WBITS,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else {
            throw KaitoError.malformed("zlib initialization failed (\(status))")
        }
        streamWasInitialized = true
    }

    deinit {
        if streamWasInitialized {
            _ = inflateEnd(&stream)
        }
    }

    /// Indicates whether zlib reached the DEFLATE end marker.
    public var isFinished: Bool {
        finished
    }

    /// Inflates up to one 256 KiB output chunk into `buffer`.
    public func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !finished else {
            return 0
        }

        // zlib の uInt 幅と作業単位の双方を満たす固定上限。
        let outputCapacity = min(buffer.count, Self.chunkSize)
        var totalProduced = 0

        while totalProduced < outputCapacity {
            if input.availableCount == 0 {
                try input.refill()
            }

            let availableInput = input.availableCount
            let availableOutput = outputCapacity - totalProduced
            let status: Int32 = try input.withUnsafeBytes { inputBytes in
                guard let inputBase = inputBytes.baseAddress,
                      let outputBase = buffer.baseAddress else {
                    throw KaitoError.malformed("DEFLATE buffer has no storage")
                }

                // 入力窓と totalProduced..<outputCapacity は確保済み領域内なので、
                // この C API 呼び出し中のポインタ範囲は有効。
                stream.next_in = UnsafeMutablePointer(
                    mutating: inputBase.assumingMemoryBound(to: Bytef.self)
                )
                stream.avail_in = uInt(availableInput)
                stream.next_out = outputBase
                    .assumingMemoryBound(to: Bytef.self)
                    .advanced(by: totalProduced)
                stream.avail_out = uInt(availableOutput)
                // C 構造体に一時バッファの寿命を越えるポインタを残さない。
                defer {
                    stream.next_in = nil
                    stream.next_out = nil
                }
                return inflate(&stream, Z_NO_FLUSH)
            }

            let remainingInput = Int(stream.avail_in)
            let remainingOutput = Int(stream.avail_out)
            guard remainingInput <= availableInput, remainingOutput <= availableOutput else {
                throw KaitoError.malformed("zlib returned invalid buffer accounting")
            }

            let consumed = availableInput - remainingInput
            let produced = availableOutput - remainingOutput
            input.consume(consumed)
            totalProduced += produced

            if status == Z_STREAM_END {
                finished = true
                return totalProduced
            }
            guard status == Z_OK || status == Z_BUF_ERROR else {
                throw KaitoError.malformed("invalid \(streamDescription) stream (zlib \(status))")
            }

            if totalProduced > 0 {
                return totalProduced
            }
            if consumed == 0 {
                guard availableInput > 0 else {
                    throw KaitoError.truncated
                }
                throw KaitoError.malformed("\(streamDescription) stream made no progress")
            }
        }

        return totalProduced
    }
}
