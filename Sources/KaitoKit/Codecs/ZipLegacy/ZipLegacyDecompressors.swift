import Foundation

// PKWARE APPNOTE.TXT 6.3.10 §5.1（Shrinking）、§5.2（Reducing）、§5.3（Imploding）の公開仕様に基づく
// クリーンルーム実装。APPNOTE が暗黙にしている bit 順（byte 内 LSB 先頭）と終端（宣言された展開後サイズで
// 止まる）は、自作 encoder の出力を Info-ZIP unzip / 7-Zip / deark が同じ内容に展開することで確定した
//（2026-09-21 の検証記録）。Info-ZIP / 7-Zip / deark / PKZIP の実装ソースは開いていない。

/// 圧縮範囲を LSB 先頭で読む bit reader。入力が尽きたら truncated。
/// 同じ LSB 先頭の streaming 読みは Deflate64 の inline reservoir にもある（一覧: Core/BitReader.swift の先頭）。
private struct ZipLegacyBitReader {
    private let source: any ByteSource
    private let end: UInt64
    private var offset: UInt64
    private var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
    private var bufferOffset = 0
    private var bufferCount = 0
    private var bits: UInt64 = 0
    private var bitCount = 0

    init(source: any ByteSource, offset: UInt64, compressedSize: UInt64) throws {
        end = try Checked.add(offset, compressedSize)
        guard end <= source.length else { throw KaitoError.truncated }
        self.source = source
        self.offset = offset
    }

    private mutating func fill() throws -> Bool {
        guard offset < end else { return false }
        let count = Int(min(UInt64(buffer.count), end - offset))
        let position = offset
        let source = self.source
        let read = try buffer.withUnsafeMutableBytes { raw in
            try source.read(into: UnsafeMutableRawBufferPointer(rebasing: raw[..<count]), at: position)
        }
        guard read > 0, read <= count else { throw KaitoError.truncated }
        offset += UInt64(read)
        bufferOffset = 0
        bufferCount = read
        return true
    }

    @inline(__always)
    mutating func peek(_ count: Int) throws -> Int {
        precondition(count >= 0 && count <= 32)
        if bitCount < count {
            if bufferCount - bufferOffset >= 4 {
                let word = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: bufferOffset, as: UInt32.self) }
                bits |= UInt64(UInt32(littleEndian: word)) &<< bitCount
                bufferOffset += 4
                bitCount += 32
            } else {
                try refill(count)
            }
        }
        return Int(bits & ((1 &<< count) &- 1))
    }

    private mutating func refill(_ count: Int) throws {
        while bitCount < count {
            if bufferOffset == bufferCount, try !fill() { break }
            bits |= UInt64(buffer[bufferOffset]) &<< bitCount
            bufferOffset += 1
            bitCount += 8
        }
    }

    @inline(__always)
    mutating func consume(_ count: Int) throws {
        guard bitCount >= count else { throw KaitoError.truncated }
        bits &>>= count
        bitCount -= count
    }

    @inline(__always)
    mutating func read(_ count: Int) throws -> Int {
        let value = try peek(count)
        try consume(count)
        return value
    }

    @inline(__always)
    mutating func readBit() throws -> Int { try read(1) }
}

/// 宣言された展開後サイズと生成済み byte 数だけを持つ進捗カウンタ。`isFinished` は宣言サイズへの到達。
private struct OutputPump {
    let expectedSize: UInt64
    var produced: UInt64 = 0
    var isFinished: Bool { produced == expectedSize }
}

// MARK: - Shrink (method 1)

/// §5.1: 動的 LZW（9〜13 bit）。code 256 の後の 1 = code size 拡大、2 = 葉の部分クリア。
/// 失敗は latch しない。`read(into:)` が throw した後の状態は未規定なので、instance を破棄する。
final class ShrinkDecompressor: Decompressor {
    private static let maximumBits = 13
    private var reader: ZipLegacyBitReader
    private var pump: OutputPump
    private var state = State()

    private struct Entry {
        var prefix: Int16 = -1
        var suffix: UInt8 = 0
        var hasChild = false
        var length: UInt8 = 0
        var word: UInt64 = 0
    }

    private var dictionary = [Entry](repeating: Entry(), count: 1 << maximumBits)
    private var pendingString = [UInt8](repeating: 0, count: (1 << maximumBits) + 1)

    init(source: any ByteSource, offset: UInt64, compressedSize: UInt64, expectedSize: UInt64) throws {
        reader = try ZipLegacyBitReader(source: source, offset: offset, compressedSize: compressedSize)
        pump = OutputPump(expectedSize: expectedSize)
        for code in 0..<256 { dictionary[code] = Entry(length: 1, word: UInt64(code)) }
    }

    var isFinished: Bool { pump.isFinished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !isFinished else { return 0 }
        let output = buffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
        let limit = Int(min(UInt64(buffer.count), pump.expectedSize - pump.produced))
        try state.decode(&reader, dictionary: &dictionary, pendingString: &pendingString, output: output, limit: limit)
        pump.produced += UInt64(limit)
        return limit
    }

    private struct State {
        private var width = 9
        private var previous = -1
        private var next = 257
        private var highWater = 257
        private var remaining = 0

        private mutating func partialClear(_ table: UnsafeMutableBufferPointer<Entry>) {
            for code in 257..<highWater {
                let parent = Int(table[code].prefix)
                if parent >= 257 { table[parent].hasChild = true }
            }
            for code in 257..<highWater {
                if table[code].hasChild { table[code].hasChild = false }
                else { table[code] = Entry() }
            }
            next = 257
        }

        private mutating func stage(
            _ code: Int, undefined: Bool, table: UnsafeMutableBufferPointer<Entry>, pending: UnsafeMutableBufferPointer<UInt8>
        ) throws -> UInt8 {
            var current = undefined ? previous : code
            var start = pending.count - (undefined ? 1 : 0)
            while current >= 256 {
                let entry = table[current]
                guard entry.prefix >= 0, start > 1 else { throw KaitoError.malformed("ZIP shrink code chain") }
                start -= 1
                pending[start] = entry.suffix
                current = Int(entry.prefix)
            }
            let first = UInt8(current)
            start -= 1
            pending[start] = first
            if undefined { pending[pending.count - 1] = first }
            remaining = pending.count - start
            return first
        }

        @inline(__always)
        private mutating func insert(
            _ code: Int, undefined: Bool, first: UInt8, table: UnsafeMutableBufferPointer<Entry>
        ) throws {
            guard previous >= 0 else { return }
            while next < highWater && table[next].prefix >= 0 { next += 1 }
            guard !undefined || next == code else { throw KaitoError.malformed("ZIP shrink undefined code \(code)") }
            guard next < table.count else { return }
            let parent = table[previous]
            var entry = Entry(prefix: Int16(previous), suffix: first)
            if parent.length > 0 && parent.length < 8 {
                entry.length = parent.length + 1
                entry.word = parent.word | (UInt64(first) &<< (Int(parent.length) * 8))
            }
            table[next] = entry
            next += 1
            highWater = max(next, highWater)
        }

        mutating func decode(
            _ reader: inout ZipLegacyBitReader, dictionary: inout [Entry], pendingString: inout [UInt8],
            output: UnsafeMutablePointer<UInt8>, limit: Int
        ) throws {
            try dictionary.withUnsafeMutableBufferPointer { table in
                try pendingString.withUnsafeMutableBufferPointer { pending in
                    var written = 0
                    while written < limit {
                        if remaining > 0 {
                            let count = min(remaining, limit - written)
                            let source = pending.baseAddress! + (pending.count - remaining)
                            output.advanced(by: written).update(from: source, count: count)
                            written += count
                            remaining -= count
                            continue
                        }
                        let code = try reader.read(width)
                        if code == 256 {
                            let escape = try reader.read(width)
                            switch escape {
                            case 1:
                                guard width < ShrinkDecompressor.maximumBits else { throw KaitoError.malformed("ZIP shrink code size") }
                                width += 1
                            case 2:
                                partialClear(table)
                            default:
                                throw KaitoError.malformed("ZIP shrink escape \(escape)")
                            }
                            continue
                        }
                        let first: UInt8
                        let undefined = code >= 257 && table[code].prefix < 0
                        if code < 256 {
                            first = UInt8(code)
                            output[written] = first
                            written += 1
                        } else if table[code].length != 0, limit - written >= 8 {
                            let entry = table[code]
                            first = UInt8(truncatingIfNeeded: entry.word)
                            UnsafeMutableRawPointer(output + written).storeBytes(of: entry.word.littleEndian, as: UInt64.self)
                            written += Int(entry.length)
                        } else {
                            guard previous >= 0 else { throw KaitoError.malformed("ZIP shrink first code") }
                            first = try stage(code, undefined: undefined, table: table, pending: pending)
                        }
                        try insert(code, undefined: undefined, first: first, table: table)
                        previous = code
                    }
                }
            }
        }
    }
}

private enum ZipLegacyToken {
    case literal(UInt8)
    case match(distance: Int, length: Int)
}

private struct ZipLegacyWindow {
    private var history: [UInt8]
    private var position = 0
    private var copyRemaining = 0
    private var copyDistance = 0
    private var pump: OutputPump

    init(size: Int, expectedSize: UInt64) {
        history = [UInt8](repeating: 0, count: size)
        pump = OutputPump(expectedSize: expectedSize)
    }

    var isFinished: Bool { pump.isFinished }

    @inline(__always)
    mutating func read(
        into buffer: UnsafeMutableRawBufferPointer, reader: inout ZipLegacyBitReader,
        next: (inout ZipLegacyBitReader) throws -> ZipLegacyToken
    ) throws -> Int {
        guard !buffer.isEmpty, !isFinished else { return 0 }
        let output = buffer.baseAddress!.assumingMemoryBound(to: UInt8.self)
        let limit = Int(min(UInt64(buffer.count), pump.expectedSize - pump.produced))
        var remaining = copyRemaining
        var distance = copyDistance
        try history.withUnsafeMutableBufferPointer { storage in
            let window = storage.baseAddress!
            let mask = storage.count - 1
            var written = 0
            while written < limit {
                if remaining > 0 {
                    let count = min(remaining, limit - written)
                    copyLZMatchFillingBuffer(
                        window: window, windowMask: mask, windowPosition: position,
                        distance: distance, output: output, outputPosition: written,
                        count: count, outputLimit: limit, block: SIMD32<UInt8>.self
                    )
                    written += count
                    remaining -= count
                    continue
                }
                switch try next(&reader) {
                case .literal(let byte):
                    output[written] = byte
                    written += 1
                case .match(let offset, let length):
                    distance = offset
                    remaining = length
                }
            }
            pump.produced += UInt64(written)
            if !pump.isFinished {
                appendLZHistory(
                    window: window, windowMask: mask, windowPosition: &position, output: output, count: written
                )
            }
        }
        copyRemaining = remaining
        copyDistance = distance
        return limit
    }
}

// MARK: - Reduce (methods 2-5)

/// §5.2: follower set による確率的復号と、DLE（144）による RLE の 2 段。
/// 失敗は latch しない。`read(into:)` が throw した後の状態は未規定なので、instance を破棄する。
final class ReduceDecompressor: Decompressor {
    private var reader: ZipLegacyBitReader
    private var window: ZipLegacyWindow
    private let lengthBits: Int
    private var sets: FollowerSets?
    private var lastByte = 0

    init(source: any ByteSource, offset: UInt64, compressedSize: UInt64, expectedSize: UInt64, factor: Int) throws {
        guard (1...4).contains(factor) else { throw KaitoError.unsupportedMethod("ZIP reduce factor \(factor)") }
        reader = try ZipLegacyBitReader(source: source, offset: offset, compressedSize: compressedSize)
        window = ZipLegacyWindow(size: 4_096, expectedSize: expectedSize)
        lengthBits = 8 - factor
    }

    var isFinished: Bool { window.isFinished }

    private struct FollowerSets {
        private struct FollowerInfo {
            let count: UInt8
            let bits: UInt8
        }

        private let metadata: [FollowerInfo]
        private let followers: [UInt8]

        /// §5.2.2〜5.2.3: S(255) から S(0) の順に、6 bit の N(j) と N(j) 個の 8 bit。
        init(_ reader: inout ZipLegacyBitReader) throws {
            var followers = [UInt8](repeating: 0, count: 256 * 32)
            var metadata = [FollowerInfo](repeating: FollowerInfo(count: 0, bits: 0), count: 256)
            for context in stride(from: 255, through: 0, by: -1) {
                let count = try reader.read(6)
                guard count <= 32 else { throw KaitoError.malformed("ZIP reduce follower set size") }
                for index in 0..<count { followers[context * 32 + index] = UInt8(try reader.read(8)) }
                // B(N) = N − 1 を表す最小 bit 数。N = 1 のときは 0 bit ではなく 1 bit（deark の黒箱で確定、検証記録参照）。
                let width = count <= 2 ? 1 : Int.bitWidth - (count - 1).leadingZeroBitCount
                metadata[context] = FollowerInfo(count: UInt8(count), bits: UInt8(width))
            }
            self.followers = followers
            self.metadata = metadata
        }

        /// §5.2.4 の 1 byte。
        @inline(__always)
        func read(_ reader: inout ZipLegacyBitReader, previous: inout Int) throws -> Int {
            let info = metadata[previous]
            let count = Int(info.count)
            let value: Int
            if count == 0 {
                value = try reader.read(8)
            } else {
                let prefix = try reader.peek(9)
                if prefix & 1 != 0 {
                    try reader.consume(9)
                    value = prefix >> 1
                } else {
                    let width = Int(info.bits)
                    try reader.consume(width + 1)
                    let index = (prefix >> 1) & ((1 &<< width) &- 1)
                    guard index < count else { throw KaitoError.malformed("ZIP reduce follower index") }
                    value = Int(followers[previous * 32 + index])
                }
            }
            previous = value
            return value
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !isFinished else { return 0 }
        let table: FollowerSets
        if let sets {
            table = sets
        } else {
            table = try FollowerSets(&reader)
            sets = table
        }
        var previous = lastByte
        let mask = (1 << lengthBits) - 1
        let count = try window.read(into: buffer, reader: &reader) { input in
            let byte = try table.read(&input, previous: &previous)
            if byte != 144 { return .literal(UInt8(byte)) }
            let code = try table.read(&input, previous: &previous)
            if code == 0 { return .literal(144) }
            var length = code & mask
            if length == mask { length += try table.read(&input, previous: &previous) }
            let low = try table.read(&input, previous: &previous)
            return .match(distance: (code >> lengthBits) * 256 + low + 1, length: length + 3)
        }
        lastByte = previous
        return count
    }
}

// MARK: - Implode (method 6)

/// §5.3.7〜5.3.8 の Shannon-Fano 木。bit 長の並びから code を作り、LSB 先頭で照合する。
private struct ImplodeTree {
    private static let width = 10
    private static let secondary: UInt16 = 0x8000
    private let lookup: [UInt16]
    private let mask: Int
    private let maximumLength: Int

    init(_ reader: inout ZipLegacyBitReader, symbolCount: Int) throws {
        let byteCount = try reader.read(8) + 1
        var lengths: [Int] = []
        lengths.reserveCapacity(symbolCount)
        for _ in 0..<byteCount {
            let pair = try reader.read(8)
            let count = (pair >> 4) + 1
            let length = (pair & 0x0F) + 1
            for _ in 0..<count { lengths.append(length) }
        }
        guard lengths.count == symbolCount else { throw KaitoError.malformed("ZIP implode tree size \(lengths.count)") }
        maximumLength = lengths.max() ?? 1
        let size = 1 << min(maximumLength, Self.width)
        mask = size - 1
        var table = [UInt16](repeating: 0, count: size)
        var code = 0
        for length in stride(from: maximumLength, through: 1, by: -1) {
            let step = 1 << length
            for symbol in lengths.indices.reversed() where lengths[symbol] == length {
                guard code <= 0xFFFF else { throw KaitoError.malformed("ZIP implode tree overflow") }
                var reversed = ((code & 0x5555) << 1) | ((code >> 1) & 0x5555)
                reversed = ((reversed & 0x3333) << 2) | ((reversed >> 2) & 0x3333)
                reversed = ((reversed & 0x0F0F) << 4) | ((reversed >> 4) & 0x0F0F)
                reversed = ((reversed & 255) << 8) | (reversed >> 8)
                code += 1 << (16 - length)
                let entry = UInt16(length << 8 | symbol)
                if length <= Self.width {
                    for index in stride(from: reversed & (step - 1), to: size, by: step) { table[index] = entry }
                } else {
                    let prefix = reversed & mask
                    let extra = 1 << (maximumLength - Self.width)
                    if table[prefix] == 0 {
                        table[prefix] = UInt16(table.count) | Self.secondary
                        table.append(contentsOf: repeatElement(0, count: extra))
                    }
                    let offset = Int(table[prefix] & ~Self.secondary)
                    let first = (reversed & (step - 1)) >> Self.width
                    for index in stride(from: first, to: extra, by: step >> Self.width) { table[offset + index] = entry }
                }
            }
        }
        lookup = table
    }

    @inline(__always)
    func decode(_ reader: inout ZipLegacyBitReader) throws -> Int {
        let prefix = try reader.peek(maximumLength)
        var entry = lookup[prefix & mask]
        if entry & Self.secondary != 0 {
            entry = lookup[Int(entry & ~Self.secondary) + (prefix >> Self.width)]
        }
        guard entry != 0 else {
            try reader.consume(maximumLength)
            throw KaitoError.malformed("ZIP implode code")
        }
        try reader.consume(Int(entry >> 8))
        return Int(entry & 255)
    }
}

/// §5.3: 2 本または 3 本の Shannon-Fano 木と 4 KiB / 8 KiB の窓による LZ77。
/// 失敗は latch しない。`read(into:)` が throw した後の状態は未規定なので、instance を破棄する。
final class ImplodeDecompressor: Decompressor {
    private var reader: ZipLegacyBitReader
    private var window: ZipLegacyWindow
    private let bigWindow: Bool
    private let literalTree: ImplodeTree?
    private let lengthTree: ImplodeTree
    private let distanceTree: ImplodeTree
    private let minimumMatch: Int

    init(source: any ByteSource, offset: UInt64, compressedSize: UInt64, expectedSize: UInt64, flags: UInt16) throws {
        var reader = try ZipLegacyBitReader(source: source, offset: offset, compressedSize: compressedSize)
        bigWindow = flags & 0x0002 != 0
        let threeTrees = flags & 0x0004 != 0
        literalTree = threeTrees ? try ImplodeTree(&reader, symbolCount: 256) : nil
        lengthTree = try ImplodeTree(&reader, symbolCount: 64)
        distanceTree = try ImplodeTree(&reader, symbolCount: 64)
        minimumMatch = threeTrees ? 3 : 2
        window = ZipLegacyWindow(size: bigWindow ? 8_192 : 4_096, expectedSize: expectedSize)
        self.reader = reader
    }

    var isFinished: Bool { window.isFinished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let width = bigWindow ? 7 : 6
        return try window.read(into: buffer, reader: &reader) { input in
            if try input.readBit() != 0 {
                let literal = try literalTree.map { try $0.decode(&input) } ?? input.read(8)
                return .literal(UInt8(literal))
            }
            let low = try input.read(width)
            let distance = try distanceTree.decode(&input) << width | low
            var length = try lengthTree.decode(&input) + minimumMatch
            if length == 63 + minimumMatch { length += try input.read(8) }
            return .match(distance: distance + 1, length: length)
        }
    }
}
