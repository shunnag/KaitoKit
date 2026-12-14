import Foundation
private import CBzip2

/// Google Snappy Framing Format（`.sz` / `.tar.sz` / `.cpio.sz`）の streaming decoder。
/// 参照仕様: Snappy Framing Format (`framing_format.txt`)・Snappy compressed format (`format_description.txt`)。
/// 全データ chunk の masked CRC-32C（Castagnoli）を検証する。
final class SnappyFrameDecompressor: Decompressor {
    /// 必須の 10 byte stream identifier chunk: `0xFF 0x06 0x00 0x00 "sNaPpY"`。
    static let streamIdentifier: [UInt8] = [0xFF, 0x06, 0x00, 0x00, 0x73, 0x4E, 0x61, 0x50, 0x70, 0x59]
    static let maxUncompressedChunkSize = 65_536
    /// 圧縮 chunk の上限。raw Snappy の要素はどれも 1 byte 以上を出力し、1 出力 byte あたり最も長いのは
    /// 長さを 4 byte で書いた 1 byte の literal（tag 1 + 長さ 4 + data 1 = 6 byte）。65536 byte に展開される
    /// 妥当な block は varint 5 byte + 6 × 65536 byte を超えないので、これに 4 byte の CRC を足した長さより
    /// 長い chunk は必ず不正。
    private static let maxCompressedChunkLength = 4 + 5 + 6 * maxUncompressedChunkSize

    static func hasMagic(_ prefix: [UInt8]) -> Bool {
        prefix.count >= streamIdentifier.count && prefix.prefix(streamIdentifier.count).elementsEqual(streamIdentifier)
    }

    /// 先頭は必ず stream identifier chunk（framing_format.txt 4.1）。署名と違えば unsupportedFormat、
    /// 署名の途中で切れていれば truncated。
    static func validateHeader(source: any ByteSource, offset: UInt64 = 0) throws {
        guard source.length > offset else { throw KaitoError.truncated }
        let remaining = try Checked.sub(source.length, offset)
        let count = Int(min(remaining, UInt64(streamIdentifier.count)))
        let head = try readByteRange(source: source, offset: offset, count: count)
        guard head.elementsEqual(streamIdentifier.prefix(count)) else { throw KaitoError.unsupportedFormat }
        guard count == streamIdentifier.count else { throw KaitoError.truncated }
    }

    private let source: any ByteSource
    private let endOffset: UInt64
    private var cursor: UInt64
    /// 取消し確認の間隔にだけ使う。stream 全体の chunk 数は制限しない（各 chunk は 4 byte 以上を
    /// 消費するので入力長で止まり、出力は EntryStream の entry 上限と展開予算が抑える）。
    private var chunkCount: Int = 0
    private var pending: [UInt8] = []
    private var pendingOffset: Int = 0
    private(set) var isFinished = false

    init(source: any ByteSource, offset: UInt64 = 0, compressedSize: UInt64? = nil, limits: ReadLimits) throws {
        let size = try compressedSize ?? Checked.sub(source.length, offset)
        let end = try Checked.add(offset, size)
        guard end <= source.length else { throw KaitoError.truncated }
        try Self.validateHeader(source: source, offset: offset)
        self.source = source
        self.endOffset = end
        self.cursor = offset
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
            if cursor >= endOffset {
                isFinished = true
                break
            }
            try decodeNextChunk()
        }
        return total
    }

    private func decodeNextChunk() throws {
        while cursor < endOffset {
            try checkCancellation(every: chunkCount)
            chunkCount &+= 1
            guard try Checked.add(cursor, 4) <= endOffset else { throw KaitoError.truncated }
            let header = try readByteRange(source: source, offset: cursor, count: 4)
            let chunkType = header[0]
            let chunkLength = Int(header[1]) | (Int(header[2]) << 8) | (Int(header[3]) << 16)
            cursor = try Checked.add(cursor, 4)
            guard try Checked.add(cursor, UInt64(chunkLength)) <= endOffset else { throw KaitoError.truncated }

            switch chunkType {
            case 0xFF:
                // Stream identifier（先頭および連結 stream の区切り）
                guard chunkLength == 6 else { throw KaitoError.malformed("Snappy stream identifier length is invalid") }
                let id = try readByteRange(source: source, offset: cursor, count: 6)
                guard id == Array(Self.streamIdentifier[4..<10]) else {
                    throw KaitoError.malformed("Snappy stream identifier payload is invalid")
                }
                cursor = try Checked.add(cursor, 6)

            case 0x00:
                // Compressed data chunk
                guard chunkLength >= 4 else { throw KaitoError.malformed("Snappy compressed chunk is too short") }
                guard chunkLength <= Self.maxCompressedChunkLength else {
                    throw KaitoError.malformed("Snappy compressed chunk exceeds framing limit")
                }
                let raw = try readByteRange(source: source, offset: cursor, count: chunkLength)
                cursor = try Checked.add(cursor, UInt64(chunkLength))
                let expectedMaskedCRC = LittleEndian.uint32(raw, at: 0)
                let decoded = try raw.withUnsafeBufferPointer { chunk in
                    try SnappyBlockDecoder.decode(
                        UnsafeBufferPointer(rebasing: chunk[4...]),
                        maximumLength: Self.maxUncompressedChunkSize
                    )
                }
                let actualMaskedCRC = Self.maskedCRC32C(decoded)
                guard actualMaskedCRC == expectedMaskedCRC else {
                    throw KaitoError.checksumMismatch(entry: 0)
                }
                if !decoded.isEmpty {
                    pending = decoded
                    pendingOffset = 0
                    return
                }

            case 0x01:
                // Uncompressed data chunk
                guard chunkLength >= 4 else { throw KaitoError.malformed("Snappy uncompressed chunk is too short") }
                let payloadLength = chunkLength - 4
                guard payloadLength <= Self.maxUncompressedChunkSize else {
                    throw KaitoError.malformed("Snappy uncompressed chunk exceeds 65536 bytes")
                }
                let raw = try readByteRange(source: source, offset: cursor, count: chunkLength)
                cursor = try Checked.add(cursor, UInt64(chunkLength))
                let expectedMaskedCRC = LittleEndian.uint32(raw, at: 0)
                let actualMaskedCRC = raw.withUnsafeBufferPointer {
                    Self.maskedCRC32C(UnsafeBufferPointer(rebasing: $0[4...]))
                }
                guard actualMaskedCRC == expectedMaskedCRC else {
                    throw KaitoError.checksumMismatch(entry: 0)
                }
                if payloadLength > 0 {
                    pending = raw
                    pendingOffset = 4
                    return
                }

            case 0x80...0xFE:
                // Padding (0xFE) と予約済みの読み飛ばせる chunk (0x80...0xFD)。中身は読まない。
                cursor = try Checked.add(cursor, UInt64(chunkLength))

            default:
                // Reserved unskippable chunks (0x02...0x7F)
                throw KaitoError.unsupportedMethod(String(format: "Snappy chunk 0x%02X", chunkType))
            }
        }
        isFinished = true
    }

    // Castagnoli CRC-32C (0x82F63B78) + Snappy framing mask
    private static let crc32cTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt32(i)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x82F6_3B78 : (crc >> 1)
            }
            table[i] = crc
        }
        return table
    }()

    #if arch(arm64) || arch(x86_64)
    private static let hasCRCInstructions = kk_crc32c_supported() != 0
    private static let hasFolding = kk_crc16_has_folding()
    #endif

    static func crc32c(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBufferPointer { crc32c($0) }
    }

    private static func crc32c(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        #if arch(arm64) || arch(x86_64)
        if hasCRCInstructions {
            return kk_crc32c(bytes.baseAddress, bytes.count, hasFolding)
        }
        #endif
        var crc: UInt32 = 0xFFFF_FFFF
        let table = crc32cTable
        for byte in bytes {
            crc = (crc >> 8) ^ table[Int((crc ^ UInt32(byte)) & 0xFF)]
        }
        return ~crc
    }

    static func maskedCRC32C(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBufferPointer { maskedCRC32C($0) }
    }

    private static func maskedCRC32C(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        let crc = crc32c(bytes)
        return ((crc >> 15) | (crc << 17)) &+ 0xA282_EAD8
    }
}

/// Raw Snappy block decoder（`format_description.txt`）。
///
/// 展開後の長さ（先頭の varint）だけの出力を 1 回確保し、literal と copy をその場に書く。
enum SnappyBlockDecoder {
    static func decode(_ input: [UInt8], maximumLength: Int) throws -> [UInt8] {
        try input.withUnsafeBufferPointer { try decode($0, maximumLength: maximumLength) }
    }

    static func decode(_ input: UnsafeBufferPointer<UInt8>, maximumLength: Int) throws -> [UInt8] {
        // 先頭の varint: 展開後の長さ。仕様の上限は 2^32 - 1 なので 5 byte まで。
        var cursor = 0
        var declared: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard cursor < input.count else { throw KaitoError.truncated }
            let byte = input[cursor]
            cursor += 1
            declared |= UInt64(byte & 0x7F) << shift
            if byte & 0x80 == 0 { break }
            shift += 7
            guard shift < 35 else { throw KaitoError.malformed("Snappy varint overflow") }
        }
        guard declared <= UInt64(UInt32.max) else { throw KaitoError.malformed("Snappy varint overflow") }
        guard declared <= UInt64(max(0, maximumLength)) else {
            throw KaitoError.malformed("Snappy block exceeds maximum uncompressed length")
        }
        let targetLength = Int(declared)
        guard targetLength > 0 else {
            // 要素はどれも 1 byte 以上を出力するので、長さ 0 の block に要素は置けない。
            guard cursor == input.count else { throw KaitoError.malformed("Snappy literal exceeds declared length") }
            return []
        }
        guard let inputBase = input.baseAddress else { throw KaitoError.truncated }

        return try [UInt8](unsafeUninitializedCapacity: targetLength) { output, initializedCount in
            var produced = 0
            defer { initializedCount = produced }
            guard let out = output.baseAddress else { throw KaitoError.malformed("Snappy output has no storage") }
            while cursor < input.count {
                let tag = inputBase[cursor]
                cursor &+= 1
                let length: Int
                let offset: Int
                switch tag & 0x03 {
                case 0:
                    // Literal: 長さ - 1 が tag の上位 6 bit。60...63 なら後続 1...4 byte の little-endian 値。
                    var lengthMinusOne = Int(tag >> 2)
                    if lengthMinusOne >= 60 {
                        let extraBytes = lengthMinusOne - 59
                        guard input.count &- cursor >= extraBytes else { throw KaitoError.truncated }
                        var value = 0
                        for index in 0..<extraBytes {
                            value |= Int(inputBase[cursor &+ index]) << (8 &* index)
                        }
                        cursor &+= extraBytes
                        lengthMinusOne = value
                    }
                    guard lengthMinusOne < targetLength &- produced else {
                        throw KaitoError.malformed("Snappy literal exceeds declared length")
                    }
                    let literalLength = lengthMinusOne &+ 1
                    guard input.count &- cursor >= literalLength else { throw KaitoError.truncated }
                    if literalLength <= 16, targetLength &- produced >= 16, input.count &- cursor >= 16 {
                        memcpy(out + produced, inputBase + cursor, 16)
                    } else {
                        memcpy(out + produced, inputBase + cursor, literalLength)
                    }
                    cursor &+= literalLength
                    produced &+= literalLength
                    continue

                case 1:
                    // Copy with 1-byte offset: 長さ 4...11、offset は tag の上位 3 bit + 1 byte。
                    guard cursor < input.count else { throw KaitoError.truncated }
                    length = Int((tag >> 2) & 0x07) + 4
                    offset = (Int(tag >> 5) << 8) | Int(inputBase[cursor])
                    cursor &+= 1

                case 2:
                    // Copy with 2-byte offset: 長さ 1...64。
                    guard input.count &- cursor >= 2 else { throw KaitoError.truncated }
                    length = Int(tag >> 2) + 1
                    offset = Int(UInt16(littleEndian: UnsafeRawPointer(inputBase + cursor).loadUnaligned(as: UInt16.self)))
                    cursor &+= 2

                default:
                    // Copy with 4-byte offset: 長さ 1...64。
                    guard input.count &- cursor >= 4 else { throw KaitoError.truncated }
                    length = Int(tag >> 2) + 1
                    offset = Int(UInt32(littleEndian: UnsafeRawPointer(inputBase + cursor).loadUnaligned(as: UInt32.self)))
                    cursor &+= 4
                }
                guard offset > 0, offset <= produced else {
                    throw KaitoError.malformed("Snappy match offset out of bounds")
                }
                guard length <= targetLength &- produced else {
                    throw KaitoError.malformed("Snappy match exceeds declared length")
                }
                let target = out + produced
                let source = UnsafePointer(target - offset)
                if offset >= 16, targetLength &- produced >= 64 {
                    memcpy(target, source, 16)
                    if length > 16 {
                        memcpy(target + 16, source + 16, 16)
                        if length > 32 {
                            memcpy(target + 32, source + 32, 16)
                            memcpy(target + 48, source + 48, 16)
                        }
                    }
                } else if offset == 1 {
                    if length == 64 {
                        memset(target, Int32(source[0]), 64)
                    } else {
                        memset(target, Int32(source[0]), length)
                    }
                } else if offset >= length {
                    copyLZSpan(from: source, to: target, count: length)
                } else {
                    var copied = 0
                    while copied < length {
                        let batch = min(offset &+ copied, length &- copied)
                        copyLZSpan(from: source, to: target.advanced(by: copied), count: batch)
                        copied &+= batch
                    }
                }
                produced &+= length
            }
            guard produced == targetLength else {
                throw KaitoError.malformed("Snappy decoded size does not match declared length")
            }
        }
    }
}
