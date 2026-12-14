import Darwin

// Microsoft [MS-PATCH] v20160613 を CAB 向けに読み替えた実装。出自と CAB 向けの十一項目の読み替えは
// Documentation/design.md の「CAB LZX の出自と読み替え」に、WIM chunk の差分は verification/2026-09-21-wim.md に記録。
final class LZXDecoder {
    private let windowSize: Int
    private let expectedSize: UInt64
    private let folderContinues: Bool
    private var window: [UInt8]
    private var windowPosition = 0
    private var historyCount = 0
    private typealias RecentOffsets = (first: Int, second: Int, third: Int)
    private var repeated: RecentOffsets = (1, 1, 1)
    private var mainLengths: [Int]
    private var lengthLengths = [Int](repeating: 0, count: 249)
    private var mainTable: LZXHuffmanTable?
    private var lengthTable: LZXHuffmanTable?
    private var alignedTable: LZXHuffmanTable?
    private var blockType = 0
    private var blockRemaining = 0
    private var rawPadding = false
    private var headerRead = false
    private var translationSize: Int64 = 0
    private var decodedSize: UInt64 = 0
    private var declaredSize: UInt64 = 0

    /// CAB の CFDATA frame と WIM の既定 block の展開サイズ。最終 frame だけはこれより短くてよい。
    private static let frameSize = 32_768
    /// E8 変換は folder 先頭から 1 GiB 未満で始まる frame にだけ施す（design.md の読み替え項目 6）。
    private static let e8TranslationLimit: UInt64 = 0x4000_0000
    private static let slotCounts = [30, 32, 34, 36, 38, 42, 50]
    private static let footerBits = (0..<50).map { max(0, min(17, $0 / 2 - 1)) }
    private static let basePositions: [Int] = {
        var result = [0]
        for width in footerBits.dropLast() { result.append(result[result.count - 1] + (1 << width)) }
        return result
    }()

    /// WIM chunk 形式: stream 先頭の E8 header bit が無く、変換サイズは固定。block header は 3 bit の type の後に
    /// 1 bit（1 = block size 32768、0 = 16 bit の size が続く）。根拠: verification/2026-09-21-wim.md の黒箱検証。
    private let wimVariant: Bool

    /// `intelHeader`: stream 先頭の 1 bit（E8 変換サイズの有無）を読むか。CAB は読む。WIM の chunk は
    /// この bit を持たず、変換サイズは固定（`fixedTranslationSize`）で与える。
    init(windowBits: Int, outputSize: UInt64, dictionarySizeLimit: UInt64, folderContinues: Bool = false,
         intelHeader: Bool = true, fixedTranslationSize: Int64 = 0, wimVariant: Bool = false) throws {
        guard (15...21).contains(windowBits) else { throw KaitoError.malformed("cab LZX window bits") }
        let size = 1 << windowBits
        try Checked.size(UInt64(size), limit: dictionarySizeLimit)
        windowSize = size
        expectedSize = outputSize
        self.folderContinues = folderContinues
        window = [UInt8](repeating: 0, count: size)
        mainLengths = [Int](repeating: 0, count: 256 + 8 * Self.slotCounts[windowBits - 15])
        self.wimVariant = wimVariant
        if !intelHeader {
            headerRead = true
            translationSize = fixedTranslationSize
        }
    }

    func decodeFrame(input: [UInt8], outputSize: Int) throws -> [UInt8] {
        guard (1...Self.frameSize).contains(outputSize), decodedSize <= expectedSize,
              UInt64(outputSize) <= expectedSize - decodedSize else {
            throw KaitoError.malformed("cab LZX frame size")
        }
        let requiredSize = folderContinues ? UInt64(Self.frameSize) : min(UInt64(Self.frameSize), expectedSize - decodedSize)
        guard UInt64(outputSize) == requiredSize else {
            throw KaitoError.malformed("cab LZX short intermediate frame")
        }
        var bits = LZXBitReader(input)
        if !headerRead {
            if try bits.read(1) != 0 {
                let high = try bits.read(16), low = try bits.read(16)
                translationSize = Int64(Int32(bitPattern: UInt32(high << 16 | low)))
            }
            headerRead = true
        }
        var output = [UInt8](repeating: 0, count: outputSize)
        var out = 0, position = windowPosition
        let mask = windowSize - 1
        try window.withUnsafeMutableBufferPointer { ringBuffer in
            let ring = ringBuffer.baseAddress!
            try output.withUnsafeMutableBufferPointer { buffer in
                let destination = buffer.baseAddress!
                while out < outputSize {
                    if blockRemaining == 0 {
                        try consumeRawPadding(&bits)
                        try startBlock(&bits)
                    }
                    if blockType == 3 {
                        let count = min(blockRemaining, outputSize - out)
                        try bits.readRaw(into: destination.advanced(by: out), count: count)
                        out += count
                        blockRemaining -= count
                    } else {
                        guard let mainTable, let lengthTable else { throw KaitoError.malformed("cab LZX missing tree") }
                        var remaining = blockRemaining
                        var recent = repeated
                        defer {
                            blockRemaining = remaining
                            repeated = recent
                        }
                        while remaining > 0, out < outputSize {
                            if mainTable.literalWidth != 0, remaining >= 4, outputSize - out >= 4,
                               let packed = mainTable.fourLiterals(try bits.peekPadded(32)) {
                                try bits.consume(4 * mainTable.literalWidth)
                                UnsafeMutableRawPointer(destination).storeBytes(of: packed, toByteOffset: out, as: UInt32.self)
                                out += 4
                                remaining -= 4
                                continue
                            }
                            let symbol = try mainTable.decode(&bits)
                            if symbol < 256 {
                                destination[out] = UInt8(symbol)
                                out += 1
                                remaining -= 1
                            } else {
                                let header = (symbol - 256) & 7, slot = (symbol - 256) >> 3
                                let length = header == 7 ? try lengthTable.decode(&bits) + 9 : header + 2
                                guard length <= remaining, length <= outputSize - out else {
                                    throw KaitoError.malformed("cab LZX match exceeds block or frame")
                                }
                                let offset = try matchOffset(slot: slot, bits: &bits, recent: &recent)
                                // LZX の match offset は最大で window サイズ - 3。
                                guard offset > 0, offset <= historyCount + out, offset <= windowSize - 3 else {
                                    throw KaitoError.malformed("cab LZX match exceeds history")
                                }
                                copyLZMatchFillingBuffer(
                                    window: ring, windowMask: mask, windowPosition: position,
                                    distance: offset, output: destination, outputPosition: out, count: length,
                                    outputLimit: outputSize, block: SIMD16<UInt8>.self
                                )
                                out += length
                                remaining -= length
                            }
                        }
                    }
                }
                appendLZHistory(window: ring, windowMask: mask, windowPosition: &position,
                                output: destination, count: out)
            }
        }
        let nextSize = try Checked.add(decodedSize, UInt64(outputSize))
        // 奇数長の生 block の後ろの padding byte: CAB は末尾の block にも要求する。WIM chunk は末尾では置かないので、
        // 入力が残っているときだけ消費する。根拠: verification/2026-09-21-wim.md の黒箱検証。
        if blockRemaining == 0, rawPadding,
           bits.remainingRawBytes > 0 || (!wimVariant && nextSize == expectedSize) {
            try consumeRawPadding(&bits)
        }
        try bits.finishFrame()
        if !folderContinues, nextSize == expectedSize {
            guard blockRemaining == 0, declaredSize == expectedSize else { throw KaitoError.truncated }
        }
        windowPosition = position; historyCount = min(windowSize, historyCount + out)
        // 辞書には変換前の値を保持し、呼出元へ渡すフレームだけを後処理する。
        translate(&output)
        decodedSize = nextSize
        return output
    }

    private func consumeRawPadding(_ bits: inout LZXBitReader) throws {
        if rawPadding {
            guard try bits.readRawByte() == 0 else { throw KaitoError.malformed("cab LZX uncompressed padding") }
            rawPadding = false
        }
    }

    private func startBlock(_ bits: inout LZXBitReader) throws {
        blockType = try bits.read(3)
        guard (1...3).contains(blockType) else { throw KaitoError.malformed("cab LZX block type") }
        if wimVariant {
            blockRemaining = try bits.read(1) == 1 ? Self.frameSize : try bits.read(16)
        } else {
            blockRemaining = try bits.read(24)
        }
        // 継続フォルダーでは、この cabinet 内の展開量を block 全体の上限にはできない。
        guard blockRemaining > 0, folderContinues || (declaredSize <= expectedSize
              && UInt64(blockRemaining) <= expectedSize - declaredSize) else {
            throw KaitoError.malformed("cab LZX block size")
        }
        declaredSize = try Checked.add(declaredSize, UInt64(blockRemaining))
        if blockType == 3 {
            // 生 block 直前の padding は [MS-PATCH] 2.3.2.1 の規則（整列済みでも 1 word）を WIM にも適用する。
            // 整列済みで始まる WIM の生 block は未確認（boot.wim の 165 個はすべて非整列。verification/2026-09-21-wim.md）。
            try bits.beginRaw()
            func readRepeated() throws -> Int {
                let offset = try bits.readRawOffset()
                // 繰返し offset も match と同じく最大で window サイズ - 3。
                guard offset > 0, offset <= windowSize - 3 else { throw KaitoError.malformed("cab LZX repeated offset") }
                return offset
            }
            repeated = try (readRepeated(), readRepeated(), readRepeated())
            rawPadding = blockRemaining & 1 != 0
        } else {
            if blockType == 2 {
                var lengths = [Int]()
                for _ in 0..<8 { lengths.append(try bits.read(3)) }
                alignedTable = try LZXHuffmanTable(lengths: lengths)
            }
            try Self.readLengths(&mainLengths, range: 0..<256, bits: &bits)
            try Self.readLengths(&mainLengths, range: 256..<mainLengths.count, bits: &bits)
            mainTable = try LZXHuffmanTable(lengths: mainLengths)
            try Self.readLengths(&lengthLengths, range: 0..<249, bits: &bits)
            lengthTable = try LZXHuffmanTable(lengths: lengthLengths, allowEmpty: true)
        }
    }

    private static func readLengths(_ lengths: inout [Int], range: Range<Int>, bits: inout LZXBitReader) throws {
        var preLengths = [Int]()
        for _ in 0..<20 { preLengths.append(try bits.read(4)) }
        let pretree = try LZXHuffmanTable(lengths: preLengths)
        var index = range.lowerBound
        while index < range.upperBound {
            let symbol = try pretree.decode(&bits)
            let count: Int, value: Int
            switch symbol {
            case 0...16:
                count = 1
                value = (lengths[index] - symbol + 17) % 17
            case 17:
                count = try bits.read(4) + 4
                value = 0
            case 18:
                count = try bits.read(5) + 20
                value = 0
            case 19:
                count = try bits.read(1) + 4
                let delta = try pretree.decode(&bits)
                guard delta <= 16 else { throw KaitoError.malformed("cab LZX pretree repeat delta") }
                value = (lengths[index] - delta + 17) % 17
            default:
                throw KaitoError.malformed("cab LZX pretree symbol")
            }
            guard count <= range.upperBound - index else { throw KaitoError.malformed("cab LZX pretree run") }
            for offset in index..<(index + count) { lengths[offset] = value }
            index += count
        }
    }

    @inline(__always)
    private func matchOffset(slot: Int, bits: inout LZXBitReader, recent: inout RecentOffsets) throws -> Int {
        guard Self.footerBits.indices.contains(slot) else { throw KaitoError.malformed("cab LZX position slot") }
        if slot < 3 {
            if slot == 1 { swap(&recent.first, &recent.second) }
            if slot == 2 { swap(&recent.first, &recent.third) }
            return recent.first
        }
        let width = Self.footerBits[slot]
        let footer: Int
        if blockType == 2, width >= 3 {
            guard let alignedTable else { throw KaitoError.malformed("cab LZX missing aligned tree") }
            let high = try bits.read(width - 3)
            footer = try (high << 3) | alignedTable.decode(&bits)
        } else {
            footer = try bits.read(width)
        }
        let offset = Self.basePositions[slot] + footer - 2
        recent = (offset, recent.first, recent.second)
        return offset
    }

    private func translate(_ bytes: inout [UInt8]) {
        guard translationSize != 0, decodedSize < Self.e8TranslationLimit, bytes.count > 10 else { return }
        bytes.withUnsafeMutableBytes { buffer in
            let base = buffer.baseAddress!
            let limit = buffer.count - 10
            var index = 0
            while index < limit {
                let stop = min(index + 4, limit)
                while index < stop, buffer[index] != 0xe8 { index += 1 }
                if index == limit { break }
                if buffer[index] != 0xe8 {
                    guard let marker = memchr(base.advanced(by: index), 0xe8, limit - index) else { break }
                    index = base.distance(to: marker)
                }
                let pointer = Int64(decodedSize) + Int64(index)
                let value = Int64(buffer.loadUnaligned(fromByteOffset: index + 1, as: Int32.self).littleEndian)
                if value >= -pointer, value < translationSize {
                    let displacement = value >= 0 ? value - pointer : value + translationSize
                    let converted = UInt32(truncatingIfNeeded: displacement).littleEndian
                    buffer.storeBytes(of: converted, toByteOffset: index + 1, as: UInt32.self)
                }
                index += 5
            }
        }
    }
}
