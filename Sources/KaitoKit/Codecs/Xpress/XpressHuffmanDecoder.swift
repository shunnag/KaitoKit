import Foundation

// Microsoft [MS-XCA] v20240423 §2.1〜2.2 "LZ77+Huffman"（Xpress Huffman）の公開仕様に基づくクリーンルーム実装。
// WIM の chunk は 1 chunk = 1 block（先頭 256 byte の符号長表 + 16 bit word 単位の bit stream）。
enum XpressHuffmanDecoder {
    /// 1 block（WIM では 1 chunk）を展開する。`outputSize` は宣言された展開後サイズ。
    static func decode(_ input: [UInt8], outputSize: Int) throws -> [UInt8] {
        guard input.count >= 256 else { throw KaitoError.truncated }
        // §2.1.4.3: 512 symbol の符号長を 4 bit ずつ（偶数 symbol が下位、奇数が上位）。
        var lengths = [Int](repeating: 0, count: 512)
        for index in 0..<256 {
            lengths[index * 2] = Int(input[index] & 0x0F)
            lengths[index * 2 + 1] = Int(input[index] >> 4)
        }
        let table = try LZXHuffmanTable(lengths: lengths, xpress: true)
        guard outputSize > 0 else { return [] }
        return try [UInt8](unsafeUninitializedCapacity: outputSize) { buffer, initialized in
            try input.withUnsafeBytes { bytes in
                try expand(bytes, table: table, output: buffer.baseAddress!, outputSize: outputSize)
            }
            initialized = outputSize
        }
    }

    private static func expand(_ input: UnsafeRawBufferPointer, table: LZXHuffmanTable,
                               output: UnsafeMutablePointer<UInt8>, outputSize: Int) throws {
        var out = 0
        // §2.2.4: 32 bit register に常に 16 bit 以上を保つ。
        var position = 256
        func read16() -> UInt32 {
            guard position + 2 <= input.count else { position += 2; return 0 }
            let value = UInt32(input.loadUnaligned(fromByteOffset: position, as: UInt16.self).littleEndian)
            position += 2
            return value
        }
        var bits: UInt32 = read16() << 16 | read16()
        var extra = 16
        func consume(_ count: Int) {
            bits &<<= count
            extra &-= count
            if extra < 0 {
                bits |= read16() &<< (0 &- extra)
                extra &+= 16
            }
        }
        while out < outputSize {
            if table.literalWidth != 0, outputSize - out >= 4, position + 2 <= input.count {
                let word = Int(input.loadUnaligned(fromByteOffset: position, as: UInt16.self).littleEndian)
                if let packed = table.fourLiterals(Int(bits) | word &>> extra) {
                    consume(2 * table.literalWidth)
                    consume(2 * table.literalWidth)
                    UnsafeMutableRawPointer(output).storeBytes(of: packed, toByteOffset: out, as: UInt32.self)
                    out += 4
                    continue
                }
            }
            let entry = table.lookup(UInt16(truncatingIfNeeded: bits >> 16))
            let symbol = entry & 0x3FF
            let length = entry >> 10
            consume(length)
            if symbol < 256 {
                output[out] = UInt8(symbol)
                out &+= 1
                continue
            }
            // symbol 256 は「長さ 3・距離 1 の match」と終端の両方を表す（§2.1.4.1 の式と §2.2.4）。出力が
            // 揃うまでは match として扱い、終端は出力完了後に読まれない。
            let match = symbol - 256
            var matchLength = match & 15
            let offsetBits = match >> 4
            if matchLength == 15 {
                guard position < input.count else { throw KaitoError.truncated }
                matchLength = Int(input[position]); position += 1
                if matchLength == 255 {
                    guard position + 2 <= input.count else { throw KaitoError.truncated }
                    matchLength = Int(input[position]) | Int(input[position + 1]) << 8
                    position += 2
                    guard matchLength >= 15 else { throw KaitoError.malformed("xpress long match length") }
                    matchLength -= 15
                }
                matchLength += 15
            }
            matchLength += 3
            let offset = (Int(bits) | (1 << 32)) &>> (32 &- offsetBits)
            consume(offsetBits)
            guard offset <= out else { throw KaitoError.malformed("xpress match offset exceeds history") }
            guard matchLength <= outputSize - out else { throw KaitoError.malformed("xpress match exceeds the block") }
            let target = output.advanced(by: out)
            let source = target.advanced(by: -offset)
            if offset >= 16, matchLength <= 16, outputSize - out >= 16 {
                memcpy(target, source, 16)
            } else if offset == 1 {
                memset(target, Int32(source.pointee), matchLength)
            } else if matchLength <= offset {
                copyLZSpan(from: source, to: target, count: matchLength)
            } else {
                var copied = 0
                while copied < matchLength {
                    let batch = min(offset + copied, matchLength - copied)
                    copyLZSpan(from: source, to: target.advanced(by: copied), count: batch)
                    copied += batch
                }
            }
            out &+= matchLength
        }
        // 入力を使い切らずに終わる block は許す（終端 symbol と padding が続く）。
        guard position <= input.count + 4 else { throw KaitoError.malformed("xpress bit stream overrun") }
    }
}
