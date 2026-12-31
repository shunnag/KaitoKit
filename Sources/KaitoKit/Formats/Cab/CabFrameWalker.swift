/// CAB folder の CFDATA 列を先頭から順に読み、`codec` で展開する。本文の読み込み、checksum、読み飛ばし、出力の写しと buffer はここが持ち、
/// 方式ごとの違いは `CabFrameCodec` が持つ。`CabReader` の solid coordinator が folder ごとに保持する。
/// CAB のチェックサムはエントリーと交差する CFDATA だけで検査する。先行フレームは履歴の復元に使う。
final class CabFrameWalker {
    private let source: any ByteSource
    private let blocks: [CabDataBlock]
    private let codec: any CabFrameCodec
    private var blockIndex = 0
    /// `output` を作った block。
    private var loadedBlock: Int?
    private var input: [UInt8] = []
    private var output: [UInt8] = []
    private var outputOffset = 0, outputEnd = 0
    private(set) var position: UInt64 = 0

    init(source: any ByteSource, blocks: [CabDataBlock], codec: any CabFrameCodec) {
        self.source = source; self.blocks = blocks; self.codec = codec
        input.reserveCapacity(Int(UInt16.max))
    }

    func skip(to offset: UInt64, entryIndex: Int) throws {
        guard offset >= position else { throw KaitoError.malformed("cab folder decoder cannot rewind") }
        if codec.isRandomAccess, offset > position {
            // 辞書のない方式は二分探索で飛ばし、定容量・多数ファイルの実測で見えた再走査を避ける。
            var lower = 0, upper = blocks.count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                let end = try Checked.add(blocks[middle].folderOffset, UInt64(blocks[middle].uncompressedSize))
                if end <= offset { lower = middle + 1 } else { upper = middle }
            }
            if loadedBlock == lower {
                outputOffset = try Checked.toInt(Checked.sub(offset, blocks[lower].folderOffset))
                position = offset
                return
            }
            blockIndex = lower; loadedBlock = nil
            outputOffset = 0; outputEnd = 0
            position = lower < blocks.count ? blocks[lower].folderOffset : offset
        }
        while position < offset {
            if outputOffset == outputEnd {
                guard blockIndex < blocks.count else { throw KaitoError.truncated }
                let block = blocks[blockIndex]
                let end = try Checked.add(block.folderOffset, UInt64(block.uncompressedSize))
                // ここで検査しない block は、この loop が最後まで読み飛ばす。
                try loadBlock(entryIndex: end > offset ? entryIndex : nil)
            }
            let count = try Checked.toInt(min(try Checked.sub(offset, position), UInt64(outputEnd - outputOffset)))
            outputOffset += count
            position = try Checked.add(position, UInt64(count))
        }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, entryIndex: Int) throws -> Int {
        guard !buffer.isEmpty else { return 0 }
        while outputOffset == outputEnd { try loadBlock(entryIndex: entryIndex) }
        let count = min(buffer.count, outputEnd - outputOffset)
        output.withUnsafeBytes { bytes in
            buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[outputOffset..<(outputOffset + count)]))
        }
        outputOffset += count
        position = try Checked.add(position, UInt64(count))
        return count
    }

    /// 次の block を読んで展開する。`entryIndex` は、block と交差するエントリー。履歴のためだけに読む block では nil。
    private func loadBlock(entryIndex: Int?) throws {
        guard blockIndex < blocks.count else { throw KaitoError.truncated }
        let block = blocks[blockIndex]
        try codec.validate(block)
        try readInput(block)
        loadedBlock = nil
        // 空の出力範囲もファイルの半開区間と交差しない。
        if let entryIndex, block.uncompressedSize > 0, block.checksum != 0, block.computedChecksum(input) != block.checksum {
            throw KaitoError.checksumMismatch(entry: entryIndex)
        }
        try codec.decode(&input, size: Int(block.uncompressedSize), into: &output)
        loadedBlock = blockIndex
        outputOffset = 0; outputEnd = Int(block.uncompressedSize)
        blockIndex += 1
    }

    private func readInput(_ block: CabDataBlock) throws {
        let count = Int(block.compressedSize)
        guard try Checked.add(block.dataOffset, UInt64(count)) <= source.length else { throw KaitoError.truncated }
        input.removeAll(keepingCapacity: true)
        input.append(contentsOf: repeatElement(0, count: count))
        var filled = 0
        while filled < count {
            let offset = try Checked.add(block.dataOffset, UInt64(filled))
            let actual = try input.withUnsafeMutableBytes { bytes in
                try source.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[filled..<count]), at: offset)
            }
            guard actual > 0, actual <= count - filled else { throw KaitoError.truncated }
            filled += actual
        }
    }
}
