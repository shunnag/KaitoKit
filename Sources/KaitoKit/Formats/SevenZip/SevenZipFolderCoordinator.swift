import Foundation

// 一つの folder の decoder を、同じ folder の substream の間で共有する。前方の substream へは
// 読み捨てて進み、後方へは LZMA2 の辞書 reset 点か folder の先頭から作り直す。folder の CRC は
// 展開結果を最後まで読んだ時点で確かめる。

enum BackwardRestartKind: Equatable { case fullIndex, observed, scanned, head }

final class SevenZipFolderCoordinator {
    private(set) var lastBackwardRestart: BackwardRestartKind?
    private let factory: SevenZipFolderDecoderFactory
    private let verifiesFolderCRC: Bool
    private var decoder: (any Decompressor)? {
        didSet { if decoder == nil { discardBuffer = [] } }
    }
    /// 読み捨ての出力先。最初の読み捨てで確保し、decoder を手放すまで使い回す。
    private var discardBuffer: [UInt8] = []
    private var position: UInt64 = 0
    private var generation: UInt64 = 0
    private var checksum = CRC32()
    private var completionVerified = false
    private var checksumCoversWholeFolder = true
    private var independentlySkippedPrefix = false

    private var history: SolidOutputHistory?

    func invalidateHistory() {
        guard history != nil else { return }
        generation &+= 1
        history = nil
    }

    init(factory: SevenZipFolderDecoderFactory, history: SolidOutputHistory? = nil) {
        self.history = history
        self.factory = factory
        verifiesFolderCRC = factory.folder.digest.value != nil
    }

    var hasRetainedDecoderState: Bool { decoder != nil }

    func stream(offset: UInt64, length: UInt64, seekingToIndependentEntry: Bool = false) throws -> any Decompressor {
        let end = try Checked.add(offset, length)
        guard end <= factory.finalSize else {
            throw KaitoError.malformed("7z substream exceeds its folder")
        }
        if let history, history.contains(offset..<end), end < factory.finalSize || completionVerified {
            generation = try Checked.add(generation, 1)
            let expected = generation
            return history.stream(offset..<end) { try self.checkGeneration(expected) }
        }
        // 次の順方向要求まで走査を遅らせ、初回ページの応答時間を保つ。
        // 成功時は既存の並列経路で先頭から CRC と filter state を作り直す。
        if independentlySkippedPrefix && !seekingToIndependentEntry {
            try restart()
        }
        let firstIndependentJump = generation == 0 && seekingToIndependentEntry && offset > 0
            && factory.canSeekToIndependentEntry
        let prepared: Bool
        // An adjacent preview can continue its live serial decoder without any SMB
        // header requests. Probe on the next page or immediately on an actual jump.
        let adjacentSecondPreview = seekingToIndependentEntry && generation == 1 && offset == position
        let forwardStream = generation > 0 && position > 0 && offset >= position && decoder != nil
        if firstIndependentJump || (forwardStream && !adjacentSecondPreview) {
            prepared = try factory.prepareDeferredParallelDecode()
        } else {
            prepared = false
        }
        if seekingToIndependentEntry, !verifiesFolderCRC, offset > position,
           let resume = try factory.independentForwardRestart(after: position, atOrBefore: offset) {
            independentlySkippedPrefix = true
            decoder = resume.decoder
            position = resume.offset
            checksum = CRC32()
            checksumCoversWholeFolder = false
            completionVerified = false
        } else if prepared {
            try restart()
        }
        generation = try Checked.add(generation, 1)
        if decoder == nil {
            if completionVerified, offset < position {
                try restartForBackwardSeek(target: offset)
            } else if !completionVerified {
                try restart()
            }
        } else if offset < position {
            try restartForBackwardSeek(target: offset)
        }
        if position < offset {
            try discard(until: offset)
        }
        if length == 0, end == factory.finalSize {
            // 末尾の空 substream は EntryStream から read が呼ばれないため、
            // ここで folder の終端と CRC を確定する。
            try verifyCompletion()
        }
        return SevenZipFolderRangeDecompressor(
            coordinator: self,
            generation: generation,
            length: length,
            endsFolder: end == factory.finalSize
        )
    }

    fileprivate func read(
        generation expectedGeneration: UInt64,
        remaining: inout UInt64,
        endsFolder: Bool,
        into buffer: UnsafeMutableRawBufferPointer
    ) throws -> Int {
        try checkGeneration(expectedGeneration)
        guard remaining > 0, !buffer.isEmpty else {
            if remaining == 0, endsFolder { try verifyCompletion() }
            return 0
        }
        let requested = try Checked.toInt(min(UInt64(buffer.count), remaining))
        guard let decoder else { throw KaitoError.malformed("7z folder decoder is unavailable") }
        do {
            let destination = UnsafeMutableRawBufferPointer(rebasing: buffer[..<requested])
            let actual = try decoder.read(into: destination)
            guard actual > 0, actual <= requested else { throw KaitoError.truncated }
            history?.append(UnsafeRawBufferPointer(rebasing: destination[..<actual]), at: position)
            position = try Checked.add(position, UInt64(actual))
            remaining = try Checked.sub(remaining, UInt64(actual))
            if verifiesFolderCRC {
                checksum.update(UnsafeRawBufferPointer(rebasing: destination[..<actual]))
            }
            if remaining == 0, endsFolder { try verifyCompletion() }
            return actual
        } catch {
            history?.reset()
            self.decoder = nil
            throw factory.translateEncryptedError(error)
        }
    }

    private func checkGeneration(_ expected: UInt64) throws {
        guard expected == generation else {
            throw KaitoError.malformed("a newer 7z folder stream invalidated this stream")
        }
    }

    private func restart() throws {
        do {
            decoder = try factory.makeDecoder()
            position = 0
            checksum = CRC32()
            completionVerified = false
            checksumCoversWholeFolder = true
            independentlySkippedPrefix = false
        } catch {
            history?.reset()
            self.decoder = nil
            throw factory.translateEncryptedError(error)
        }
    }

    private func restartForBackwardSeek(target: UInt64) throws {
        do {
            lastBackwardRestart = .head
            if factory.folder.digest.value == nil,
               let point = try factory.backwardRestartPoint(atOrBefore: target),
               point.uncompressedOffset > 0,
               let restarted = try factory.makeDecoder(restartingAt: point) {
                lastBackwardRestart = factory.lastBackwardRestartKind
                decoder = restarted
                position = point.uncompressedOffset
                checksum = CRC32()
                completionVerified = false
                checksumCoversWholeFolder = false
                return
            }
            try restart()
        } catch {
            history?.reset()
            self.decoder = nil
            throw factory.translateEncryptedError(error)
        }
    }

    private func discard(until target: UInt64) throws {
        guard target <= factory.finalSize else {
            throw KaitoError.malformed("7z folder seek exceeds output")
        }
        if position < target, discardBuffer.isEmpty {
            discardBuffer = [UInt8](repeating: 0, count: 256 * 1_024)
        }
        while position < target {
            let requested = try Checked.toInt(min(UInt64(discardBuffer.count), target - position))
            guard let decoder else { throw KaitoError.malformed("7z folder decoder is unavailable") }
            do {
                let actual = try discardBuffer.withUnsafeMutableBytes { bytes in
                    try decoder.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[..<requested]))
                }
                guard actual > 0, actual <= requested else { throw KaitoError.truncated }
                if verifiesFolderCRC {
                    discardBuffer.withUnsafeBytes { bytes in
                        checksum.update(UnsafeRawBufferPointer(rebasing: bytes[..<actual]))
                    }
                }
                if let history {
                    discardBuffer.withUnsafeBytes { bytes in
                        history.append(UnsafeRawBufferPointer(rebasing: bytes[..<actual]), at: position)
                    }
                }
                position = try Checked.add(position, UInt64(actual))
            } catch {
                history?.reset()
                self.decoder = nil
                throw factory.translateEncryptedError(error)
            }
        }
    }

    private func verifyCompletion() throws {
        guard !completionVerified else { return }
        // 完了でも失敗でも decoder を手放す。次の要求は途中まで読んだ入力を再利用せず、
        // factory から作り直す。
        defer { self.decoder = nil }
        guard position == factory.finalSize,
              let decoder else {
            throw KaitoError.malformed("7z folder ended at the wrong size")
        }
        do {
            if !decoder.isFinished {
                var extra: UInt8 = 0
                let actual = try withUnsafeMutableBytes(of: &extra) {
                    try decoder.read(into: $0)
                }
                guard actual == 0, decoder.isFinished else {
                    throw KaitoError.malformed("7z folder output exceeds its declared size")
                }
            }
            if checksumCoversWholeFolder,
               let expected = factory.folder.digest.value,
               checksum.value != expected {
                throw KaitoError.checksumMismatch(entry: -1)
            }
            completionVerified = true
        } catch {
            history?.reset()
            self.decoder = nil
            throw factory.translateEncryptedError(error)
        }
    }
}

private final class SevenZipFolderRangeDecompressor: Decompressor {
    private let coordinator: SevenZipFolderCoordinator
    private let generation: UInt64
    private let endsFolder: Bool
    private var remaining: UInt64

    init(
        coordinator: SevenZipFolderCoordinator,
        generation: UInt64,
        length: UInt64,
        endsFolder: Bool
    ) {
        self.coordinator = coordinator
        self.generation = generation
        self.remaining = length
        self.endsFolder = endsFolder
    }

    var isFinished: Bool { remaining == 0 }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        try coordinator.read(
            generation: generation,
            remaining: &remaining,
            endsFolder: endsFolder,
            into: buffer
        )
    }
}
