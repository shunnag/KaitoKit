import Foundation

/// Google Snappy Framing Format（`.sz` / `.tar.sz` / `.cpio.sz`）の streaming decoder。
/// 参照仕様: Snappy Framing Format (`framing_format.txt`)・Snappy compressed format (`format_description.txt`)。
/// 全データ chunk の masked CRC-32C（Castagnoli）を検証する。
final class SnappyFrameDecompressor: Decompressor {
    /// 必須の 10 byte stream identifier chunk: `0xFF 0x06 0x00 0x00 "sNaPpY"`。
    static let streamIdentifier: [UInt8] = [0xFF, 0x06, 0x00, 0x00, 0x73, 0x4E, 0x61, 0x50, 0x70, 0x59]
    static let maxUncompressedChunkSize = 65_536
    /// 圧縮 chunk は最大 65536 byte の元データ + Snappy overhead + 4 byte CRC。
    private static let maxCompressedChunkLength = 76_494 + 4
    private static let maxSkippableChunkLength = 16 * 1_024 * 1_024

    static func hasMagic(_ prefix: [UInt8]) -> Bool {
        prefix.count >= streamIdentifier.count && prefix.prefix(streamIdentifier.count).elementsEqual(streamIdentifier)
    }

    static func validateHeader(source: any ByteSource, offset: UInt64 = 0) throws {
        guard source.length > offset else { throw KaitoError.truncated }
        let remaining = try Checked.sub(source.length, offset)
        guard remaining >= UInt64(streamIdentifier.count) else { throw KaitoError.truncated }
        let head = try readByteRange(source: source, offset: offset, count: streamIdentifier.count)
        guard head == streamIdentifier else { throw KaitoError.unsupportedFormat }
    }

    private let source: any ByteSource
    private let endOffset: UInt64
    private let limits: ReadLimits
    private var cursor: UInt64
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
        self.limits = limits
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
            chunkCount += 1
            guard chunkCount <= limits.maxMetadataRecordCount else {
                throw KaitoError.limitExceeded("Snappy chunk count")
            }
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
                let decoded = try SnappyBlockDecoder.decode(
                    Array(raw[4...]),
                    maximumLength: Self.maxUncompressedChunkSize
                )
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
                let payload = Array(raw[4...])
                let actualMaskedCRC = Self.maskedCRC32C(payload)
                guard actualMaskedCRC == expectedMaskedCRC else {
                    throw KaitoError.checksumMismatch(entry: 0)
                }
                if !payload.isEmpty {
                    pending = payload
                    pendingOffset = 0
                    return
                }

            case 0x80...0xFE:
                // Padding (0xFE) & reserved skippable chunks (0x80...0xFD)
                guard chunkLength <= Self.maxSkippableChunkLength else {
                    throw KaitoError.limitExceeded("Snappy skippable chunk size")
                }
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

    static func crc32c(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        let table = crc32cTable
        for byte in bytes {
            crc = (crc >> 8) ^ table[Int((crc ^ UInt32(byte)) & 0xFF)]
        }
        return ~crc
    }

    static func maskedCRC32C(_ bytes: [UInt8]) -> UInt32 {
        let crc = crc32c(bytes)
        return ((crc >> 15) | (crc << 17)) &+ 0xA282_EAD8
    }
}

/// Raw Snappy block decoder（`format_description.txt`）。
enum SnappyBlockDecoder {
    static func decode(_ input: [UInt8], maximumLength: Int) throws -> [UInt8] {
        var cursor = 0
        // Leading varint: uncompressed length
        var uncompressedLength: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            guard cursor < input.count else { throw KaitoError.truncated }
            let byte = input[cursor]
            cursor += 1
            guard shift < 64 else { throw KaitoError.malformed("Snappy varint overflow") }
            let part = UInt64(byte & 0x7F)
            if shift == 63 && part > 1 { throw KaitoError.malformed("Snappy varint overflow") }
            uncompressedLength |= (part << shift)
            if (byte & 0x80) == 0 { break }
            shift += 7
        }
        guard uncompressedLength <= UInt64(maximumLength) else {
            throw KaitoError.malformed("Snappy block exceeds maximum uncompressed length")
        }
        let targetLength = Int(uncompressedLength)
        var output: [UInt8] = []
        output.reserveCapacity(targetLength)

        while cursor < input.count {
            let tag = input[cursor]
            cursor += 1
            switch tag & 0x03 {
            case 0:
                // Literal
                let tagLen = Int(tag >> 2)
                let length: Int
                if tagLen < 60 {
                    length = tagLen + 1
                } else {
                    let extraBytes = tagLen - 59 // 1...4
                    guard cursor + extraBytes <= input.count else { throw KaitoError.truncated }
                    var v: UInt64 = 0
                    for i in 0..<extraBytes {
                        v |= UInt64(input[cursor + i]) << UInt64(i * 8)
                    }
                    cursor += extraBytes
                    guard v < UInt64(targetLength) else { throw KaitoError.malformed("Snappy literal length overflow") }
                    length = Int(v) + 1
                }
                guard cursor + length <= input.count else { throw KaitoError.truncated }
                guard output.count + length <= targetLength else {
                    throw KaitoError.malformed("Snappy literal exceeds declared length")
                }
                output.append(contentsOf: input[cursor..<(cursor + length)])
                cursor += length

            case 1:
                // Copy with 1-byte offset
                guard cursor < input.count else { throw KaitoError.truncated }
                let length = Int((tag >> 2) & 0x07) + 4
                let offset = (Int(tag & 0xE0) << 3) | Int(input[cursor])
                cursor += 1
                try appendMatch(to: &output, offset: offset, length: length, limit: targetLength)

            case 2:
                // Copy with 2-byte offset
                guard cursor + 2 <= input.count else { throw KaitoError.truncated }
                let length = Int(tag >> 2) + 1
                let offset = Int(input[cursor]) | (Int(input[cursor + 1]) << 8)
                cursor += 2
                try appendMatch(to: &output, offset: offset, length: length, limit: targetLength)

            default:
                // Copy with 4-byte offset
                guard cursor + 4 <= input.count else { throw KaitoError.truncated }
                let length = Int(tag >> 2) + 1
                let offset64 = UInt64(LittleEndian.uint32(input, at: cursor))
                cursor += 4
                guard offset64 <= UInt64(output.count) else {
                    throw KaitoError.malformed("Snappy match offset out of bounds")
                }
                try appendMatch(to: &output, offset: Int(offset64), length: length, limit: targetLength)
            }
        }

        guard output.count == targetLength else {
            throw KaitoError.malformed("Snappy decoded size does not match declared length")
        }
        return output
    }

    private static func appendMatch(to output: inout [UInt8], offset: Int, length: Int, limit: Int) throws {
        guard offset > 0, offset <= output.count else {
            throw KaitoError.malformed("Snappy match offset out of bounds")
        }
        guard output.count + length <= limit else {
            throw KaitoError.malformed("Snappy match exceeds declared length")
        }
        let start = output.count - offset
        if offset >= length {
            output.append(contentsOf: output[start..<(start + length)])
        } else {
            for i in 0..<length {
                output.append(output[start + i])
            }
        }
    }
}
