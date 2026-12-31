import Foundation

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

    private static let windowSize = 256 * 1_024

    private let source: any ByteSource
    private let endOffset: UInt64
    private var cursor: UInt64

    /// 入力窓。source の `windowOffset` から `windowCount` byte を持つ。これより長い chunk（圧縮 chunk の上限は
    /// 窓より長い）が来たときだけ、その長さまで広げる。
    private var window: UnsafeMutablePointer<UInt8>
    private var windowCapacity: Int
    private var windowOffset: UInt64
    private var windowCount = 0
    /// ここより前では先読みしない。先読みの範囲に読めない byte があったときに、その範囲の終わりを置く。
    private var readAheadResumes: UInt64 = 0

    /// 圧縮 chunk の展開先。どの chunk も宣言長が上限以下なので使い回す。
    private let decoded: UnsafeMutableBufferPointer<UInt8>
    /// 取消し確認の間隔にだけ使う。stream 全体の chunk 数は制限しない（各 chunk は 4 byte 以上を
    /// 消費するので入力長で止まり、出力は EntryStream の entry 上限と展開予算が抑える）。
    private var chunkCount: Int = 0
    /// まだ渡していない出力。`decoded` か窓の中を指し、空になるまで次の chunk を読まない。
    private var pending = UnsafeBufferPointer<UInt8>(start: nil, count: 0)
    private(set) var isFinished = false

    init(source: any ByteSource, offset: UInt64 = 0, compressedSize: UInt64? = nil, limits: ReadLimits) throws {
        let size = try compressedSize ?? Checked.sub(source.length, offset)
        let end = try Checked.add(offset, size)
        guard end <= source.length else { throw KaitoError.truncated }
        try Self.validateHeader(source: source, offset: offset)
        self.source = source
        self.endOffset = end
        self.cursor = offset
        windowOffset = offset
        windowCapacity = Int(min(UInt64(Self.windowSize), max(1, size)))
        window = .allocate(capacity: windowCapacity)
        decoded = .allocate(capacity: Self.maxUncompressedChunkSize + SnappyBlockDecoder.outputSlack)
    }

    deinit {
        window.deallocate()
        decoded.deallocate()
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !isFinished else { return 0 }
        var total = 0
        while total < buffer.count {
            if let next = pending.baseAddress, !pending.isEmpty {
                let n = min(buffer.count - total, pending.count)
                buffer.baseAddress!.advanced(by: total).copyMemory(from: next, byteCount: n)
                pending = UnsafeBufferPointer(rebasing: pending[n...])
                total += n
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
            let header = try input(at: cursor, count: 4)
            let chunkType = header[0]
            let chunkLength = Int(header[1]) | (Int(header[2]) << 8) | (Int(header[3]) << 16)
            cursor = try Checked.add(cursor, 4)
            guard try Checked.add(cursor, UInt64(chunkLength)) <= endOffset else { throw KaitoError.truncated }

            switch chunkType {
            case 0xFF:
                // Stream identifier（先頭および連結 stream の区切り）
                guard chunkLength == 6 else { throw KaitoError.malformed("Snappy stream identifier length is invalid") }
                let id = try input(at: cursor, count: 6)
                guard id.elementsEqual(Self.streamIdentifier[4..<10]) else {
                    throw KaitoError.malformed("Snappy stream identifier payload is invalid")
                }
                cursor = try Checked.add(cursor, 6)

            case 0x00:
                // Compressed data chunk
                guard chunkLength >= 4 else { throw KaitoError.malformed("Snappy compressed chunk is too short") }
                guard chunkLength <= Self.maxCompressedChunkLength else {
                    throw KaitoError.malformed("Snappy compressed chunk exceeds framing limit")
                }
                let raw = try input(at: cursor, count: chunkLength)
                cursor = try Checked.add(cursor, UInt64(chunkLength))
                let decodedCount = try SnappyBlockDecoder.decode(
                    UnsafeBufferPointer(rebasing: raw[4...]), into: decoded
                )
                let payload = UnsafeBufferPointer(rebasing: decoded[..<decodedCount])
                guard Self.maskedCRC32C(payload) == Self.storedChecksum(raw) else {
                    throw KaitoError.checksumMismatch(entry: 0)
                }
                if decodedCount > 0 {
                    pending = payload
                    return
                }

            case 0x01:
                // Uncompressed data chunk
                guard chunkLength >= 4 else { throw KaitoError.malformed("Snappy uncompressed chunk is too short") }
                let payloadLength = chunkLength - 4
                guard payloadLength <= Self.maxUncompressedChunkSize else {
                    throw KaitoError.malformed("Snappy uncompressed chunk exceeds 65536 bytes")
                }
                let raw = try input(at: cursor, count: chunkLength)
                cursor = try Checked.add(cursor, UInt64(chunkLength))
                let payload = UnsafeBufferPointer(rebasing: raw[4...])
                guard Self.maskedCRC32C(payload) == Self.storedChecksum(raw) else {
                    throw KaitoError.checksumMismatch(entry: 0)
                }
                if payloadLength > 0 {
                    pending = payload
                    return
                }

            case 0x80...0xFE:
                // Padding (0xFE) と予約済みの読み飛ばせる chunk (0x80...0xFD)。中身は、窓に入っている分より先を読まない。
                cursor = try Checked.add(cursor, UInt64(chunkLength))

            default:
                // Reserved unskippable chunks (0x02...0x7F)
                throw KaitoError.unsupportedMethod(String(format: "Snappy chunk 0x%02X", chunkType))
            }
        }
        isFinished = true
    }

    /// `position` からの `count` byte を窓の中で返す。次の呼出しまで有効。範囲が `endOffset` を越えないことと、
    /// `position` が前回より戻らないことは呼出側が保証する。
    private func input(at position: UInt64, count: Int) throws -> UnsafeBufferPointer<UInt8> {
        let skipped = position - windowOffset
        if skipped > UInt64(windowCount) || windowCount - Int(skipped) < count {
            try refill(from: position, count: count)
            return UnsafeBufferPointer(start: window, count: count)
        }
        return UnsafeBufferPointer(start: window + Int(skipped), count: count)
    }

    /// 窓を `position` から始め直し、少なくとも `count` byte を入れる。
    ///
    /// 先読みした範囲の失敗は、そこまでの chunk の出力や誤りより先に報告してはならない。先読みが失敗したら
    /// 必要な byte だけを読み直し、その結果に従う。同じ範囲を何度も先読みしないよう、範囲を抜けるまで続ける。
    private func refill(from position: UInt64, count: Int) throws {
        let start = Int(min(position - windowOffset, UInt64(windowCount)))
        let kept = windowCount - start
        if count > windowCapacity {
            let grown = UnsafeMutablePointer<UInt8>.allocate(capacity: count)
            grown.initialize(from: window + start, count: kept)
            window.deallocate()
            window = grown
            windowCapacity = count
        } else if start > 0, kept > 0 {
            memmove(window, window + start, kept)
        }
        windowOffset = position
        windowCount = kept

        while windowCount < count {
            let offset = position + UInt64(windowCount)
            let missing = count - windowCount
            let room = Int(min(UInt64(windowCapacity - windowCount), endOffset - offset))
            if room > missing, offset >= readAheadResumes {
                let actual = (try? source.read(
                    into: UnsafeMutableRawBufferPointer(start: window + windowCount, count: room), at: offset
                )) ?? 0
                if actual > 0, actual <= room {
                    windowCount += actual
                    continue
                }
                readAheadResumes = offset + UInt64(room)
            }
            let actual = try source.read(
                into: UnsafeMutableRawBufferPointer(start: window + windowCount, count: missing), at: offset
            )
            guard actual > 0, actual <= missing else { throw KaitoError.truncated }
            windowCount += actual
        }
    }

    /// data chunk の先頭 4 byte（little-endian の masked CRC-32C）。
    private static func storedChecksum(_ chunk: UnsafeBufferPointer<UInt8>) -> UInt32 {
        UInt32(littleEndian: UnsafeRawPointer(chunk.baseAddress!).loadUnaligned(as: UInt32.self))
    }

    // テスト専用。読取経路は maskedCRC32C を使う。
    static func crc32c(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBufferPointer { CRC32C.checksum($0) }
    }

    // CRC-32C (Castagnoli) + Snappy framing mask
    static func maskedCRC32C(_ bytes: [UInt8]) -> UInt32 {
        bytes.withUnsafeBufferPointer { maskedCRC32C($0) }
    }

    private static func maskedCRC32C(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        let crc = CRC32C.checksum(bytes)
        return ((crc >> 15) | (crc << 17)) &+ 0xA282_EAD8
    }
}

/// Raw Snappy block decoder（`format_description.txt`）。
///
/// 呼出側の buffer に literal と copy をその場に書く。
enum SnappyBlockDecoder {
    /// 短い literal と copy は 16 byte 単位で書き、宣言長を最大でこの長さだけ越える。
    static let outputSlack = 64

    /// 宣言長だけの配列を返す。テスト専用。
    static func decode(_ input: [UInt8], maximumLength: Int) throws -> [UInt8] {
        try input.withUnsafeBufferPointer { input in
            var cursor = 0
            let declared = try declaredLength(input, cursor: &cursor, maximumLength: maximumLength)
            return try [UInt8](unsafeUninitializedCapacity: declared + outputSlack) { output, initializedCount in
                initializedCount = try decode(
                    input, into: UnsafeMutableBufferPointer(rebasing: output[..<(declared + outputSlack)])
                )
            }
        }
    }

    /// 先頭の varint: 展開後の長さ。仕様の上限は 2^32 - 1 なので 5 byte まで。
    private static func declaredLength(
        _ input: UnsafeBufferPointer<UInt8>, cursor: inout Int, maximumLength: Int
    ) throws -> Int {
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
        return Int(declared)
    }

    /// 一つの block を `output` へ展開し、書いた長さを返す。展開後の長さの上限は `output` から
    /// `outputSlack` を除いた長さで、余白には宣言長を越えて書いた byte が残る。
    static func decode(_ input: UnsafeBufferPointer<UInt8>, into output: UnsafeMutableBufferPointer<UInt8>) throws -> Int {
        var cursor = 0
        let targetLength = try declaredLength(input, cursor: &cursor, maximumLength: output.count - outputSlack)
        guard targetLength > 0 else {
            // 要素はどれも 1 byte 以上を出力するので、長さ 0 の block に要素は置けない。
            guard cursor == input.count else { throw KaitoError.malformed("Snappy literal exceeds declared length") }
            return 0
        }
        guard let inputBase = input.baseAddress else { throw KaitoError.truncated }
        guard let out = output.baseAddress else { throw KaitoError.malformed("Snappy output has no storage") }

        var produced = 0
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
                if literalLength <= 16, input.count &- cursor >= 16 {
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
            if offset >= 16 {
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
        return produced
    }
}
