import Foundation

/// bzip2 stream の byte 境界に現れる framing。直列 decoder の連結 stream 判定と、
/// 並列 decoder の区間走査が同じ定義を使う。
///
/// stream は `"BZh"` と block size 桁（`'1'...'9'`、100 000 byte 単位）の 4 byte header で
/// 始まり、直後に最初の block の magic（BCD の π）か、空 stream なら終端 magic（BCD の √π）が
/// 続く。以後の block と終端は bit 単位で詰められるため、byte 境界に並ぶのは stream 先頭だけ。
enum Bzip2StreamLayout {
    /// stream 先頭の `"BZh"`。
    static let signature: [UInt8] = [0x42, 0x5a, 0x68]

    /// signature 直後の block size 桁 `'1'...'9'`。
    static let levelDigits: ClosedRange<UInt8> = 0x31...0x39

    /// block size 桁から引くと level 1...9 になる ASCII `'0'`。
    static let levelDigitBase: UInt8 = 0x30

    /// signature と block size 桁からなる stream header の長さ。
    static let streamHeaderLength = 4

    /// block 先頭の 48 bit magic（BCD の π）。
    static let blockMagic: [UInt8] = [0x31, 0x41, 0x59, 0x26, 0x53, 0x59]

    /// stream 終端 trailer の 48 bit magic（BCD の √π）。
    static let endOfStreamMagic: [UInt8] = [0x17, 0x72, 0x45, 0x38, 0x50, 0x90]

    /// stream header と、それに続く最初の block magic または終端 magic の長さ。
    static let headerLength = 10

    static let bitsPerByte: UInt64 = 8
    static let magicBitCount: UInt64 = 48
    static let crcBitCount: UInt64 = 32
    static let trailerBitCount = magicBitCount + crcBitCount
    static let framingByteCount = streamHeaderLength + Int(trailerBitCount / bitsPerByte)

    enum Kind { case block, end, stream }
    struct Marker {
        let bit: UInt64
        let kind: Kind
    }

    private struct Candidate: Equatable {
        let offset: Int
        let alignment: Int
        let kind: Kind
        let magic: UInt64
    }

    private static let index: (keys: [UInt8], candidates: [Candidate]) = {
        var keys = [UInt8](repeating: 0, count: 65_536)
        var candidates: [Candidate] = []
        func insert(_ pattern: [UInt8], _ kind: Kind, _ alignment: Int, _ magic: UInt64) {
            for position in 1...4 {
                let key = Int(pattern[position]) << 8 | Int(pattern[position + 1])
                let candidate = Candidate(offset: 4 - position, alignment: alignment, kind: kind, magic: magic)
                if keys[key] == 0 {
                    candidates.append(candidate)
                    keys[key] = UInt8(candidates.count)
                } else {
                    precondition(candidates[Int(keys[key]) - 1] == candidate)
                }
            }
        }
        for (kind, magic) in [(Kind.block, blockMagic), (.end, endOfStreamMagic)] {
            let value = magic.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            for alignment in 0..<8 {
                let shifted = value << (8 - alignment)
                let pattern = (0..<7).map { UInt8(truncatingIfNeeded: shifted >> ((6 - $0) * 8)) }
                insert(pattern, kind, alignment, value)
            }
            for digit in levelDigits { insert(signature + [digit] + magic, .stream, 0, 0) }
        }
        return (keys, candidates)
    }()

    /// 先頭・末尾の部分 byte を含め、全ての bit 整列の候補を返す。
    /// baseBit と窓の終端の加算は呼出側で検査する。
    static func markers(in bytes: UnsafeRawBufferPointer, baseBit: UInt64) -> [Marker] {
        guard bytes.count >= blockMagic.count else { return [] }
        var found: [Marker] = []
        index.keys.withUnsafeBufferPointer { keys in
            var cursor = 0
            while cursor <= bytes.count - 6 {
                let key = UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: cursor + 4, as: UInt16.self))
                let slot = keys[Int(key)]
                let group = cursor
                cursor += 4
                if slot == 0 { continue }
                let candidate = index.candidates[Int(slot) - 1]
                let offset = group + candidate.offset
                if candidate.kind == .stream {
                    guard isStreamStart(bytes, at: offset) else { continue }
                } else {
                    let length = candidate.alignment == 0 ? 6 : 7
                    guard offset <= bytes.count - length else { continue }
                    var value: UInt64 = 0
                    for position in offset..<(offset + length) { value = (value << 8) | UInt64(bytes[position]) }
                    if candidate.alignment != 0 { value >>= 8 - candidate.alignment }
                    guard value & 0xffff_ffff_ffff == candidate.magic else { continue }
                }
                let bit = baseBit + UInt64(offset) * bitsPerByte + UInt64(candidate.alignment)
                found.append(Marker(bit: bit, kind: candidate.kind))
            }
        }
        return found
    }

    static func combinedCRC(_ combined: UInt32, blockCRC: UInt32) -> UInt32 {
        ((combined << 1) | (combined >> 31)) ^ blockCRC
    }

    /// 呼出側が 32 bit 全体の存在を保証する。
    static func crc(in bytes: UnsafeRawBufferPointer, atBit bit: UInt64) -> UInt32 {
        let offset = Int(bit / bitsPerByte), shift = Int(bit % bitsPerByte)
        var value: UInt32 = 0
        for index in 0..<4 {
            var byte = bytes[offset + index] << shift
            if shift != 0 { byte |= bytes[offset + index + 1] >> (8 - shift) }
            value = (value << 8) | UInt32(byte)
        }
        return value
    }

    /// 範囲と確保量は呼出側で検査する。level は ASCII 桁ではなく 1...9。
    static func reframe(stream headerLevel: UInt8, bits: UnsafeRawBufferPointer, firstBit: UInt64,
                        bitCount: UInt64, blockCRC: UInt32) -> Data {
        let payloadCount = Int((bitCount + 7) / bitsPerByte)
        var result = Data(count: framingByteCount + payloadCount)
        result.replaceSubrange(0..<signature.count, with: signature)
        result[streamHeaderLength - 1] = headerLevel + levelDigitBase
        let firstByte = Int(firstBit / bitsPerByte), shift = Int(firstBit % bitsPerByte)
        result.withUnsafeMutableBytes { (storage: UnsafeMutableRawBufferPointer) in
            guard payloadCount > 0 else { return }
            if shift == 0 {
                let target = UnsafeMutableRawBufferPointer(rebasing: storage[streamHeaderLength..<(streamHeaderLength + payloadCount)])
                target.copyMemory(from: UnsafeRawBufferPointer(rebasing: bits[firstByte..<(firstByte + payloadCount)]))
                return
            }
            var index = 0
            while payloadCount - index > 8 {
                let offset = firstByte + index
                let head = UInt64(bigEndian: bits.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                let packed = (head << shift) | (UInt64(bits[offset + 8]) >> (8 - shift))
                storage.storeBytes(of: packed.bigEndian, toByteOffset: streamHeaderLength + index, as: UInt64.self)
                index += 8
            }
            while index < payloadCount {
                let offset = firstByte + index
                var byte = bits[offset] << shift
                if offset + 1 < bits.count { byte |= bits[offset + 1] >> (8 - shift) }
                storage[streamHeaderLength + index] = byte
                index += 1
            }
        }
        let remainder = Int(bitCount % bitsPerByte)
        if remainder != 0 { result[streamHeaderLength + payloadCount - 1] &= UInt8.max << (8 - remainder) }
        let trailer = endOfStreamMagic + (0..<4).map { UInt8(truncatingIfNeeded: blockCRC >> ((3 - $0) * 8)) }
        let trailerStart = streamHeaderLength + Int(bitCount / bitsPerByte)
        for (index, byte) in trailer.enumerated() {
            result[trailerStart + index] |= byte >> remainder
            if remainder != 0 { result[trailerStart + index + 1] |= byte << (8 - remainder) }
        }
        return result
    }

    /// `bytes` の `offset` から stream header（`"BZh"` と block size 桁）が始まるかどうか。
    /// 呼出側が `offset + streamHeaderLength <= bytes.count` を保証する。
    @inline(__always)
    static func isStreamHeader(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> Bool {
        bytes[offset] == signature[0] && bytes[offset + 1] == signature[1]
            && bytes[offset + 2] == signature[2] && levelDigits.contains(bytes[offset + 3])
    }

    /// `bytes` の `offset` から stream header と block magic または終端 magic の
    /// `headerLength` byte が始まるかどうか。範囲外なら false。
    @inline(__always)
    static func isStreamStart(_ bytes: UnsafeRawBufferPointer, at offset: Int) -> Bool {
        guard offset >= 0, offset + headerLength <= bytes.count,
              isStreamHeader(bytes, at: offset) else { return false }
        let magic = bytes[(offset + streamHeaderLength)..<(offset + headerLength)]
        return magic.elementsEqual(blockMagic) || magic.elementsEqual(endOfStreamMagic)
    }
}
