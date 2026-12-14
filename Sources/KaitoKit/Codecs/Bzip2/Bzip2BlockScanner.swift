import Foundation

/// 元の圧縮 byte を一度だけ読み、stream の範囲と bit 単位の block run を追跡する。
final class Bzip2BlockScanner {
    static let readSize = 1_048_576
    private static let overlap = Bzip2StreamLayout.headerLength - 1

    struct StreamEnd {
        let range: Range<UInt64>
        let level: UInt8
        let crc: UInt32
    }
    struct Run {
        let bytes: Data
        let streamStart: UInt64
        let end: StreamEnd?
    }
    enum Result {
        case run(Run)
        case fallback(UInt64)
        case end
    }
    private typealias Marker = Bzip2StreamLayout.Marker

    private let source: any ByteSource
    private let compressedLimit: Int
    private let recordsChecksum: Bool
    private let concatenatedStreams: Bool
    private let injectedCandidates: [UInt64]
    private let injectedBitCandidates: [UInt64]
    private var bytes: ArraySlice<UInt8> = []
    private var start: UInt64 = 0
    private var sourceOffset: UInt64 = 0
    private var searchedByte: UInt64 = 0
    private var markers: [Marker] = []
    private var markerIndex = 0
    private var pending: Marker?
    private var needsHeader = true
    private var streamStart: UInt64 = 0
    private var level: UInt8 = 0
    private var firstBit: UInt64 = 0
    private var combined: UInt32 = 0
    private var checksum = CRC32()
    private var finished = false

    init(source: any ByteSource, compressedLimit: Int, recordsChecksum: Bool,
         injectedCandidates: [UInt64], injectedBitCandidates: [UInt64], concatenatedStreams: Bool = true) throws {
        self.source = source; self.compressedLimit = compressedLimit
        self.recordsChecksum = recordsChecksum
        self.concatenatedStreams = concatenatedStreams
        let bitLength = try Checked.mul(source.length, Bzip2StreamLayout.bitsPerByte)
        self.injectedCandidates = injectedCandidates.filter { $0 > 0 && $0 < source.length }.sorted()
        self.injectedBitCandidates = injectedBitCandidates.filter { $0 > 0 && $0 < bitLength }.sorted()
    }

    func next() throws -> Result {
        if finished { return .end }
        if needsHeader {
            streamStart = start
            if start == source.length { return .end }
            guard try ensure(through: Checked.add(start, UInt64(Bzip2StreamLayout.headerLength))),
                  bytes.withUnsafeBytes({ Bzip2StreamLayout.isStreamStart($0, at: 0) }) else { return .fallback(streamStart) }
            level = bytes[bytes.startIndex + Bzip2StreamLayout.streamHeaderLength - 1] - Bzip2StreamLayout.levelDigitBase
            firstBit = try Checked.mul(Checked.add(start, UInt64(Bzip2StreamLayout.streamHeaderLength)), Bzip2StreamLayout.bitsPerByte)
            needsHeader = false
        }
        var blockCRC: UInt32?
        while true {
            try Task.checkCancellation()
            guard let marker = try nextMarker() else { return .fallback(streamStart) }
            if marker.bit < firstBit { continue }
            switch marker.kind {
            case .stream:
                return .fallback(streamStart)
            case .block:
                if let blockCRC {
                    pending = marker
                    return try run(endingAt: marker.bit, blockCRC: blockCRC)
                }
                guard marker.bit == firstBit, try ensureMarker(marker.bit) else { return .fallback(streamStart) }
                let crc = try markerCRC(marker.bit)
                blockCRC = crc
                combined = Bzip2StreamLayout.combinedCRC(combined, blockCRC: crc)
            case .end:
                guard (blockCRC != nil || marker.bit == firstBit),
                      try ensureMarker(marker.bit) else { return .fallback(streamStart) }
                let expected = try markerCRC(marker.bit)
                guard expected == combined else { return .fallback(streamStart) }
                let end = try byteEnd(Checked.add(marker.bit, Bzip2StreamLayout.trailerBitCount))
                // 末尾の余分な byte は、元の stream を直列で再生して同じエラーにする。
                if concatenatedStreams, end != source.length {
                    guard try ensure(through: Checked.add(end, UInt64(Bzip2StreamLayout.streamHeaderLength))),
                          bytes.withUnsafeBytes({ Bzip2StreamLayout.isStreamHeader($0, at: Int(end - start)) }) else {
                        return .fallback(streamStart)
                    }
                }
                return try run(endingAt: marker.bit, blockCRC: blockCRC ?? 0, streamEnd: end)
            }
        }
    }

    private func run(endingAt endBit: UInt64, blockCRC: UInt32, streamEnd: UInt64? = nil) throws -> Result {
        let bitCount = try Checked.sub(endBit, firstBit)
        let size = try Checked.add(byteEnd(bitCount), UInt64(Bzip2StreamLayout.framingByteCount))
        guard size <= UInt64(compressedLimit) else { return .fallback(streamStart) }
        let relative = try Checked.sub(firstBit, Checked.mul(start, Bzip2StreamLayout.bitsPerByte))
        let framed = bytes.withUnsafeBytes {
            Bzip2StreamLayout.reframe(stream: level, bits: $0, firstBit: relative, bitCount: bitCount, blockCRC: blockCRC)
        }
        let consumedEnd = streamEnd ?? endBit / Bzip2StreamLayout.bitsPerByte
        let consumed = try Checked.toInt(Checked.sub(consumedEnd, start))
        if recordsChecksum {
            bytes.withUnsafeBytes { checksum.update(UnsafeRawBufferPointer(rebasing: $0[..<consumed])) }
        }
        let end = streamEnd.map { StreamEnd(range: streamStart..<$0, level: level, crc: checksum.value) }
        let result = Result.run(Run(bytes: framed, streamStart: streamStart, end: end))
        bytes = bytes.dropFirst(consumed); start = consumedEnd; firstBit = endBit
        if streamEnd != nil {
            needsHeader = true; combined = 0; checksum = CRC32()
            finished = !concatenatedStreams
        }
        return result
    }

    private func markerCRC(_ bit: UInt64) throws -> UInt32 {
        let relative = try Checked.sub(Checked.add(bit, Bzip2StreamLayout.magicBitCount),
                                       Checked.mul(start, Bzip2StreamLayout.bitsPerByte))
        return bytes.withUnsafeBytes { Bzip2StreamLayout.crc(in: $0, atBit: relative) }
    }

    private func ensureMarker(_ bit: UInt64) throws -> Bool {
        try ensure(through: byteEnd(Checked.add(bit, Bzip2StreamLayout.trailerBitCount)))
    }

    private func byteEnd(_ bit: UInt64) throws -> UInt64 {
        try Checked.add(bit / Bzip2StreamLayout.bitsPerByte, bit % Bzip2StreamLayout.bitsPerByte == 0 ? 0 : 1)
    }

    private func ensure(through end: UInt64) throws -> Bool {
        guard end <= source.length else { return false }
        while sourceOffset < end {
            guard try refill() else { return false }
        }
        return true
    }

    private func nextMarker() throws -> Marker? {
        if let pending { self.pending = nil; return pending }
        while true {
            if markerIndex < markers.count {
                defer { markerIndex += 1 }
                return markers[markerIndex]
            }
            markers = []; markerIndex = 0
            let safeEnd = sourceOffset == source.length ? sourceOffset : max(start, sourceOffset > UInt64(Self.overlap) ? sourceOffset - UInt64(Self.overlap) : 0)
            if searchedByte < safeEnd {
                let lower = max(start, searchedByte)
                let baseBit = try Checked.mul(lower, Bzip2StreamLayout.bitsPerByte)
                let endBit = try Checked.mul(safeEnd, Bzip2StreamLayout.bitsPerByte)
                bytes.withUnsafeBytes { storage in
                    let window = UnsafeRawBufferPointer(rebasing: storage[Int(lower - start)...])
                    markers = Bzip2StreamLayout.markers(in: window, baseBit: baseBit).filter { $0.bit < endBit }
                }
                markers += injectedCandidates.filter { $0 >= lower && $0 < safeEnd }
                    .map { Marker(bit: $0 * Bzip2StreamLayout.bitsPerByte, kind: .stream) }
                markers += injectedBitCandidates.filter { $0 >= baseBit && $0 < endBit }
                    .map { Marker(bit: $0, kind: .block) }
                if !injectedCandidates.isEmpty || !injectedBitCandidates.isEmpty { markers.sort { $0.bit < $1.bit } }
                searchedByte = safeEnd
                continue
            }
            guard try refill() else { return nil }
        }
    }

    private func refill() throws -> Bool {
        try Task.checkCancellation()
        let requested = min(Self.readSize, compressedLimit + Bzip2StreamLayout.headerLength - bytes.count,
                            Int(min(UInt64(Int.max), source.length - sourceOffset)))
        guard requested > 0 else { return false }
        var buffer = [UInt8](repeating: 0, count: requested)
        let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0, at: sourceOffset) }
        guard count >= 0, count <= requested else { throw KaitoError.malformed("ByteSource returned an invalid byte count") }
        guard count > 0 else { throw KaitoError.truncated }
        if bytes.isEmpty {
            bytes = buffer.prefix(count)
        } else {
            if bytes.startIndex != 0 { bytes = Array(bytes)[...] }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        sourceOffset = try Checked.add(sourceOffset, UInt64(count))
        return true
    }
}
