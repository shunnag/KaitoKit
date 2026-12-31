import Foundation

struct HeaderReadPlanner {
    enum Mode { case fixed(Int), adaptive }
    enum SpacingEstimate { case median, maximum }
    private let mode: Mode
    private let minimumWindowSize: Int
    private let spacingEstimate: SpacingEstimate
    private let maximumCoalescingSpacing: UInt64
    private var spacings: [UInt64] = []
    private var hasMiss = false
    private var observedBlocks = 0

    init(_ mode: Mode, minimumWindowSize: Int = 16 << 10, spacingEstimate: SpacingEstimate = .median,
         maximumCoalescingSpacing: UInt64 = 64 << 10) {
        self.mode = mode
        self.minimumWindowSize = minimumWindowSize
        self.spacingEstimate = spacingEstimate
        self.maximumCoalescingSpacing = maximumCoalescingSpacing
    }

    mutating func noteBlock(offset: UInt64, nextOffset: UInt64) {
        guard nextOffset >= offset else { return }
        if spacingEstimate == .maximum, observedBlocks < 8 { observedBlocks += 1 }
        spacings.append(nextOffset - offset)
        if spacings.count > 4 { spacings.removeFirst() }
    }

    mutating func windowSize(offset: UInt64, request: Int, length: UInt64) -> Int {
        guard offset < length, request > 0 else { return 0 }
        let maximum = 1 << 20
        var size = minimumWindowSize
        switch mode {
        case .fixed(let fixed): size = fixed
        case .adaptive:
            if !hasMiss { size = length <= UInt64(maximum) ? maximum : minimumWindowSize }
            else if !spacings.isEmpty {
                let spacing: UInt64?
                switch spacingEstimate {
                case .median:
                    let sorted = spacings.sorted()
                    let middle = sorted.count / 2
                    spacing = sorted.count % 2 == 0
                        ? sorted[middle - 1] + (sorted[middle] - sorted[middle - 1]) / 2
                        : sorted[middle]
                case .maximum:
                    // tar は大きな本体の前に小さな PAX / AppleDouble の record を置くことがある。
                    // 先頭の directory や PAX の並びを密な file 列と見誤らないよう 8 header を
                    // 観測してから広げ、以後は直近 4 間隔に大きな飛びが一つでもあれば広げない。
                    spacing = observedBlocks == 8 ? spacings.max() : nil
                }
                // 1 要求は約 9 ms + bytes/(30〜60 MB/s)。間隔 270〜540 KiB 未満なら
                // ストリームが有利で、64 KiB は遅い Wi-Fi にも 4〜8 倍の余裕を持つ。
                // 直近 4 個の中央値なら JPEG 列中の大きな TIFF 1 枚で揺れない。
                // 実測では 6 MB/395 件が 3.9→1.08 秒、110 MB/124 件は窓拡大で
                // 2.13→2.64 秒・転送量 4→36 MB となったため疎な列は小窓を保つ。
                if let spacing, spacing <= maximumCoalescingSpacing {
                    size = Int(max(256 << 10, min(UInt64(maximum / 64), spacing) * 64))
                }
            }
        }
        hasMiss = true
        return Int(min(length - offset, UInt64(max(request, min(maximum, size)))))
    }
}

// 解析中の窓と seed だけを保持する。可変領域へのアクセスは lock で直列化する。
final class HeaderWindowByteSource: ByteSource, @unchecked Sendable {
    @TaskLocal static var testingDidCreate: (@Sendable (HeaderWindowByteSource) -> Void)?
    private struct Region {
        let offset: UInt64
        let bytes: [UInt8]
        func contains(_ position: UInt64) -> Bool {
            position >= offset && position - offset < UInt64(bytes.count)
        }
    }
    private let base: any ByteSource
    private let lock = NSLock()
    private let maximumReadSize: Int
    private var planner: HeaderReadPlanner
    private var window = Region(offset: 0, bytes: [])
    private var seeds: [Region] = []
    /// 先読みが失敗した範囲の終わり。ここより前から始まる読み出しは、求められた byte だけを読む。
    private var speculationResumes: UInt64 = 0
    let length: UInt64

    init(base: any ByteSource, planner: HeaderReadPlanner, maximumReadSize: Int = Int.max) {
        self.maximumReadSize = max(1, maximumReadSize)
        self.base = base
        self.length = base.length
        self.planner = planner
        Self.testingDidCreate?(self)
    }

    func seed(offset: UInt64, bytes: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        guard offset < length else { return }
        seeds.append(Region(offset: offset, bytes: Array(bytes.prefix(Int(min(UInt64(bytes.count), length - offset))))))
        if seeds.count > 2 { seeds.removeFirst() }
    }

    func noteBlock(offset: UInt64, nextOffset: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        planner.noteBlock(offset: offset, nextOffset: nextOffset)
    }

    func read(into buffer: UnsafeMutableRawBufferPointer, at offset: UInt64) throws -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty, offset < length else { return 0 }
        let region: Region
        if let seed = seeds.last(where: { $0.contains(offset) }) { region = seed }
        else {
            if !window.contains(offset) {
                let requested = Int(min(UInt64(buffer.count), length - offset))
                var count = requested
                if offset >= speculationResumes {
                    let planned = planner.windowSize(offset: offset, request: buffer.count, length: length)
                    // 呼出側の小さな metadata 予算では、投機的な窓自体もその予算に収める。
                    count = min(planned, max(buffer.count, maximumReadSize))
                }
                window = try fill(at: offset, count: count, requested: requested)
            }
            region = window
        }
        let start = Int(offset - region.offset)
        let count = min(buffer.count, region.bytes.count - start)
        if count > 0 { region.bytes.withUnsafeBytes { buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[start..<start + count])) } }
        return count
    }

    /// `offset` から `count` byte を読んで窓にする。
    ///
    /// 求められたのは先頭の `requested` byte だけである。先読みの失敗は誰も求めていない byte の失敗なので報告せず、
    /// 読めた分が求めを覆えばそれを窓に、覆わなければ求められた分だけを読み直してその結果に従う。
    /// 同じ範囲を header ごとに先読みし直さないよう、失敗した読み出しの終わりを覚える。取消しはそのまま伝える。
    private func fill(at offset: UInt64, count: Int, requested: Int) throws -> Region {
        var speculationFailed = false
        let bytes = try [UInt8](unsafeUninitializedCapacity: count) { storage, initialized in
            while initialized < count {
                // 大きな明示要求でも、base への各要求は呼出側の上限を守る。
                let request = min(count - initialized, maximumReadSize)
                let target = UnsafeMutableRawBufferPointer(rebasing: UnsafeMutableRawBufferPointer(storage)[initialized..<initialized + request])
                do {
                    let actual = try base.read(into: target, at: offset + UInt64(initialized))
                    guard actual >= 0, actual <= request else { throw KaitoError.truncated }
                    if actual == 0 { break }
                    initialized += actual
                } catch {
                    guard count > requested, !(error is CancellationError) else { throw error }
                    speculationResumes = offset + UInt64(initialized + request)
                    speculationFailed = true
                    break
                }
            }
        }
        if speculationFailed, bytes.count < requested { return try fill(at: offset, count: requested, requested: requested) }
        return Region(offset: offset, bytes: bytes)
    }
}
