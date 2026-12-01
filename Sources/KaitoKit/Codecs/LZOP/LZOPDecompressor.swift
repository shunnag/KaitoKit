import Foundation
private import zlib

/// LZOP コンテナ（`.lzo` / `.tzo` / `.tar.lzo` / `.cpio.lzo`）の header 解析と LZO1X streaming decoder。
/// 参照仕様: `lzop` container specification・Linux kernel `lzo1x_decompress_safe`。
/// LZO1X block decoder (`LZO1XDecompressor`) は SquashFS 4.0 の LZO 圧縮でも共用する。
struct LZOPHeader: Sendable {
    static let magic: [UInt8] = [0x89, 0x4C, 0x5A, 0x4F, 0x00, 0x0D, 0x0A, 0x1A, 0x0A]

    static let flagAdler32Decompressed: UInt32 = 0x0000_0001
    static let flagAdler32Compressed: UInt32   = 0x0000_0002
    static let flagExtraField: UInt32          = 0x0000_0040
    static let flagCRC32Decompressed: UInt32   = 0x0000_0100
    static let flagCRC32Compressed: UInt32     = 0x0000_0200
    static let flagMultipart: UInt32           = 0x0000_0400
    static let flagFilter: UInt32              = 0x0000_0800
    static let flagHeaderCRC32: UInt32         = 0x0000_1000

    let version: UInt16
    let method: UInt8
    let flags: UInt32
    let mode: UInt16?
    let modificationDate: Date?
    let originalName: [UInt8]?
    let headerEndOffset: UInt64

    static func hasMagic(_ prefix: [UInt8]) -> Bool {
        prefix.count >= magic.count && prefix.prefix(magic.count).elementsEqual(magic)
    }

    static func parse(source: any ByteSource, offset: UInt64 = 0, limits: ReadLimits) throws -> LZOPHeader {
        let minSize: UInt64 = 9 + 20
        guard try Checked.add(offset, minSize) <= source.length else { throw KaitoError.truncated }
        let headMagic = try readByteRange(source: source, offset: offset, count: 9)
        guard headMagic == magic else { throw KaitoError.unsupportedFormat }

        // 固定部と最大 255 byte のファイル名 + 4 byte checksum を読む（extra field は後続で読む）。
        let headerBodyStart = try Checked.add(offset, 9)
        let probeLen = try Checked.toInt(min(UInt64(512), Checked.sub(source.length, headerBodyStart)))
        let buf = try readByteRange(source: source, offset: headerBodyStart, count: probeLen)
        var pos = 0

        func need(_ n: Int) throws {
            guard pos + n <= buf.count else { throw KaitoError.truncated }
        }

        try need(4)
        let version = BigEndian.uint16(buf, at: pos); pos += 2
        _ = BigEndian.uint16(buf, at: pos); pos += 2 // libVersion
        guard version >= 0x0900 else { throw KaitoError.malformed("LZOP version is too old") }

        if version >= 0x0940 {
            try need(2)
            let versionNeeded = BigEndian.uint16(buf, at: pos); pos += 2
            guard versionNeeded <= 0x1040 else {
                throw KaitoError.unsupportedMethod(String(format: "LZOP version 0x%04x", versionNeeded))
            }
        }

        try need(1)
        let method = buf[pos]; pos += 1
        guard (1...3).contains(method) else {
            throw KaitoError.unsupportedMethod("LZOP method \(method)")
        }

        if version >= 0x0940 {
            try need(1)
            pos += 1 // level
        }

        try need(4)
        let flags = BigEndian.uint32(buf, at: pos); pos += 4
        if (flags & flagMultipart) != 0 {
            throw KaitoError.unsupportedMethod("LZOP multipart archive")
        }
        if (flags & flagFilter) != 0 {
            try need(4)
            let filter = BigEndian.uint32(buf, at: pos); pos += 4
            if filter != 0 {
                throw KaitoError.unsupportedMethod("LZOP filter \(filter)")
            }
        }

        try need(8)
        let rawMode = BigEndian.uint32(buf, at: pos); pos += 4
        let mtimeLow = BigEndian.uint32(buf, at: pos); pos += 4
        var mtimeHigh: UInt32 = 0
        if version >= 0x0940 {
            try need(4)
            mtimeHigh = BigEndian.uint32(buf, at: pos); pos += 4
        }

        try need(1)
        let nameLen = Int(buf[pos]); pos += 1
        try need(nameLen + 4)
        let nameBytes = nameLen > 0 ? Array(buf[pos..<(pos + nameLen)]) : nil
        pos += nameLen

        let checksumInput = Array(buf[0..<pos])
        let storedHeaderChecksum = BigEndian.uint32(buf, at: pos); pos += 4
        let computedHeaderChecksum = (flags & flagHeaderCRC32) != 0
            ? CRC32.checksum(checksumInput)
            : Self.adler32(checksumInput)
        guard computedHeaderChecksum == storedHeaderChecksum else {
            throw KaitoError.malformed("LZOP header checksum mismatch")
        }

        var cursor = try Checked.add(headerBodyStart, UInt64(pos))
        if (flags & flagExtraField) != 0 {
            guard try Checked.add(cursor, 4) <= source.length else { throw KaitoError.truncated }
            let extraLenBytes = try readByteRange(source: source, offset: cursor, count: 4)
            let extraLen = UInt64(BigEndian.uint32(extraLenBytes, at: 0))
            try Checked.size(extraLen, limit: limits.maxTotalMetadataSize)
            cursor = try Checked.add(cursor, 4)
            guard try Checked.add(Checked.add(cursor, extraLen), 4) <= source.length else { throw KaitoError.truncated }
            let extraData = try readByteRange(source: source, offset: cursor, count: Int(extraLen))
            cursor = try Checked.add(cursor, extraLen)
            let extraCksumBytes = try readByteRange(source: source, offset: cursor, count: 4)
            let storedExtraCksum = BigEndian.uint32(extraCksumBytes, at: 0)
            let computedExtraCksum = (flags & flagHeaderCRC32) != 0
                ? CRC32.checksum(extraData)
                : Self.adler32(extraData)
            guard computedExtraCksum == storedExtraCksum else {
                throw KaitoError.malformed("LZOP extra field checksum mismatch")
            }
            cursor = try Checked.add(cursor, 4)
        }

        let unixSeconds = (UInt64(mtimeHigh) << 32) | UInt64(mtimeLow)
        let modDate: Date? = unixSeconds > 0 ? Date(timeIntervalSince1970: Double(unixSeconds)) : nil
        let posixMode: UInt16? = rawMode > 0 ? UInt16(rawMode & 0o7777) : nil

        return LZOPHeader(
            version: version,
            method: method,
            flags: flags,
            mode: posixMode,
            modificationDate: modDate,
            originalName: nameBytes,
            headerEndOffset: cursor
        )
    }

    static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var value = zlib.adler32(0, nil, 0)
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var pos = 0
            while pos < raw.count {
                let n = min(raw.count - pos, Int(UInt32.max))
                value = zlib.adler32(value, base.advanced(by: pos).assumingMemoryBound(to: Bytef.self), uInt(n))
                pos += n
            }
        }
        return UInt32(truncatingIfNeeded: value)
    }
}

final class LZOPDecompressor: Decompressor {
    private static let maxBlockSize: UInt64 = 64 * 1_024 * 1_024

    private let source: any ByteSource
    private let endOffset: UInt64
    private let limits: ReadLimits
    private var currentHeader: LZOPHeader
    private var cursor: UInt64
    private var blockCount: Int = 0
    private var pending: [UInt8] = []
    private var pendingOffset: Int = 0
    private(set) var isFinished = false

    init(source: any ByteSource, offset: UInt64 = 0, compressedSize: UInt64? = nil, limits: ReadLimits) throws {
        let size = try compressedSize ?? Checked.sub(source.length, offset)
        let end = try Checked.add(offset, size)
        guard end <= source.length else { throw KaitoError.truncated }
        let header = try LZOPHeader.parse(source: source, offset: offset, limits: limits)
        self.source = source
        self.endOffset = end
        self.limits = limits
        self.currentHeader = header
        self.cursor = header.headerEndOffset
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !isFinished else { return 0 }
        var total = 0
        while total < buffer.count {
            if pendingOffset < pending.count {
                let n = min(buffer.count - total, pending.count - pendingOffset)
                pending.withUnsafeBytes { src in
                    buffer.baseAddress!.advanced(by: total)
                        .copyMemory(from: src.baseAddress!.advanced(by: pendingOffset), byteCount: n)
                }
                pendingOffset += n
                total += n
                if pendingOffset == pending.count {
                    pending.removeAll(keepingCapacity: true)
                    pendingOffset = 0
                }
                continue
            }
            if isFinished { break }
            try decodeNextBlock()
        }
        return total
    }

    private func decodeNextBlock() throws {
        while true {
            try checkCancellation(every: blockCount)
            blockCount += 1
            guard blockCount <= limits.maxMetadataRecordCount else {
                throw KaitoError.limitExceeded("LZOP block count")
            }
            guard try Checked.add(cursor, 4) <= endOffset else { throw KaitoError.truncated }
            let unpackedBytes = try readByteRange(source: source, offset: cursor, count: 4)
            let unpackedSize = UInt64(BigEndian.uint32(unpackedBytes, at: 0))
            cursor = try Checked.add(cursor, 4)

            if unpackedSize == 0 {
                // End of member: check for concatenated LZOP member or EOF
                if cursor == endOffset {
                    isFinished = true
                    return
                }
                let remaining = try Checked.sub(endOffset, cursor)
                if remaining >= UInt64(LZOPHeader.magic.count),
                   try readByteRange(source: source, offset: cursor, count: LZOPHeader.magic.count) == LZOPHeader.magic {
                    currentHeader = try LZOPHeader.parse(source: source, offset: cursor, limits: limits)
                    cursor = currentHeader.headerEndOffset
                    continue
                }
                throw KaitoError.malformed("LZOP stream has trailing bytes")
            }

            let blockCap = min(Self.maxBlockSize, limits.maxDictionarySize)
            try Checked.size(unpackedSize, limit: blockCap)

            guard try Checked.add(cursor, 4) <= endOffset else { throw KaitoError.truncated }
            let packedBytes = try readByteRange(source: source, offset: cursor, count: 4)
            let packedSize = UInt64(BigEndian.uint32(packedBytes, at: 0))
            cursor = try Checked.add(cursor, 4)
            guard packedSize > 0, packedSize <= unpackedSize else {
                throw KaitoError.malformed("LZOP block compressed size is invalid")
            }

            let flags = currentHeader.flags
            var expectedAdlerD: UInt32?
            var expectedCRCD: UInt32?
            var expectedAdlerC: UInt32?
            var expectedCRCC: UInt32?

            if (flags & LZOPHeader.flagAdler32Decompressed) != 0 {
                guard try Checked.add(cursor, 4) <= endOffset else { throw KaitoError.truncated }
                expectedAdlerD = BigEndian.uint32(try readByteRange(source: source, offset: cursor, count: 4), at: 0)
                cursor = try Checked.add(cursor, 4)
            }
            if (flags & LZOPHeader.flagCRC32Decompressed) != 0 {
                guard try Checked.add(cursor, 4) <= endOffset else { throw KaitoError.truncated }
                expectedCRCD = BigEndian.uint32(try readByteRange(source: source, offset: cursor, count: 4), at: 0)
                cursor = try Checked.add(cursor, 4)
            }
            if packedSize < unpackedSize {
                if (flags & LZOPHeader.flagAdler32Compressed) != 0 {
                    guard try Checked.add(cursor, 4) <= endOffset else { throw KaitoError.truncated }
                    expectedAdlerC = BigEndian.uint32(try readByteRange(source: source, offset: cursor, count: 4), at: 0)
                    cursor = try Checked.add(cursor, 4)
                }
                if (flags & LZOPHeader.flagCRC32Compressed) != 0 {
                    guard try Checked.add(cursor, 4) <= endOffset else { throw KaitoError.truncated }
                    expectedCRCC = BigEndian.uint32(try readByteRange(source: source, offset: cursor, count: 4), at: 0)
                    cursor = try Checked.add(cursor, 4)
                }
            }

            guard try Checked.add(cursor, packedSize) <= endOffset else { throw KaitoError.truncated }
            let payload = try readByteRange(source: source, offset: cursor, count: Int(packedSize))
            cursor = try Checked.add(cursor, packedSize)

            if let expectedAdlerC, LZOPHeader.adler32(payload) != expectedAdlerC {
                throw KaitoError.checksumMismatch(entry: 0)
            }
            if let expectedCRCC, CRC32.checksum(payload) != expectedCRCC {
                throw KaitoError.checksumMismatch(entry: 0)
            }

            let decoded: [UInt8]
            if packedSize == unpackedSize {
                decoded = payload
            } else {
                decoded = try LZO1XDecompressor.decode(payload, expectedLength: Int(unpackedSize))
            }

            if let expectedAdlerD, LZOPHeader.adler32(decoded) != expectedAdlerD {
                throw KaitoError.checksumMismatch(entry: 0)
            }
            if let expectedCRCD, CRC32.checksum(decoded) != expectedCRCD {
                throw KaitoError.checksumMismatch(entry: 0)
            }

            pending = decoded
            pendingOffset = 0
            return
        }
    }
}

/// Pure-Swift LZO1X safe block decompressor（Linux kernel `lzo1x_decompress_safe` 互換）。
/// LZOP コンテナおよび SquashFS 4.0（LZO 圧縮）で共用する。
enum LZO1XDecompressor {
    private static let m2MaxOffset = 0x0800

    /// `expectedLength` が指定されている場合は完全一致を要求し、nil の場合は `maximumLength` を上限とする。
    static func decode(_ input: [UInt8], expectedLength: Int? = nil, maximumLength: Int? = nil) throws -> [UInt8] {
        let limit = expectedLength ?? maximumLength ?? (64 * 1_024 * 1_024)
        guard !input.isEmpty else { throw KaitoError.truncated }
        var ip = 0
        var output: [UInt8] = []
        if let expectedLength {
            output.reserveCapacity(expectedLength)
        }

        @inline(__always)
        func nextByte() throws -> Int {
            guard ip < input.count else { throw KaitoError.truncated }
            let v = Int(input[ip])
            ip += 1
            return v
        }

        func readExtraLength(base: Int) throws -> Int {
            var total = base
            while true {
                let b = try nextByte()
                if b == 0 {
                    guard total <= limit - 255 else { throw KaitoError.malformed("LZO1X length overflow") }
                    total += 255
                } else {
                    guard total <= limit - b else { throw KaitoError.malformed("LZO1X length overflow") }
                    return total + b
                }
            }
        }

        func copyLiterals(_ count: Int) throws {
            guard ip + count <= input.count else { throw KaitoError.truncated }
            guard output.count + count <= limit else { throw KaitoError.malformed("LZO1X output exceeds limit") }
            output.append(contentsOf: input[ip..<(ip + count)])
            ip += count
        }

        func copyMatch(distance: Int, length: Int) throws {
            guard distance > 0, distance <= output.count else {
                throw KaitoError.malformed("LZO1X match distance out of bounds")
            }
            guard output.count + length <= limit else {
                throw KaitoError.malformed("LZO1X match exceeds output limit")
            }
            let start = output.count - distance
            if distance >= length {
                output.append(contentsOf: output[start..<(start + length)])
            } else {
                for i in 0..<length {
                    output.append(output[start + i])
                }
            }
        }

        enum State {
            case literalOrMatch
            case firstLiteralRun
            case match
        }

        var t = try nextByte()
        var state: State = .literalOrMatch

        if t > 17 {
            let lit = t - 17
            try copyLiterals(lit)
            t = try nextByte()
            state = lit < 4 ? .match : .firstLiteralRun
        }

        outer: while true {
            switch state {
            case .literalOrMatch:
                if t < 16 {
                    var lit = t
                    if lit == 0 {
                        lit = try readExtraLength(base: 15)
                    }
                    try copyLiterals(lit + 3)
                    t = try nextByte()
                    state = .firstLiteralRun
                    continue outer
                }
                state = .match

            case .firstLiteralRun:
                if t < 16 {
                    let b = try nextByte()
                    let dist = 1 + m2MaxOffset + (t >> 2) + (b << 2)
                    try copyMatch(distance: dist, length: 3)
                    let tail = t & 3
                    if tail == 0 {
                        t = try nextByte()
                        state = .literalOrMatch
                    } else {
                        try copyLiterals(tail)
                        t = try nextByte()
                        state = .match
                    }
                    continue outer
                }
                state = .match

            case .match:
                let dist: Int
                let length: Int
                let tail: Int
                if t >= 64 {
                    let b = try nextByte()
                    dist = 1 + ((t >> 2) & 7) + (b << 3)
                    length = (t >> 5) + 1
                    tail = t & 3
                } else if t >= 32 {
                    var len = t & 31
                    if len == 0 {
                        len = try readExtraLength(base: 31)
                    }
                    length = len + 2
                    let lo = try nextByte()
                    let hi = try nextByte()
                    dist = 1 + (lo >> 2) + (hi << 6)
                    tail = lo & 3
                } else if t >= 16 {
                    let distHigh = (t & 8) << 11
                    var len = t & 7
                    if len == 0 {
                        len = try readExtraLength(base: 7)
                    }
                    let lo = try nextByte()
                    let hi = try nextByte()
                    let rawDist = distHigh + (lo >> 2) + (hi << 6)
                    if rawDist == 0 {
                        // LZO1X EOF marker: 0x11 0x00 0x00 (len == 1 before +2)
                        guard len == 1 else { throw KaitoError.malformed("LZO1X invalid EOF marker") }
                        break outer
                    }
                    dist = rawDist + 0x4000
                    length = len + 2
                    tail = lo & 3
                } else {
                    let b = try nextByte()
                    dist = 1 + (t >> 2) + (b << 2)
                    length = 2
                    tail = t & 3
                }

                try copyMatch(distance: dist, length: length)
                if tail == 0 {
                    t = try nextByte()
                    state = .literalOrMatch
                } else {
                    try copyLiterals(tail)
                    t = try nextByte()
                    state = .match
                }
            }
        }

        guard ip == input.count else {
            throw KaitoError.malformed("LZO1X block has trailing input bytes")
        }
        if let expectedLength, output.count != expectedLength {
            throw KaitoError.malformed("LZO1X decoded size does not match declared length")
        }
        return output
    }
}
