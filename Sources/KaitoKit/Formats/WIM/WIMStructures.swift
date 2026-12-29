import CryptoKit
import Foundation

// Microsoft "Windows Imaging File Format (WIM)"（2007 年の公開 whitepaper）と [MS-XCA] / [MS-PATCH] の
// 公開仕様に基づくクリーンルーム実装。whitepaper に無い点（LZX chunk の header、DIRENTRY の 102 byte 固定部、
// chunk の生格納）は黒箱で確定した。検証記録は Documentation/verification/2026-09-21-wim.md。

enum WIMBytes {
    static func u16(_ b: [UInt8], _ o: Int) -> UInt16 { LittleEndian.uint16(b, at: o) }
    static func u32(_ b: [UInt8], _ o: Int) -> UInt32 { LittleEndian.uint32(b, at: o) }
    static func u64(_ b: [UInt8], _ o: Int) -> UInt64 { LittleEndian.uint64(b, at: o) }

    /// FILETIME（1601-01-01 からの 100 ns）。0 は未設定。
    static func fileTime(_ value: UInt64) -> Date? {
        guard value != 0, value < 0x8000_0000_0000_0000 else { return nil }
        return WindowsFileTime.date(ticks: value)
    }
}

/// RESHDR_DISK_SHORT（24 byte）: 7 byte の格納サイズ + flags、offset、元サイズ。
struct WIMResourceHeader {
    static let size = 24
    static let flagFree: UInt8 = 0x01
    static let flagMetadata: UInt8 = 0x02
    static let flagCompressed: UInt8 = 0x04
    static let flagSpanned: UInt8 = 0x08

    let packedSize: UInt64
    let flags: UInt8
    let offset: UInt64
    let originalSize: UInt64

    init(_ b: [UInt8], _ o: Int) {
        var size: UInt64 = 0
        for index in 0..<7 { size |= UInt64(b[o + index]) << (8 * index) }
        packedSize = size
        flags = b[o + 7]
        offset = WIMBytes.u64(b, o + 8)
        originalSize = WIMBytes.u64(b, o + 16)
    }

    var isCompressed: Bool { flags & Self.flagCompressed != 0 }
    var isMetadata: Bool { flags & Self.flagMetadata != 0 }
    var isEmpty: Bool { packedSize == 0 && originalSize == 0 }
}

/// lookup table の 1 entry（50 byte）: RESHDR_DISK_SHORT + part 番号 + 参照数 + SHA-1。
struct WIMLookupEntry {
    static let size = 50
    let header: WIMResourceHeader
    let partNumber: UInt16
    let referenceCount: UInt32
    let hash: [UInt8]

    init(_ b: [UInt8], _ o: Int) {
        header = WIMResourceHeader(b, o)
        partNumber = WIMBytes.u16(b, o + 24)
        referenceCount = WIMBytes.u32(b, o + 26)
        hash = Array(b[(o + 30)..<(o + 50)])
    }
}

enum WIMCompression: String {
    case none
    case xpress = "XPRESS"
    case lzx = "LZX"
}

/// WIMHEADER_V1_PACKED（208 byte）。
struct WIMHeader {
    static let signature: [UInt8] = Array("MSWIM".utf8) + [0, 0, 0]
    static let size = 208
    static let flagCompression: UInt32 = 0x0000_0002
    static let flagSpanned: UInt32 = 0x0000_0008
    static let flagResourceOnly: UInt32 = 0x0000_0010
    static let flagMetadataOnly: UInt32 = 0x0000_0020
    static let flagCompressXpress: UInt32 = 0x0002_0000
    static let flagCompressLZX: UInt32 = 0x0004_0000
    /// 0.14（solid / ESD）の LZMS。whitepaper の範囲外で、解析できる資料が無い。
    static let flagCompressLZMS: UInt32 = 0x0008_0000
    static let defaultChunkSize: UInt32 = 32768

    let version: UInt32
    let flags: UInt32
    let chunkSize: UInt32
    let partNumber: UInt16
    let totalParts: UInt16
    let imageCount: UInt32
    let lookupTable: WIMResourceHeader
    let xmlData: WIMResourceHeader
    let bootMetadata: WIMResourceHeader
    let bootIndex: UInt32
    let integrity: WIMResourceHeader

    init(_ b: [UInt8]) throws {
        guard b.count >= Self.size else { throw KaitoError.truncated }
        guard Array(b[0..<8]) == Self.signature else { throw KaitoError.unsupportedFormat }
        let headerSize = WIMBytes.u32(b, 8)
        guard headerSize >= UInt32(Self.size) else { throw KaitoError.malformed("wim header size \(headerSize)") }
        version = WIMBytes.u32(b, 12)
        flags = WIMBytes.u32(b, 16)
        let declaredChunk = WIMBytes.u32(b, 20)
        chunkSize = declaredChunk == 0 ? Self.defaultChunkSize : declaredChunk
        partNumber = WIMBytes.u16(b, 40)
        totalParts = WIMBytes.u16(b, 42)
        imageCount = WIMBytes.u32(b, 44)
        lookupTable = WIMResourceHeader(b, 48)
        xmlData = WIMResourceHeader(b, 72)
        bootMetadata = WIMResourceHeader(b, 96)
        bootIndex = WIMBytes.u32(b, 120)
        integrity = WIMResourceHeader(b, 124)
    }

    var compression: WIMCompression {
        get throws {
            if flags & Self.flagCompressLZMS != 0 || version == 0x0E00 {
                throw KaitoError.unsupportedMethod("WIM solid (LZMS) resources")
            }
            guard flags & Self.flagCompression != 0 else { return .none }
            if flags & Self.flagCompressLZX != 0 { return .lzx }
            if flags & Self.flagCompressXpress != 0 { return .xpress }
            throw KaitoError.unsupportedMethod("WIM compression flags 0x\(String(flags, radix: 16))")
        }
    }
}

/// 圧縮 resource を chunk 単位で展開する。chunk 表（元サイズが 4 GiB 超なら 8 byte、それ以外 4 byte の
/// 次 chunk 開始位置）→ chunk 列。表は最初の read で読む。
final class WIMResourceDecompressor: Decompressor {
    /// これより chunk の少ない resource は、葉に分けず直列で展開する。
    private static let minimumParallelChunks = 16
    /// 一つの葉が展開する byte 数の目安。
    private static let parallelUnitSize = 256 << 10
    /// 単位の列の要素一つと、それが持つ closure の context の byte 数。
    private static let unitOverhead = MemoryLayout<ParallelIndependentDecompressor.Unit>.stride + 64

    private let source: any ByteSource
    private let resource: WIMResourceHeader
    private let chunkSize: Int
    private let compression: WIMCompression
    private let limits: ReadLimits
    private let workers: Int
    private let yieldsToOtherReaders: Bool
    private let diagnostics: LeafDecodeDiagnostics?
    private let chunkCount: Int
    private let tableEntrySize: Int
    private var decoder: (any Decompressor)?
    /// 次に返す byte の、chunk の中の位置。
    private var chunkPosition = 0

    /// - Parameter yieldsToOtherReaders: 予算を分け合う reader だけで worker が埋まる時は、葉が worker の数までの resource を直列で展開する。
    init(source: any ByteSource, resource: WIMResourceHeader, chunkSize: UInt32, compression: WIMCompression, limits: ReadLimits,
         workers: Int = 1, yieldsToOtherReaders: Bool = false, diagnostics: LeafDecodeDiagnostics? = nil) throws {
        self.source = source
        self.resource = resource
        self.chunkSize = Int(chunkSize)
        self.compression = compression
        self.limits = limits
        self.workers = min(workers, LeafDecodePool.shared.capacity)
        self.yieldsToOtherReaders = yieldsToOtherReaders
        self.diagnostics = diagnostics
        // XPRESS は 4〜64 KiB の 2 冪、LZX の窓は 32 KiB のまま。
        let supported = compression == .none || (compression == .xpress
            ? (4096...65536).contains(chunkSize) && chunkSize & (chunkSize - 1) == 0
            : chunkSize == WIMHeader.defaultChunkSize)
        guard supported else {
            throw KaitoError.unsupportedMethod("WIM chunk size \(chunkSize)")
        }
        guard chunkSize >= 4096, chunkSize <= 1 << 26, chunkSize & (chunkSize - 1) == 0 else {
            throw KaitoError.malformed("wim chunk size \(chunkSize)")
        }
        if compression == .xpress {
            // chunk 全体が match の履歴になる。
            try Checked.size(UInt64(chunkSize), limit: limits.maxDictionarySize)
        }
        chunkCount = resource.originalSize == 0 ? 0 : Int((resource.originalSize - 1) / UInt64(chunkSize) + 1)
        tableEntrySize = resource.originalSize > 0xFFFF_FFFF ? 8 : 4
        guard try Checked.add(resource.offset, resource.packedSize) <= source.length else { throw KaitoError.truncated }
    }

    var isFinished: Bool { decoder?.isFinished ?? (chunkCount == 0) }

    private func loadTable() throws -> WIMChunkTable {
        let tableBytes = try Checked.mul(UInt64(max(chunkCount - 1, 0)), UInt64(tableEntrySize))
        try Checked.size(tableBytes, limit: limits.maxMetadataSize)
        guard tableBytes <= resource.packedSize else { throw KaitoError.malformed("wim chunk table exceeds the resource") }
        let b = try readByteRange(source: source, offset: resource.offset, count: Int(tableBytes))
        var offsets: [UInt64] = [0]
        offsets.reserveCapacity(chunkCount + 1)
        for index in 0..<max(chunkCount - 1, 0) {
            let value = tableEntrySize == 4 ? UInt64(WIMBytes.u32(b, index * 4)) : WIMBytes.u64(b, index * 8)
            guard value >= offsets[index], value <= resource.packedSize - tableBytes else {
                throw KaitoError.malformed("wim chunk table offset")
            }
            offsets.append(value)
        }
        offsets.append(resource.packedSize - tableBytes)
        return WIMChunkTable(source: source, resource: resource, base: try Checked.add(resource.offset, tableBytes), offsets: offsets,
                             chunkSize: chunkSize, compression: compression, dictionarySizeLimit: limits.maxDictionarySize)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !isFinished else { return 0 }
        if decoder == nil {
            let table = try loadTable()
            decoder = parallelDecoder(table) ?? WIMChunkDecompressor(table: table, chunks: 0..<table.count)
        }
        // 複数の chunk を持つ単位からも、直列と同じく chunk の境界を越えずに返す。
        let count = try decoder!.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer.prefix(chunkSize - chunkPosition)))
        chunkPosition = (chunkPosition + count) % chunkSize
        return count
    }

    /// 共有の予算を等分した reader が worker の数だけあれば、直列でも core は埋まり、葉に分けても受渡しの分だけ遅くなる。
    /// 予算の取り分からは、他の reader がまだ読んでいるかどうかは分からない。他の reader が列を読み終えると、直列で読む resource の残りは
    /// 一つの core だけで進むので、直列にするのは worker に葉を一つずつ配れる大きさまでにする。
    private func paysAmongReaders(units: Int) -> Bool {
        guard units <= workers, let shared = ParallelDecodeMemoryBudget.active else { return true }
        return shared.capacity / max(1, limits.resolvedParallelDecodeMemory()) < workers
    }

    /// 続いた chunk を一つの単位にして並列に展開する。並列にできなければ nil。
    private func parallelDecoder(_ table: WIMChunkTable) -> (any Decompressor)? {
        guard workers > 1, compression != .none, table.count >= Self.minimumParallelChunks else { return nil }
        let chunksPerUnit = max(1, Self.parallelUnitSize / chunkSize)
        let starts = stride(from: 0, to: table.count, by: chunksPerUnit)
        guard !yieldsToOtherReaders || paysAmongReaders(units: (table.count - 1) / chunksPerUnit + 1) else { return nil }
        let reservation = limits.reserveParallelDecodeMemory()
        // 単位の列そのものも予算に数える。
        let overhead = (table.count / chunksPerUnit + 1).multipliedReportingOverflow(by: Self.unitOverhead)
        guard !overhead.overflow, overhead.partialValue < reservation.amount else { return nil }
        // 大きすぎる chunk があれば直列に任せ、手前までの byte と誤りの順を保つ。
        guard let units = try? starts.map({ start in
            let chunks = start..<min(table.count, start + chunksPerUnit)
            // 復号器は一つの chunk の入力のほかに、自分の出力の配列と、LZX では 32 KiB の窓を持つ。
            let packed = try chunks.reduce(0) { try max($0, table.packedRange(of: $1).count) }
            let scratch = UInt64(packed) + UInt64(chunkSize) + (compression == .lzx ? 32 << 10 : 0)
            return try ParallelIndependentDecompressor.Unit(
                outputSize: chunks.reduce(0) { $0 + UInt64(table.outputSize(of: $1)) }, scratchBytes: scratch) {
                WIMChunkDecompressor(table: table, chunks: chunks)
            }
        }) else { return nil }
        return ParallelIndependentDecompressor(units: units, limits: limits, workers: workers, diagnostics: diagnostics,
                                               reservation: reservation, retainedInputBytes: overhead.partialValue)
    }
}
