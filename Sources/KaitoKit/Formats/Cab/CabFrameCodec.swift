// Microsoft [MS-CAB]、RFC 1951、zlib manual と利用者提供の実測 byte 表に基づくクリーンルーム実装。
// Quantum のフレーム復号と出典は QuantumDecoder.swift / NOTICE を参照。
import Foundation
private import zlib

/// CFDATA 一個の展開。block をまたぐ履歴は codec が持つので、`isRandomAccess` でない方式には folder の先頭から順に全部を渡す。
protocol CabFrameCodec: AnyObject {
    /// 前の block を展開しなくても、途中の block から始められる。
    var isRandomAccess: Bool { get }
    /// 本文を読む前に、宣言だけで拒む block を調べる。
    func validate(_ block: CabDataBlock) throws
    /// `input` を展開し、`output` の先頭から `size` byte に置く。どちらも次の block で使い回すので、中身と大きさは変えてよい。
    func decode(_ input: inout [UInt8], size: Int, into output: inout [UInt8]) throws
}

extension CabFrameCodec {
    var isRandomAccess: Bool { false }
    func validate(_ block: CabDataBlock) throws {}
}

/// 保存方式。辞書がない。
final class CabStoredCodec: CabFrameCodec {
    var isRandomAccess: Bool { true }

    func decode(_ input: inout [UInt8], size: Int, into output: inout [UInt8]) throws {
        guard input.count == size else { throw KaitoError.malformed("cab stored block size") }
        swap(&input, &output)
    }
}

final class CabQuantumCodec: CabFrameCodec {
    /// CFDATA 1 個の展開後の上限。
    private static let maximumFrameSize = 32 * 1_024
    private let decoder: QuantumDecoder

    init(windowBits: Int) throws { decoder = try QuantumDecoder(windowBits: windowBits) }

    func decode(_ input: inout [UInt8], size: Int, into output: inout [UInt8]) throws {
        if output.isEmpty { output = [UInt8](repeating: 0, count: Self.maximumFrameSize) }
        try decoder.decode(input, size: size, into: &output)
    }
}

final class CabLZXCodec: CabFrameCodec {
    private let decoder: LZXDecoder

    init(windowBits: Int, outputSize: UInt64, dictionarySizeLimit: UInt64, folderContinues: Bool) throws {
        decoder = try LZXDecoder(windowBits: windowBits, outputSize: outputSize,
            dictionarySizeLimit: dictionarySizeLimit, folderContinues: folderContinues)
    }

    func validate(_ block: CabDataBlock) throws {
        guard block.uncompressedSize > 0 else { throw KaitoError.malformed("cab LZX empty or split frame") }
    }

    func decode(_ input: inout [UInt8], size: Int, into output: inout [UInt8]) throws {
        output = try decoder.decodeFrame(input: input, outputSize: size)
    }
}

final class CabMSZIPCodec: CabFrameCodec {
    /// DEFLATE の参照窓（32 KiB）。MSZIP の CFDATA 1 個の展開後上限も同じ大きさ。
    private static let historyWindowSize = 32 * 1_024
    /// MSZIP の各 CFDATA が DEFLATE 本体の前に置く signature "CK"。
    private static let blockSignature: [UInt8] = [0x43, 0x4b]

    private var history: [UInt8] = []
    private var stream = z_stream()
    private var streamWasInitialized = false

    init() { history.reserveCapacity(Self.historyWindowSize) }

    deinit {
        if streamWasInitialized { _ = inflateEnd(&stream) }
    }

    func decode(_ input: inout [UInt8], size: Int, into output: inout [UInt8]) throws {
        // 宣言超過を検出する余分な 1 byte を足す（inflateBlock の avail_out）。
        if output.isEmpty { output = [UInt8](repeating: 0, count: Self.historyWindowSize + 1) }
        try inflateBlock(input, size: size, into: &output)
        // 短いブロックだけ以前の履歴を残す。32 KiB の出力なら連結用の複製は不要。
        if size >= Self.historyWindowSize {
            history.removeAll(keepingCapacity: true)
            history.append(contentsOf: output[(size - Self.historyWindowSize)..<size])
        } else {
            let excess = max(0, history.count + size - Self.historyWindowSize)
            if excess > 0 { history.removeFirst(excess) }
            history.append(contentsOf: output[..<size])
        }
    }

    private func inflateBlock(_ input: [UInt8], size: Int, into output: inout [UInt8]) throws {
        guard input.starts(with: Self.blockSignature) else { throw KaitoError.malformed("cab MSZIP signature") }
        if streamWasInitialized {
            guard inflateReset(&stream) == Z_OK else { throw KaitoError.malformed("cab MSZIP reset") }
        } else {
            let status = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
            guard status == Z_OK else { throw KaitoError.malformed("cab MSZIP initialization") }
            streamWasInitialized = true
        }
        // zlib の reset は辞書も捨てるため、CFDATA 境界をまたぐ MSZIP の参照履歴を毎回戻す。
        if !history.isEmpty {
            let status = history.withUnsafeBufferPointer { bytes in
                inflateSetDictionary(&stream, bytes.baseAddress, uInt(bytes.count))
            }
            guard status == Z_OK else { throw KaitoError.malformed("cab MSZIP dictionary") }
        }
        // 余分な 1 byte で宣言超過を検出し、出力がぴったりでも終端 marker を読む余地を残す。
        let inputCount = input.count
        let status = input.withUnsafeBytes { inputBytes in
            output.withUnsafeMutableBytes { outputBytes in
                stream.next_in = UnsafeMutablePointer(mutating: inputBytes.baseAddress!.assumingMemoryBound(to: Bytef.self).advanced(by: 2))
                stream.avail_in = uInt(inputCount - 2)
                stream.next_out = outputBytes.baseAddress!.assumingMemoryBound(to: Bytef.self)
                stream.avail_out = uInt(size + 1)
                defer { stream.next_in = nil; stream.next_out = nil }
                return inflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END, stream.total_out == size, stream.avail_in == 0 else {
            throw KaitoError.malformed("cab MSZIP block stream")
        }
    }
}
