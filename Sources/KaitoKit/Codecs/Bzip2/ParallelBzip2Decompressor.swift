private import CBzip2
import Foundation

/// stream 内の block run を上限付き worker で復号し、元の順に返す。
/// 元の stream の終端と CRC が確認できない場合は、その header から直列で再生する。
/// 検証済みの出力を再生時に読み捨てるため、返す byte 列に重複はない。
/// 失敗時には worker を放棄する。throw 後の instance は破棄する。
final class ParallelBzip2Decompressor: Decompressor {
    /// 一区間の圧縮 byte 数の上限。init の既定値でもある。
    private static let maximumIntervalSize = 8 * 1_048_576
    /// 一区間の展開 byte 数の上限。init の既定値でもある。
    private static let maximumIntervalOutputSize = 16 * 1_048_576
    /// 一回の `read(into:)` で返す byte 数の上限。
    private static let outputChunkSize = 256 * 1_024

    typealias Diagnostics = LeafDecodeDiagnostics

    private struct Decoded: Sendable {
        let chunks: [Data]
        let count: Int
        let reservation: HeldBytesReservation
    }
    private enum Outcome: Sendable {
        case decoded(Decoded)
        case invalid
    }
    /// queue の入力を結果公開前に解放する。可変値に触れるのは実行された leaf 一つだけ。
    private final class PendingInput: @unchecked Sendable {
        var bytes: Data
        var reservation: HeldBytesReservation?
        init(_ bytes: Data, diagnostics: Diagnostics?) {
            self.bytes = bytes
            reservation = HeldBytesReservation(bytes.count, diagnostics: diagnostics)
        }
        func release() { bytes = Data(); reservation = nil }
    }
    /// 一つの run を復号する葉。結果の受渡し・放棄・予算の保持は OrderedLeafResults が受け持つ。
    private struct Workers: Sendable {
        private let diagnostics: Diagnostics?
        private let outputLimit: Int
        private let leaves: OrderedLeafResults<Outcome>

        init(outputLimit: Int, diagnostics: Diagnostics?, reservation: ParallelDecodeMemoryReservation) {
            self.outputLimit = outputLimit; self.diagnostics = diagnostics
            leaves = OrderedLeafResults(diagnostics: diagnostics, reservation: reservation)
        }
        var isAbandoned: Bool { leaves.isAbandoned }
        func abandon() { leaves.abandon() }
        func submit(_ bytes: Data, id: Int) {
            let input = PendingInput(bytes, diagnostics: diagnostics)
            leaves.submit(id: id) { [self] in
                let outcome: Outcome = decode(input.bytes).map(Outcome.decoded) ?? .invalid
                input.release()
                return outcome
            }
        }
        /// 放棄は、取消しでなければ検証できない run と同じに扱い、呼出元が直列で再生する。
        func take(_ id: Int) throws -> Outcome {
            guard let outcome = try leaves.take(id) else {
                try Task.checkCancellation()
                return .invalid
            }
            return outcome
        }

        private func decode(_ bytes: Data) -> Decoded? {
            var stream = bz_stream()
            guard BZ2_bzDecompressInit(&stream, 0, 0) == BZ_OK else { return nil }
            defer { BZ2_bzDecompressEnd(&stream) }
            let reservation = HeldBytesReservation(outputLimit, diagnostics: diagnostics)
            var chunks: [Data] = []
            let produced: Int? = bytes.withUnsafeBytes { input in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: CChar.self).baseAddress)
                stream.avail_in = UInt32(input.count)
                defer { stream.next_in = nil }
                var total = 0
                while total < outputLimit {
                    if isAbandoned { return nil }
                    let capacity = min(ParallelBzip2Decompressor.outputChunkSize, outputLimit - total)
                    var chunk = Data(count: capacity)
                    let status = chunk.withUnsafeMutableBytes { destination -> Int32 in
                        stream.next_out = destination.bindMemory(to: CChar.self).baseAddress
                        defer { stream.next_out = nil }
                        stream.avail_out = UInt32(capacity)
                        repeat {
                            let inputBefore = stream.avail_in, outputBefore = stream.avail_out
                            let result = BZ2_bzDecompress(&stream)
                            if result != BZ_OK || stream.avail_out == 0 { return result }
                            if stream.avail_in == inputBefore && stream.avail_out == outputBefore { return BZ_DATA_ERROR }
                        } while true
                    }
                    guard status == BZ_OK || status == BZ_STREAM_END else { return nil }
                    total += capacity - Int(stream.avail_out)
                    chunks.append(chunk)
                    if status == BZ_STREAM_END { return stream.avail_in == 0 ? total : nil }
                }
                var probe: CChar = 0
                return withUnsafeMutablePointer(to: &probe) { pointer in
                    stream.next_out = pointer; stream.avail_out = 1
                    defer { stream.next_out = nil }
                    let status = BZ2_bzDecompress(&stream)
                    return status == BZ_STREAM_END && stream.avail_in == 0 && stream.avail_out == 1 ? total : nil
                }
            }
            guard let produced else { return nil }
            return Decoded(chunks: chunks, count: produced, reservation: reservation)
        }
    }

    private struct Job {
        let id: Int
        let streamStart: UInt64
        let end: Bzip2BlockScanner.StreamEnd?
    }

    private let source: any ByteSource
    private let concatenatedStreams: Bool
    private let recorder: CompressedTarMapRecorder?
    private let workerCount: Int
    private var workers: Workers?
    private let diagnostics: Diagnostics?
    private var scannerReservation: HeldBytesReservation?
    private var scanner: Bzip2BlockScanner?
    private var jobs: [Job] = []
    private var nextJob = 0
    private var scanningFinished = false
    private var fallbackOffset: UInt64?
    private var scanningError: (any Error)?
    private var terminalError: (any Error)?
    private var serial: Bzip2Decompressor?
    private var serialSkip: UInt64 = 0
    private var outputStreamStart: UInt64?
    private var streamOutput: UInt64 = 0
    private var current: Decoded?
    private var currentOffset = 0
    private var finished = false
    /// Output capacity per worker, bounded independently of the compressed scanner.
    let outputBufferLimit: Int

    /// - Parameters:
    ///   - limits: 並列復号の保持 byte 予算。
    ///   - workers: reader が open 時に解決した要求並列数。
    ///   - injectedCandidates: Test hook: 偽の stream 開始候補（絶対 byte offset）。
    ///   - injectedBitCandidates: Test hook: 偽の block 開始候補（絶対 bit offset）。
    ///   - diagnostics: Test hook: 観測値の記録先。本番の呼出元は渡さない。
    init(source: any ByteSource, limits: ReadLimits = ReadLimits(), recorder: CompressedTarMapRecorder? = nil,
         workers: Int = ReaderOptions.automaticDecodeThreads(),
         concatenatedStreams: Bool = true,
         maximumCompressedSize: Int = ParallelBzip2Decompressor.maximumIntervalSize,
         maximumOutputSize: Int = ParallelBzip2Decompressor.maximumIntervalOutputSize,
         injectedCandidates: [UInt64] = [], injectedBitCandidates: [UInt64] = [], diagnostics: Diagnostics? = nil) throws {
        self.source = source; self.recorder = recorder
        self.concatenatedStreams = concatenatedStreams
        let compressedLimit = max(Bzip2StreamLayout.headerLength, min(Self.maximumIntervalSize, maximumCompressedSize))
        let outputLimit = max(1, min(Self.maximumIntervalOutputSize, maximumOutputSize,
                                     Int(clamping: limits.maxEntrySize)))
        let scannerBytes = 4 * compressedLimit + Bzip2BlockScanner.readSize + Bzip2StreamLayout.headerLength
        let perJobBytes = compressedLimit + outputLimit
        let granted = limits.reserveParallelDecodeMemory()
        outputBufferLimit = outputLimit
        self.workerCount = max(1, min(max(1, workers), max(0, granted.amount - scannerBytes) / perJobBytes))
        self.diagnostics = diagnostics
        if workerCount < 2 { try fallBack(at: 0); return }
        // 前の区間を手放してから投入するので、同時に持つのは走査の領域と workerCount 個までの区間。残りはすぐ返す。
        let reservation = granted.shrunk(to: scannerBytes + workerCount * perJobBytes)
        self.workers = Workers(outputLimit: outputLimit, diagnostics: diagnostics, reservation: reservation)
        // 窓、再 framing の一時コピー、候補配列、読み込み領域を含む予約。
        self.scannerReservation = HeldBytesReservation(scannerBytes, diagnostics: diagnostics)
        self.scanner = try Bzip2BlockScanner(source: source, compressedLimit: compressedLimit,
                                            recordsChecksum: recorder != nil, injectedCandidates: injectedCandidates,
                                            injectedBitCandidates: injectedBitCandidates, concatenatedStreams: concatenatedStreams)
    }
    deinit { workers?.abandon() }
    var isFinished: Bool { serial?.isFinished ?? finished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        if let terminalError { throw terminalError }
        guard !buffer.isEmpty, !isFinished else { return 0 }
        do {
            while true {
                try Task.checkCancellation()
                if let serial {
                    try discardSerialPrefix(serial)
                    return try serial.read(into: buffer)
                }
                if let current, currentOffset < current.count {
                    let offset = currentOffset % Self.outputChunkSize
                    let count = min(buffer.count, Self.outputChunkSize - offset, current.count - currentOffset)
                    current.chunks[currentOffset / Self.outputChunkSize].withUnsafeBytes { bytes in
                        buffer.baseAddress!.copyMemory(from: bytes.baseAddress!.advanced(by: offset), byteCount: count)
                    }
                    currentOffset += count
                    streamOutput = try Checked.add(streamOutput, UInt64(count))
                    return count
                }
                current = nil; currentOffset = 0
                guard let workers else { return 0 }
                try fillJobs(using: workers)
                if jobs.isEmpty {
                    if let fallbackOffset { try fallBack(at: fallbackOffset); continue }
                    if let scanningError { throw scanningError }
                    scanner = nil; scannerReservation = nil
                    self.workers = nil; finished = true; return 0
                }
                let job = jobs.removeFirst()
                switch try workers.take(job.id) {
                case .decoded(let output):
                    diagnostics?.decodedRun()
                    if outputStreamStart != job.streamStart { outputStreamStart = job.streamStart; streamOutput = 0 }
                    if let end = job.end {
                        let total = try Checked.add(streamOutput, UInt64(output.count))
                        recorder?.appendBzip2(compressedRange: end.range, outputSize: total, level: end.level, crc: end.crc)
                    }
                    current = output
                case .invalid:
                    try fallBack(at: job.streamStart)
                }
            }
        } catch {
            terminalError = error
            current = nil; scanner = nil; scannerReservation = nil
            workers?.abandon(); workers = nil
            throw error
        }
    }

    private func fallBack(at offset: UInt64) throws {
        workers?.abandon(); workers = nil; diagnostics?.fallBack()
        jobs = []; scanner = nil; scannerReservation = nil; current = nil; scanningError = nil
        serialSkip = outputStreamStart == offset ? streamOutput : 0
        serial = try Bzip2Decompressor(source: source, offset: offset, compressedSize: Checked.sub(source.length, offset),
                                      concatenatedStreams: concatenatedStreams, recorder: recorder)
    }

    private func discardSerialPrefix(_ serial: Bzip2Decompressor) throws {
        guard serialSkip > 0 else { return }
        var buffer = [UInt8](repeating: 0, count: Self.outputChunkSize)
        while serialSkip > 0 {
            try Task.checkCancellation()
            let requested = Int(min(UInt64(buffer.count), serialSkip))
            let count = try buffer.withUnsafeMutableBytes {
                try serial.read(into: UnsafeMutableRawBufferPointer(rebasing: $0[..<requested]))
            }
            guard count > 0 else { throw KaitoError.truncated }
            serialSkip = try Checked.sub(serialSkip, UInt64(count))
        }
    }

    private func fillJobs(using workers: Workers) throws {
        // 消費済みの出力を解放してから、最大 W 区間までを投入する。
        while !scanningFinished, jobs.count < workerCount, let scanner {
            let next: Bzip2BlockScanner.Result
            do { next = try scanner.next() }
            catch is CancellationError { throw CancellationError() }
            catch {
                // 先読みの失敗より、先行する run の検証結果を先に受け取る。
                scanningError = error; scanningFinished = true
                return
            }
            switch next {
            case .run(let run):
                let job = Job(id: nextJob, streamStart: run.streamStart, end: run.end)
                nextJob += 1; jobs.append(job); workers.submit(run.bytes, id: job.id)
            case .fallback(let offset):
                fallbackOffset = offset; scanningFinished = true
            case .end: scanningFinished = true
            }
        }
    }
}
