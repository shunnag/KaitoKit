import Foundation

// Implementation input: the public UNIX compress file description and the
// original LZW paper's dictionary rules. Codes are stored least-significant
// bit first in width-sized groups of at most eight codes.

/// A streaming decoder for UNIX compress (`.Z`) data.
final class LZWDecoder: Decompressor {
    private static let clearCode = 256

    private struct CodeReader {
        let source: any ByteSource
        let endOffset: UInt64
        var sourceOffset: UInt64
        var width: Int = 9
        var block: [UInt8] = []
        var groupEnd = 0
        var bitOffset = 0

        mutating func setWidth(_ newWidth: Int) throws {
            guard (9...16).contains(newWidth) else {
                throw KaitoError.malformed("invalid UNIX compress code width")
            }
            width = newWidth
            bitOffset = groupEnd * 8
        }

        private mutating func advanceGroup() throws -> Bool {
            guard sourceOffset < endOffset else { return false }
            let remaining = try Checked.toInt(try Checked.sub(endOffset, sourceOffset))
            let count = min(width, remaining)
            if block.count - groupEnd < count {
                let capacity = source is FileByteSource || source is DataByteSource ? 64 * 1024 : count
                block = try readByteRange(source: source, offset: sourceOffset, count: min(remaining, capacity))
                groupEnd = 0
            }
            bitOffset = groupEnd * 8
            groupEnd += count
            sourceOffset = try Checked.add(sourceOffset, UInt64(count))
            return count * 8 >= width
        }

        mutating func nextCode() throws -> Int? {
            if bitOffset + width > groupEnd * 8 {
                guard try advanceGroup() else { return nil }
            }
            let index = bitOffset >> 3
            let shift = bitOffset & 7
            var bits = Int(block[index]) | (Int(block[index + 1]) << 8)
            if shift + width > 16 { bits |= Int(block[index + 2]) << 16 }
            bitOffset += width
            return (bits >> shift) & ((1 << width) - 1)
        }
    }

    private struct Phrase {
        let prefix: UInt16
        let length: UInt16
        let first: UInt8
        let last: UInt8
    }

    private let maximumBits: Int
    private let maximumCodeCount: Int
    private let blockMode: Bool
    private let firstDictionaryCode: Int
    private var codeReader: CodeReader
    private var phrases: [Phrase]
    private var nextDictionaryCode: Int
    private var previousCode: Int?
    private var pending: [UInt8] = []
    private var pendingOffset = 0
    private var finished = false

    init(source: any ByteSource, offset: UInt64 = 0, compressedSize: UInt64? = nil) throws {
        let size: UInt64
        if let compressedSize {
            size = compressedSize
        } else {
            size = try Checked.sub(source.length, offset)
        }
        let end = try Checked.add(offset, size)
        guard end <= source.length else { throw KaitoError.truncated }
        guard size >= 3 else { throw KaitoError.truncated }
        let header = try readByteRange(source: source, offset: offset, count: 3)
        guard header[0] == 0x1f, header[1] == 0x9d else {
            throw KaitoError.unsupportedFormat
        }
        let flags = header[2]
        guard flags & 0x60 == 0 else {
            throw KaitoError.malformed("UNIX compress header uses reserved flags")
        }

        // Validate maxbits before using it in a shift or allocation.
        let maximumBits = Int(flags & 0x1f)
        guard (9...16).contains(maximumBits) else {
            throw KaitoError.malformed("UNIX compress maxbits is outside 9...16")
        }
        let maximumCodeCount = 1 << maximumBits
        let blockMode = flags & 0x80 != 0
        let firstDictionaryCode = blockMode ? Self.clearCode + 1 : Self.clearCode

        self.maximumBits = maximumBits
        self.maximumCodeCount = maximumCodeCount
        self.blockMode = blockMode
        self.firstDictionaryCode = firstDictionaryCode
        self.codeReader = CodeReader(
            source: source,
            endOffset: end,
            sourceOffset: try Checked.add(offset, 3)
        )
        self.phrases = Array(repeating: Phrase(prefix: 0, length: 0, first: 0, last: 0), count: maximumCodeCount)
        self.nextDictionaryCode = firstDictionaryCode
    }

    var isFinished: Bool { finished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        guard !buffer.isEmpty, !finished else { return 0 }
        var produced = 0
        if pendingOffset < pending.count {
            produced = min(buffer.count, pending.count - pendingOffset)
            pending.withUnsafeBytes { bytes in
                buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[pendingOffset..<(pendingOffset + produced)]))
            }
            pendingOffset += produced
            if produced == buffer.count { return produced }
        }

        var reader = codeReader
        var previous = previousCode
        var next = nextDictionaryCode
        defer {
            codeReader = reader
            previousCode = previous
            nextDictionaryCode = next
        }
        try phrases.withUnsafeMutableBufferPointer { table in
            while produced < buffer.count {
                if reader.width < maximumBits, next == 1 << reader.width {
                    try reader.setWidth(reader.width + 1)
                }
                guard let code = try reader.nextCode() else {
                    finished = true
                    break
                }
                if blockMode, code == Self.clearCode {
                    try reader.setWidth(9)
                    next = firstDictionaryCode
                    previous = nil
                    continue
                }
                guard code < 256 || previous != nil else {
                    throw KaitoError.malformed("UNIX compress stream does not start with a literal")
                }
                guard code <= next, code < maximumCodeCount else {
                    throw KaitoError.malformed("UNIX compress dictionary code is not defined")
                }
                let extendsPrevious = code == next
                if let prefix = previous, next < maximumCodeCount {
                    let length = prefix < 256 ? 1 : table[prefix].length
                    let first = prefix < 256 ? UInt8(prefix) : table[prefix].first
                    let last = code == next ? first : (code < 256 ? UInt8(code) : table[code].first)
                    table[next] = Phrase(prefix: UInt16(prefix), length: length + 1, first: first, last: last)
                    next += 1
                }
                previous = code
                if code < 256 {
                    buffer[produced] = UInt8(code)
                    produced += 1
                    continue
                }
                let length = Int(table[code].length)
                if length <= buffer.count - produced {
                    if extendsPrevious, produced >= length - 1 {
                        let start = produced - (length - 1)
                        UnsafeMutableRawBufferPointer(rebasing: buffer[produced...]).copyMemory(
                            from: UnsafeRawBufferPointer(rebasing: buffer[start..<produced]))
                        buffer[produced + length - 1] = table[code].last
                    } else {
                        Self.expand(code, table: table, into: buffer, end: produced + length)
                    }
                    produced += length
                } else {
                    if pending.count < length {
                        pending = [UInt8](repeating: 0, count: max(length, min(pending.count * 2, maximumCodeCount)))
                    }
                    pending.withUnsafeMutableBytes { bytes in
                        Self.expand(code, table: table, into: bytes, end: bytes.count)
                        let start = bytes.count - length
                        pendingOffset = start + (buffer.count - produced)
                        UnsafeMutableRawBufferPointer(rebasing: buffer[produced...]).copyMemory(
                            from: UnsafeRawBufferPointer(rebasing: bytes[start..<pendingOffset]))
                    }
                    produced = buffer.count
                }
            }
        }
        return produced
    }

    private static func expand(_ code: Int, table: UnsafeMutableBufferPointer<Phrase>,
                               into output: UnsafeMutableRawBufferPointer, end: Int) {
        var cursor = code
        var position = end - 1
        while cursor >= 256 {
            let phrase = table[cursor]
            output[position] = phrase.last
            cursor = Int(phrase.prefix)
            position -= 1
        }
        output[position] = UInt8(cursor)
    }
}
