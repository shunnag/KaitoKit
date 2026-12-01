import Compression
import Foundation

/// Apple Compression (`COMPRESSION_LZFSE`) に委ねる LZFSE / LZVN block stream の streaming decoder。
/// LZFSE stream は `bvx-`（無圧縮）・`bvx1`（非圧縮表）・`bvx2`（圧縮表）・`bvxn`（LZVN）・`bvx$`（終端）の
/// 4 byte block magic 列で構成される。単一 stream で、END の後に入力が残れば `malformed`。
final class LZFSEDecompressor: Decompressor {
    static let chunkSize = 256 * 1_024

    /// LZFSE / LZVN の 4 byte block 署名。
    static let blockMagics: [[UInt8]] = [
        [0x62, 0x76, 0x78, 0x2D], // bvx-
        [0x62, 0x76, 0x78, 0x31], // bvx1
        [0x62, 0x76, 0x78, 0x32], // bvx2
        [0x62, 0x76, 0x78, 0x6E], // bvxn
        [0x62, 0x76, 0x78, 0x24]  // bvx$
    ]

    static func hasMagic(_ prefix: [UInt8]) -> Bool {
        guard prefix.count >= 4 else { return false }
        let head = Array(prefix[..<4])
        return blockMagics.contains(head)
    }

    static func validateHeader(source: any ByteSource, offset: UInt64 = 0) throws {
        guard source.length > offset else { throw KaitoError.truncated }
        let available = try Checked.sub(source.length, offset)
        guard available >= 4 else { throw KaitoError.truncated }
        let prefix = try readByteRange(source: source, offset: offset, count: 4)
        guard hasMagic(prefix) else { throw KaitoError.unsupportedFormat }
    }

    private var input: ChunkedSourceInput
    private let endsWithEndMarker: Bool
    private var stream = compression_stream(
        dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
        dst_size: 0,
        src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
        src_size: 0,
        state: nil
    )
    private var streamWasInitialized = false
    private var finished = false

    private static let endMarker: [UInt8] = [0x62, 0x76, 0x78, 0x24] // bvx$

    init(source: any ByteSource, offset: UInt64 = 0, compressedSize: UInt64? = nil) throws {
        let size = try compressedSize ?? Checked.sub(source.length, offset)
        let end = try Checked.add(offset, size)
        guard end <= source.length else { throw KaitoError.truncated }
        try Self.validateHeader(source: source, offset: offset)
        let trailer = try readByteRange(source: source, offset: Checked.sub(end, 4), count: 4)
        self.endsWithEndMarker = trailer == Self.endMarker
        self.input = ChunkedSourceInput(
            source: source, offset: offset, endOffset: end, chunkSize: Self.chunkSize
        )
        let status = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE)
        guard status != COMPRESSION_STATUS_ERROR else {
            throw KaitoError.malformed("Compression could not initialize LZFSE decoding")
        }
        streamWasInitialized = true
    }

    deinit {
        if streamWasInitialized {
            compression_stream_destroy(&stream)
        }
    }

    var isFinished: Bool { finished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !finished else { return 0 }
        let outputCapacity = min(buffer.count, Self.chunkSize)
        var totalProduced = 0

        while totalProduced < outputCapacity {
            if input.availableCount == 0 {
                try input.refill()
            }
            let availableInput = input.availableCount
            let inputExhausted = input.isSourceExhausted
            guard availableInput > 0 || inputExhausted else { throw KaitoError.truncated }
            let availableOutput = outputCapacity - totalProduced
            let flags = inputExhausted ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

            let status: compression_status = try input.withUnsafeBytes { inputBytes in
                guard let outputBase = buffer.baseAddress else {
                    throw KaitoError.malformed("LZFSE buffer has no storage")
                }
                stream.src_ptr = inputBytes.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    ?? UnsafePointer<UInt8>(bitPattern: 1)!
                stream.src_size = availableInput
                stream.dst_ptr = outputBase.assumingMemoryBound(to: UInt8.self).advanced(by: totalProduced)
                stream.dst_size = availableOutput
                defer {
                    stream.src_ptr = UnsafePointer<UInt8>(bitPattern: 1)!
                    stream.dst_ptr = UnsafeMutablePointer<UInt8>(bitPattern: 1)!
                }
                return compression_stream_process(&stream, flags)
            }

            guard stream.src_size <= availableInput,
                  stream.dst_size <= availableOutput else {
                throw KaitoError.malformed("Compression returned invalid LZFSE buffer accounting")
            }
            let consumed = availableInput - stream.src_size
            let produced = availableOutput - stream.dst_size
            input.consume(consumed)
            totalProduced += produced

            switch status {
            case COMPRESSION_STATUS_END:
                let consumedEnd = try input.consumedSourceOffset
                guard consumedEnd == input.endOffset, endsWithEndMarker else {
                    throw KaitoError.malformed("LZFSE stream has trailing bytes")
                }
                finished = true
                return totalProduced

            case COMPRESSION_STATUS_OK:
                if totalProduced > 0 { return totalProduced }
                if consumed == 0 {
                    throw inputExhausted ? KaitoError.truncated : KaitoError.malformed("LZFSE stream made no progress")
                }

            case COMPRESSION_STATUS_ERROR:
                if inputExhausted, (availableInput == 0 || !endsWithEndMarker) {
                    throw KaitoError.truncated
                }
                throw KaitoError.malformed("invalid LZFSE stream")

            default:
                throw KaitoError.malformed("Compression returned an unknown LZFSE status")
            }
        }
        return totalProduced
    }
}
