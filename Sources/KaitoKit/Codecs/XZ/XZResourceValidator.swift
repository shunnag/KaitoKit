import Foundation

/// Checks every dictionary before Apple Compression can allocate it. The
/// framework has no memory-limit option. Walking LZMA2 chunk envelopes (not
/// decompressing payloads) also covers later blocks and concatenated streams;
/// trusting only the first block or a claimed Index offset would miss them.
/// Format input: https://tukaani.org/xz/xz-file-format.txt and LZMA2's public
/// control-byte layout. 各 decoder が出力と block check を検証する。
enum XZResourceValidator {
    @discardableResult
    static func validate(source: any ByteSource, dictionaryLimit: UInt64,
                         recorder: CompressedTarMapRecorder? = nil) throws -> XZStreamLayout {
        guard source.length >= 24, source.length % 4 == 0 else { throw KaitoError.truncated }
        var reader = try ByteReader(source: source, bufferCapacity: 1_024)
        var streams: [XZStreamLayout.Stream] = []
        repeat {
            let streamStart = reader.offset
            let header = try readBytes(&reader, count: 12)
            guard header.starts(with: XZStreamLayout.signature),
                  header[6] == 0, header[7] & 0xf0 == 0,
                  checksum(header, 6..<8) == LittleEndian.uint32(header, at: 8) else {
                throw KaitoError.malformed("invalid XZ stream header")
            }
            let check = header[7] & 0x0f
            let checkSize: UInt64 = check == 0 ? 0 : UInt64(1) << ((Int(check) - 1) / 3 + 2)
            recorder?.beginXZ(at: streamStart, flags: UInt16(header[6]) | UInt16(header[7]) << 8, checkSize: checkSize)
            var layoutBlocks: [XZStreamLayout.Block] = []
            var indexStart: UInt64
            while true {
                let blockStart = reader.offset
                let encodedSize = try reader.readUInt8()
                if encodedSize == 0 { indexStart = blockStart; break }
                let headerSize = (Int(encodedSize) + 1) * 4
                var blockHeader = [UInt8](repeating: 0, count: headerSize)
                blockHeader[0] = encodedSize
                try blockHeader.withUnsafeMutableBytes { try reader.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[1...])) }
                let declared = try validateBlockHeader(blockHeader, dictionaryLimit: dictionaryLimit)
                let payloadStart = reader.offset
                let outputSize = try skipLZMA2Payload(&reader)
                let compressedSize = reader.offset - payloadStart
                if let size = declared.compressed, size != compressedSize {
                    throw KaitoError.malformed("XZ compressed block size mismatch")
                }
                if let size = declared.uncompressed, size != outputSize {
                    throw KaitoError.malformed("XZ uncompressed block size mismatch")
                }
                try zeros(&reader, count: (4 - compressedSize % 4) % 4)
                try reader.seek(to: Checked.add(reader.offset, checkSize))
                let unpaddedSize = try Checked.add(Checked.add(UInt64(headerSize), compressedSize), checkSize)
                recorder?.appendXZ(compressedRange: blockStart..<reader.offset, headerSize: UInt64(headerSize),
                                   payloadSize: compressedSize, unpaddedSize: unpaddedSize,
                                   outputSize: outputSize)
                layoutBlocks.append(.init(compressedRange: blockStart..<reader.offset, headerSize: UInt64(headerSize),
                                          payloadSize: compressedSize, unpaddedSize: unpaddedSize,
                                          outputSize: outputSize, dictionarySize: declared.dictionary,
                                          dictionaryProperty: declared.dictionaryProperty,
                                          filterCount: declared.filterCount,
                                          usesRISCVFilter: declared.usesRISCVFilter))
            }
            let records = try variableInteger { try reader.readUInt8() }
            guard records == UInt64(layoutBlocks.count) else { throw KaitoError.malformed("XZ Index block count mismatch") }
            // 切断と不正な整数を先に報告するため、不一致は全 record を読んでから投げる。
            var sizesMatch = true
            for block in layoutBlocks {
                let unpaddedSize = try variableInteger { try reader.readUInt8() }
                let outputSize = try variableInteger { try reader.readUInt8() }
                if unpaddedSize != block.unpaddedSize || outputSize != block.outputSize { sizesMatch = false }
            }
            guard sizesMatch else { throw KaitoError.malformed("XZ Index block sizes mismatch") }
            try zeros(&reader, count: (4 - (reader.offset - indexStart) % 4) % 4)
            // The native decoder validates Index CRC and payload checksums.
            _ = try reader.readUInt32LE()
            let indexSize = reader.offset - indexStart
            let footerStart = reader.offset
            let footer = try readBytes(&reader, count: 12)
            guard footer[10] == 0x59, footer[11] == 0x5a,
                  footer[8] == header[6], footer[9] == header[7],
                  (UInt64(LittleEndian.uint32(footer, at: 4)) + 1) * 4 == indexSize,
                  checksum(footer, 4..<10) == LittleEndian.uint32(footer, at: 0) else {
                throw KaitoError.malformed("invalid XZ stream footer")
            }
            let footerEnd = reader.offset
            recorder?.endXZ(index: indexStart..<footerStart, footer: footerStart..<footerEnd)
            while reader.remaining > 0 {
                let offset = reader.offset
                if try reader.readUInt32LE() != 0 {
                    try reader.seek(to: offset)
                    break
                }
                recorder?.disable(.xzStreamPadding)
            }
            streams.append(.init(headerRange: streamStart..<(try Checked.add(streamStart, 12)),
                                 flags: UInt16(header[6]) | UInt16(header[7]) << 8, checkSize: checkSize,
                                 blocks: layoutBlocks, indexRange: indexStart..<footerStart,
                                 footerRange: footerStart..<footerEnd, paddingRange: footerEnd..<reader.offset))
        } while reader.remaining > 0
        return XZStreamLayout(streams: streams)
    }

    /// CRC を除いた block header を先頭から読む。範囲の外は読まずに truncated を投げる。
    private struct BlockHeaderCursor {
        let bytes: [UInt8]
        let end: Int
        private(set) var offset: Int

        init(_ bytes: [UInt8], fields: Range<Int>) {
            self.bytes = bytes
            offset = fields.lowerBound
            end = fields.upperBound
        }

        mutating func readUInt8() throws -> UInt8 {
            guard offset < end else { throw KaitoError.truncated }
            defer { offset += 1 }
            return bytes[offset]
        }

        mutating func skip(_ count: Int) { offset += count }
    }

    private static func validateBlockHeader(_ header: [UInt8], dictionaryLimit: UInt64) throws
        -> (compressed: UInt64?, uncompressed: UInt64?, dictionary: UInt64, dictionaryProperty: UInt8,
            filterCount: Int, usesRISCVFilter: Bool) {
        let end = header.count - 4
        guard checksum(header, 0..<end) == LittleEndian.uint32(header, at: end) else {
            throw KaitoError.malformed("XZ block header checksum mismatch")
        }
        var cursor = BlockHeaderCursor(header, fields: 1..<end)
        let flags = try cursor.readUInt8()
        guard flags & 0x3c == 0 else { throw KaitoError.malformed("invalid XZ block flags") }
        let compressed = flags & 0x40 == 0 ? nil : try variableInteger { try cursor.readUInt8() }
        let uncompressed = flags & 0x80 == 0 ? nil : try variableInteger { try cursor.readUInt8() }
        let count = Int(flags & 3) + 1
        var dictionary: UInt64 = 0
        var dictionaryProperty: UInt8 = 0
        var usesRISCVFilter = false
        for index in 0..<count {
            let id = try variableInteger { try cursor.readUInt8() }
            let propertiesSize = try variableInteger { try cursor.readUInt8() }
            guard propertiesSize <= UInt64(end - cursor.offset) else { throw KaitoError.truncated }
            if index == count - 1 {
                guard id == 0x21, propertiesSize == 1 else {
                    throw KaitoError.unsupportedMethod("XZ final filter \(id)")
                }
                dictionaryProperty = try cursor.readUInt8()
                dictionary = try LZMA2Decoder.dictionarySize(for: dictionaryProperty)
                try Checked.size(dictionary, limit: dictionaryLimit)
            } else {
                if id == 0x0B {
                    guard propertiesSize == 0 else {
                        throw KaitoError.malformed("XZ RISC-V filter has properties")
                    }
                    usesRISCVFilter = true
                }
                // 他の未知 filter の判定は native decoder に任せる。
                guard id != 0x21, id < (UInt64(1) << 62) else {
                    throw KaitoError.malformed("invalid XZ filter chain")
                }
                cursor.skip(Int(propertiesSize))
            }
        }
        guard header[cursor.offset..<end].allSatisfy({ $0 == 0 }) else { throw KaitoError.malformed("invalid XZ padding") }
        return (compressed, uncompressed, dictionary, dictionaryProperty, count, usesRISCVFilter)
    }

    /// Reads only chunk controls and sizes. No archive-sized allocation is made.
    private static func skipLZMA2Payload(_ reader: inout ByteReader) throws -> UInt64 {
        var output: UInt64 = 0
        while true {
            let control = try reader.readUInt8()
            if control == 0 { return output }
            let packed: UInt64
            let unpacked: UInt64
            if control < 0x80 {
                guard control == 1 || control == 2 else { throw KaitoError.malformed("invalid LZMA2 chunk") }
                packed = UInt64(try reader.readUInt16BE()) + 1
                unpacked = packed
            } else {
                unpacked = (UInt64(control & 0x1f) << 16) + UInt64(try reader.readUInt16BE()) + 1
                packed = UInt64(try reader.readUInt16BE()) + 1
                if control >= 0xc0 { _ = try reader.readUInt8() }
            }
            output = try Checked.add(output, unpacked)
            try reader.seek(to: Checked.add(reader.offset, packed))
        }
    }

    private static func variableInteger(_ next: () throws -> UInt8) throws -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<9 {
            let byte = try next()
            guard index == 0 || byte != 0 else { throw KaitoError.malformed("noncanonical XZ integer") }
            value |= UInt64(byte & 0x7f) << (7 * index)
            if byte & 0x80 == 0 { return value }
        }
        throw KaitoError.malformed("XZ integer exceeds 63 bits")
    }

    private static func zeros(_ reader: inout ByteReader, count: UInt64) throws {
        for _ in 0..<count {
            guard try reader.readUInt8() == 0 else { throw KaitoError.malformed("invalid XZ padding") }
        }
    }

    private static func readBytes(_ reader: inout ByteReader, count: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: count)
        try bytes.withUnsafeMutableBytes { try reader.read(into: $0) }
        return bytes
    }

    private static func checksum(_ bytes: [UInt8], _ range: Range<Int>) -> UInt32 {
        var crc = CRC32()
        bytes.withUnsafeBytes { crc.update(UnsafeRawBufferPointer(rebasing: $0[range])) }
        return crc.value
    }
}
