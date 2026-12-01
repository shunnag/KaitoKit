import Compression
import Foundation

/// Apple Compression (`COMPRESSION_LZFSE`) に委ねる LZFSE / LZVN block stream の streaming decoder。
/// LZFSE stream は `bvx-`（無圧縮）・`bvx1`（非圧縮表）・`bvx2`（圧縮表）・`bvxn`（LZVN）・`bvx$`（終端）の
/// 4 byte block magic 列で構成される。単一 stream で、END の後に入力が残れば `malformed`。
///
/// Apple の decoder は `bvx$` の後の入力も消費済みとして END を返すため、END の後で block header
/// だけを辿って stream の終わりを求め、入力の終わりと照合する（`streamEnd`）。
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
    private let source: any ByteSource
    private let startOffset: UInt64
    private let endOffset: UInt64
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
        self.source = source
        self.startOffset = offset
        self.endOffset = end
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
                let streamEnd = try Self.streamEnd(source: source, offset: startOffset, endOffset: endOffset)
                guard streamEnd == endOffset else {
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
    /// `lzfse_compressed_block_header_v1` の大きさ（uint32 × 7、int32、uint16 × 4、int32、uint16 × 3、
    /// uint16 の頻度表 20 + 20 + 64 + 256 個 = 770 byte を 4 byte 境界に揃えた値）。
    private static let compressedV1HeaderSize: UInt64 = 772

    /// `offset` から `bvx$` までの block 列を header だけで辿り、`bvx$` の直後の offset を返す。
    /// block の長さは LZFSE 参照実装（github.com/lzfse/lzfse、BSD-3-Clause）の lzfse_internal.h の
    /// block header 定義による。値はすべて little-endian。
    /// - `bvx$`: 4 byte
    /// - `bvx-`: 8 byte（magic・n_raw_bytes）+ n_raw_bytes
    /// - `bvxn`: 12 byte（magic・n_raw_bytes・n_payload_bytes）+ n_payload_bytes
    /// - `bvx1`: 772 byte + n_literal_payload_bytes（offset 20）+ n_lmd_payload_bytes（offset 24）
    /// - `bvx2`: header_size（packed_fields[2] の下位 32 bit）+ n_literal_payload_bytes
    ///   （packed_fields[0] の bit 20...39）+ n_lmd_payload_bytes（packed_fields[1] の bit 40...59）。
    ///   packed_fields は offset 8 から 3 個の 64 bit 値。
    static func streamEnd(source: any ByteSource, offset: UInt64, endOffset: UInt64) throws -> UInt64 {
        // block header は 64 KiB の窓からまとめて読み、小さな block が続いても block ごとに読み直さない。
        let windowSize: UInt64 = 64 * 1_024
        var window: [UInt8] = []
        var windowStart: UInt64 = 0
        var cursor = offset
        var blocks = 0
        /// `cursor` から `count` byte の header が窓のどこから始まるか。
        func header(_ count: Int) throws -> Int {
            let end = try Checked.add(cursor, UInt64(count))
            guard end <= endOffset else { throw KaitoError.truncated }
            if cursor < windowStart || end > windowStart + UInt64(window.count) {
                window = try readByteRange(
                    source: source, offset: cursor, count: Int(min(windowSize, endOffset - cursor))
                )
                windowStart = cursor
            }
            return Int(cursor - windowStart)
        }
        while true {
            try checkCancellation(every: blocks)
            blocks &+= 1
            let start = try header(4)
            let size: UInt64
            switch LittleEndian.uint32(window, at: start) {
            case 0x2478_7662: // bvx$
                return try Checked.add(cursor, 4)
            case 0x2D78_7662: // bvx-
                let at = try header(8)
                size = 8 + UInt64(LittleEndian.uint32(window, at: at + 4))
            case 0x6E78_7662: // bvxn
                let at = try header(12)
                size = 12 + UInt64(LittleEndian.uint32(window, at: at + 8))
            case 0x3178_7662: // bvx1
                let at = try header(28)
                size = compressedV1HeaderSize
                    + UInt64(LittleEndian.uint32(window, at: at + 20))
                    + UInt64(LittleEndian.uint32(window, at: at + 24))
            case 0x3278_7662: // bvx2
                let at = try header(32)
                let fields0 = LittleEndian.uint64(window, at: at + 8)
                let fields1 = LittleEndian.uint64(window, at: at + 16)
                let fields2 = LittleEndian.uint64(window, at: at + 24)
                let headerSize = fields2 & 0xFFFF_FFFF
                guard headerSize >= 32 else { throw KaitoError.malformed("LZFSE block header size is invalid") }
                size = headerSize + ((fields0 >> 20) & 0xF_FFFF) + ((fields1 >> 40) & 0xF_FFFF)
            default:
                throw KaitoError.malformed("LZFSE block magic is invalid")
            }
            cursor = try Checked.add(cursor, size)
        }
    }
}
