import Foundation

// 参照仕様: LZMA SDK の Methods.txt と各 ISA の公開命令形式。
// x86 は呼出し境界をまたぐ候補を 5-byte lookback state で追跡する。
// SPARC / IA-64 は Documentation/verification/2026-09-09-branch-filter-derivation.md、
// RISC-V は Documentation/verification/2026-11-02-sevenzip-riscv.md の導出に従う。

/// 7z の単一入力 branch-conversion filter。
enum SevenZipBranchFilter: Sendable, Equatable {
    case x86
    case arm
    case armThumb
    case arm64
    case powerPC
    case sparc
    case ia64
    case riscv
}

/// 7z branch filter を固定長の出力ストリームとして逆変換する。
/// 失敗は latch しない。`read(into:)` が throw した後の状態は未規定なので、instance を破棄する。
final class BCJFilterDecompressor: Decompressor {
    private var stream: SevenZipFilterBuffer
    private let filter: SevenZipBranchFilter
    private let startOffset: UInt32
    private var x86State: UInt32 = 0

    /// Creates a bounded branch-filter decoder.
    init(
        input: any Decompressor,
        filter: SevenZipBranchFilter,
        startOffset: UInt64 = 0,
        expectedSize: UInt64
    ) throws {
        guard startOffset <= UInt64(UInt32.max) else {
            throw KaitoError.malformed("BCJ start offset exceeds 32 bits")
        }
        switch filter {
        case .arm, .arm64, .powerPC, .sparc:
            guard startOffset.isMultiple(of: 4) else {
                throw KaitoError.malformed("BCJ start offset is not 4-byte aligned")
            }
        case .armThumb:
            guard startOffset.isMultiple(of: 2) else {
                throw KaitoError.malformed("ARMT start offset is not 2-byte aligned")
            }
        case .riscv:
            guard startOffset.isMultiple(of: 2) else {
                throw KaitoError.malformed("RISC-V start offset is not 2-byte aligned")
            }
        case .ia64:
            guard startOffset.isMultiple(of: 16) else {
                throw KaitoError.malformed("IA64 start offset is not 16-byte aligned")
            }
        case .x86:
            break
        }

        self.filter = filter
        self.startOffset = UInt32(startOffset)
        stream = SevenZipFilterBuffer(input: input, expectedSize: expectedSize, label: "BCJ")
    }

    var isFinished: Bool { stream.isFinished }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        try stream.read(into: buffer) { bytes, position in
            let virtualOffset = startOffset &+ UInt32(truncatingIfNeeded: position)
            switch filter {
            case .x86: return Self.decodeX86(bytes, instructionPointer: virtualOffset, state: &x86State)
            case .arm: return Self.decodeARM(bytes, instructionPointer: virtualOffset)
            case .armThumb: return Self.decodeARMThumb(bytes, instructionPointer: virtualOffset)
            case .arm64: return Self.decodeARM64(bytes, instructionPointer: virtualOffset)
            case .powerPC: return Self.decodePowerPC(bytes, instructionPointer: virtualOffset)
            case .sparc: return Self.decodeSPARC(bytes, instructionPointer: virtualOffset)
            case .ia64: return Self.decodeIA64(bytes, instructionPointer: virtualOffset)
            case .riscv: return Self.decodeRISCV(bytes, instructionPointer: virtualOffset)
            }
        }
    }

    // x86 converter の state は直前 4 byte にある E8/E9 候補の mask。
    // 配列添字は limit=count-4 と各 mask table によって事前に限定される。
    private static func decodeX86(
        _ bytes: UnsafeMutableRawBufferPointer,
        instructionPointer: UInt32,
        state: inout UInt32
    ) -> Int {
        guard bytes.count >= 5 else { return 0 }

        let allowed = [true, true, true, false, true, false, false, false]
        let bitNumbers = [0, 1, 2, 2, 3, 3, 3, 3]
        let limit = bytes.count - 4
        let base = instructionPointer &+ 5
        var position = 0
        var previousPosition = -1
        var previousMask = Int(state & 7)

        while true {
            while position < limit, (bytes[position] & 0xFE) != 0xE8 {
                position += 1
                while position <= limit - 16 {
                    let group = bytes.loadUnaligned(fromByteOffset: position, as: SIMD16<UInt8>.self)
                    if ((group ^ 0xE8) & 0xFE).min() == 0 { break }
                    position += 16
                }
            }
            guard position < limit else { break }

            let distance = position - previousPosition
            if distance > 3 {
                previousMask = 0
            } else {
                previousMask = (previousMask << (distance - 1)) & 7
                if previousMask != 0 {
                    let testIndex = position + 4 - bitNumbers[previousMask]
                    if !allowed[previousMask] || isX86SignByte(bytes[testIndex]) {
                        previousPosition = position
                        previousMask = ((previousMask << 1) | 1) & 7
                        position += 1
                        continue
                    }
                }
            }

            previousPosition = position
            if isX86SignByte(bytes[position + 4]) {
                var source = readUInt32LE(bytes, at: position + 1)
                var destination: UInt32
                while true {
                    destination = source &- (base &+ UInt32(position))
                    guard previousMask != 0 else { break }

                    let shift = bitNumbers[previousMask] * 8
                    let signByte = UInt8(truncatingIfNeeded: destination >> (24 - shift))
                    guard isX86SignByte(signByte) else { break }
                    // previousMask != 0 なので shift は 8, 16, 24 のいずれか。
                    source = destination ^ ((UInt32(1) << (32 - shift)) &- 1)
                }
                // 変位は 25 bit の符号付き値として保存されている。減算後の上位 byte は
                // bit 24 の符号で 0x00 / 0xFF に正規化する。ip との加算で 2^24 を
                // またいだ変位は、これを省くと上位 byte が 0xFE / 0x01 のまま残る
                // (SevenZipBranchLargePayloadTests が固定する)。
                destination = normalizeX86Displacement(destination)
                writeUInt32LE(destination, into: bytes, at: position + 1)
                position += 5
            } else {
                previousMask = ((previousMask << 1) | 1) & 7
                position += 1
            }
        }

        let trailingDistance = position - previousPosition
        state = trailingDistance > 3
            ? 0
            : UInt32((previousMask << (trailingDistance - 1)) & 7)
        return position
    }

    private static func decodeARM(
        _ bytes: UnsafeMutableRawBufferPointer,
        instructionPointer: UInt32
    ) -> Int {
        let count = bytes.count - (bytes.count % 4)
        var index = 0
        while index < count {
            if index <= count - 16 {
                let words = bytes.loadUnaligned(fromByteOffset: index, as: SIMD4<UInt32>.self)
                if !any((words & 0xFF00_0000) .== 0xEB00_0000) {
                    index += 16
                    continue
                }
            }
            if bytes[index + 3] == 0xEB {
                let instruction = readUInt32LE(bytes, at: index)
                let encoded = (instruction & 0x00FF_FFFF) << 2
                let decoded = encoded &- (instructionPointer &+ UInt32(index) &+ 8)
                let immediate = (decoded >> 2) & 0x00FF_FFFF
                writeUInt32LE(0xEB00_0000 | immediate, into: bytes, at: index)
            }
            index += 4
        }
        return count
    }

    private static func decodeARMThumb(
        _ bytes: UnsafeMutableRawBufferPointer,
        instructionPointer: UInt32
    ) -> Int {
        var index = 0
        while index + 4 <= bytes.count {
            if index <= bytes.count - 18 {
                let words = bytes.loadUnaligned(fromByteOffset: index, as: SIMD8<UInt16>.self)
                if ((words ^ 0xF000) & 0xF800).min() != 0 {
                    index += 16
                    continue
                }
            }
            if (bytes[index + 1] & 0xF8) == 0xF0,
               (bytes[index + 3] & 0xF8) == 0xF8 {
                var encoded = UInt32(bytes[index + 1] & 7) << 19
                encoded |= UInt32(bytes[index]) << 11
                encoded |= UInt32(bytes[index + 3] & 7) << 8
                encoded |= UInt32(bytes[index + 2])
                encoded <<= 1

                let decoded = encoded &- (instructionPointer &+ UInt32(index) &+ 4)
                let immediate = decoded >> 1
                bytes[index] = UInt8(truncatingIfNeeded: immediate >> 11)
                bytes[index + 1] = 0xF0 | UInt8(truncatingIfNeeded: immediate >> 19) & 7
                bytes[index + 2] = UInt8(truncatingIfNeeded: immediate)
                bytes[index + 3] = 0xF8 | UInt8(truncatingIfNeeded: immediate >> 8) & 7
                index += 4
            } else {
                index += 2
            }
        }
        return index
    }

    private static func decodeARM64(
        _ bytes: UnsafeMutableRawBufferPointer,
        instructionPointer: UInt32
    ) -> Int {
        let count = bytes.count - (bytes.count % 4)
        var index = 0
        while index < count {
            if index <= count - 16 {
                let words = bytes.loadUnaligned(fromByteOffset: index, as: SIMD4<UInt32>.self)
                if !any(((words & 0xFC00_0000) .== 0x9400_0000) .| ((words & 0x9F00_0000) .== 0x9000_0000)) {
                    index += 16
                    continue
                }
            }
            var instruction = readUInt32LE(bytes, at: index)
            let pc = instructionPointer &+ UInt32(index)

            if (instruction & 0xFC00_0000) == 0x9400_0000 {
                let encoded = instruction & 0x03FF_FFFF
                let decoded = encoded &- (pc >> 2)
                instruction = 0x9400_0000 | (decoded & 0x03FF_FFFF)
                writeUInt32LE(instruction, into: bytes, at: index)
            } else if (instruction & 0x9F00_0000) == 0x9000_0000 {
                let encoded = ((instruction >> 29) & 3)
                    | (((instruction >> 5) & 0x7_FFFF) << 2)
                // 7z は ADRP の 21-bit page delta が ±2^17 pages の範囲だけを
                // 変換する。これを外すとデータ領域の偶然の opcode を破壊する。
                guard encoded < 0x2_0000 || encoded >= 0x1E_0000 else {
                    index += 4
                    continue
                }
                // page delta は 18 bit の符号付き値として扱われ、21 bit の immhi:immlo には
                // bit 17 を符号拡張した形で書き戻す。pc の減算で ±2^17 をまたいだ値も
                // 同じ規則で折り返す (SevenZipBranchLargePayloadTests が固定する)。
                var decoded = (encoded &- (pc >> 12)) & 0x3_FFFF
                if decoded & 0x2_0000 != 0 {
                    decoded |= 0x1C_0000
                }
                instruction &= ~UInt32(0x60FF_FFE0)
                instruction |= (decoded & 3) << 29
                instruction |= ((decoded >> 2) & 0x7_FFFF) << 5
                writeUInt32LE(instruction, into: bytes, at: index)
            }
            index += 4
        }
        return count
    }

    private static func decodePowerPC(
        _ bytes: UnsafeMutableRawBufferPointer,
        instructionPointer: UInt32
    ) -> Int {
        let count = bytes.count - (bytes.count % 4)
        var index = 0
        while index < count {
            if index <= count - 16 {
                let words = bytes.loadUnaligned(fromByteOffset: index, as: SIMD4<UInt32>.self)
                if !any((words & 0x0300_00FC) .== 0x0100_0048) {
                    index += 16
                    continue
                }
            }
            let instruction = readUInt32BE(bytes, at: index)
            if (instruction & 0xFC00_0003) == 0x4800_0001 {
                let encoded = instruction & 0x03FF_FFFC
                let decoded = encoded &- (instructionPointer &+ UInt32(index))
                let replacement = 0x4800_0001 | (decoded & 0x03FF_FFFC)
                writeUInt32BE(replacement, into: bytes, at: index)
            }
            index += 4
        }
        return count
    }

    private static func decodeSPARC(
        _ bytes: UnsafeMutableRawBufferPointer,
        instructionPointer: UInt32
    ) -> Int {
        let count = bytes.count - (bytes.count % 4)
        var index = 0
        while index < count {
            if index <= count - 16 {
                let words = bytes.loadUnaligned(fromByteOffset: index, as: SIMD4<UInt32>.self)
                let prefix = words & 0xC0FF
                if !any((prefix .== 0x40) .| (prefix .== 0xC07F)) {
                    index += 16
                    continue
                }
            }
            if (bytes[index] == 0x40 && (bytes[index + 1] & 0xC0) == 0)
                || (bytes[index] == 0x7F && (bytes[index + 1] & 0xC0) == 0xC0) {
                let encoded = readUInt32BE(bytes, at: index) << 2
                let decoded = (encoded &- (instructionPointer &+ UInt32(index))) >> 2
                // 22-bit 変位の符号拡張と CALL opcode を再構成する。
                let replacement = (0x4000_0000 - (decoded & 0x0040_0000))
                    | 0x4000_0000 | (decoded & 0x003F_FFFF)
                writeUInt32BE(replacement, into: bytes, at: index)
            }
            index += 4
        }
        return count
    }

    private static func decodeRISCV(
        _ bytes: UnsafeMutableRawBufferPointer,
        instructionPointer: UInt32
    ) -> Int {
        var index = 0
        while index + 8 <= bytes.count {
            if index <= bytes.count - 22 {
                let words = bytes.loadUnaligned(fromByteOffset: index, as: SIMD8<UInt16>.self)
                if ((words ^ 0x17) & 0x7F).min() != 0, ((words ^ 0xEF) & 0xFF).min() != 0 {
                    index += 16
                    continue
                }
            }
            let pc = instructionPointer &+ UInt32(index)
            var first = readUInt32LE(bytes, at: index)
            let opcode = first & 0x7F
            let destination = (first >> 7) & 0x1F

            if opcode == 0x6F, destination == 1 || destination == 5 {
                let target = ((first & 0xFF00_0000) >> 23)
                    | ((first & 0x00FF_0000) >> 7)
                    | ((first & 0x0000_F000) << 5)
                let immediate = (target &- pc) & 0x001F_FFFF
                let instruction = (first & 0xFFF)
                    | (((immediate >> 20) & 1) << 31)
                    | (((immediate >> 1) & 0x3FF) << 21)
                    | (((immediate >> 11) & 1) << 20)
                    | (((immediate >> 12) & 0xFF) << 12)
                writeUInt32LE(instruction, into: bytes, at: index)
                index += 4
                continue
            }

            guard opcode == 0x17 else {
                index += 2
                continue
            }
            var second = readUInt32LE(bytes, at: index + 4)
            if destination == 2 {
                let low = first >> 12
                let originalDestination = (low >> 15) & 0x1F
                guard originalDestination != 0, originalDestination != 2,
                      (low & 3) == 3 else {
                    index += 4
                    continue
                }
                let target = readUInt32BE(bytes, at: index + 4) &- pc
                // 負の 12-bit 即値で借りた上位を AUIPC へ戻す。
                let upper = (target &+ ((target & 0x800) != 0 ? 0x1000 : 0))
                    & 0xFFFF_F000
                first = upper | (originalDestination << 7) | 0x17
                second = ((target & 0xFFF) << 20) | low
                writeUInt32LE(first, into: bytes, at: index)
                writeUInt32LE(second, into: bytes, at: index + 4)
                index += 8
                continue
            }
            guard destination != 0 else {
                index += 4
                continue
            }
            guard ((second >> 15) & 0x1F) == destination, (second & 3) == 3 else {
                index += 6
                continue
            }

            // この逆変換経路は PC を加えず、20 bit と 12 bit の即値を連結する。
            let target = (first & 0xFFFF_F000) | (second >> 20)
            first = ((second & 0x000F_FFFF) << 12) | 0x117
            writeUInt32LE(first, into: bytes, at: index)
            writeUInt32LE(target, into: bytes, at: index + 4)
            index += 8
        }
        return index
    }

    private static func decodeIA64(
        _ bytes: UnsafeMutableRawBufferPointer,
        instructionPointer: UInt32
    ) -> Int {
        let slotMasks: [UInt8] = [
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0,
            4, 4, 6, 6, 0, 0, 7, 7,
            4, 4, 0, 0, 4, 4, 0, 0,
        ]
        let instructionMask = (UInt64(1) << 41) - 1
        let count = bytes.count - (bytes.count % 16)
        var index = 0
        while index < count {
            let slotMask = slotMasks[Int(bytes[index] & 0x1F)]
            for slot in 0..<3 where (slotMask & (UInt8(1) << slot)) != 0 {
                let bitOffset = 5 + 41 * slot
                let byteOffset = index + 4 * slot
                let shift = bitOffset - 32 * slot
                var window = UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: byteOffset, as: UInt64.self))
                var instruction = (window &>> shift) & instructionMask
                guard ((instruction >> 37) & 0xF) == 5,
                      ((instruction >> 9) & 7) == 0 else { continue }

                let immediate = UInt32((instruction >> 13) & 0xF_FFFF)
                    | (UInt32((instruction >> 36) & 1) << 20)
                let decoded = ((immediate << 4)
                    &- (instructionPointer &+ UInt32(index))) >> 4
                instruction &= ~(UInt64(0x8F_FFFF) << 13)
                instruction |= UInt64(decoded & 0xF_FFFF) << 13
                instruction |= UInt64((decoded >> 20) & 1) << 36
                // 隣接 slot と template の bit は変更しない。
                window = (window & ~(instructionMask &<< shift)) | (instruction &<< shift)
                bytes.storeBytes(of: window.littleEndian, toByteOffset: byteOffset, as: UInt64.self)
            }
            index += 16
        }
        return count
    }

    /// x86 の rel32 変位を、bit 24 の符号で上位 byte を 0x00 / 0xFF に揃えた 32 bit 値へ正規化する。
    private static func normalizeX86Displacement(_ value: UInt32) -> UInt32 {
        let high: UInt32 = (value & 0x0100_0000) != 0 ? 0xFF00_0000 : 0
        return (value & 0x00FF_FFFF) | high
    }

    private static func isX86SignByte(_ byte: UInt8) -> Bool {
        byte == 0 || byte == 0xFF
    }

    private static func readUInt32LE(_ bytes: UnsafeMutableRawBufferPointer, at index: Int) -> UInt32 {
        UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: index, as: UInt32.self))
    }

    private static func readUInt32BE(_ bytes: UnsafeMutableRawBufferPointer, at index: Int) -> UInt32 {
        UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: index, as: UInt32.self))
    }

    private static func writeUInt32LE(_ value: UInt32, into bytes: UnsafeMutableRawBufferPointer, at index: Int) {
        bytes.storeBytes(of: value.littleEndian, toByteOffset: index, as: UInt32.self)
    }

    private static func writeUInt32BE(_ value: UInt32, into bytes: UnsafeMutableRawBufferPointer, at index: Int) {
        bytes.storeBytes(of: value.bigEndian, toByteOffset: index, as: UInt32.self)
    }
}

struct SevenZipFilterBuffer {
    private static let chunkSize = 256 * 1_024
    private let input: any Decompressor
    private let expectedSize: UInt64
    private let label: String
    private var storage: [UInt8]
    private var offset = 0
    private var readyEnd = 0
    private var inputEnd = 0
    private var delivered: UInt64 = 0
    private(set) var isFinished = false

    init(input: any Decompressor, expectedSize: UInt64, label: String) {
        self.input = input
        self.expectedSize = expectedSize
        self.label = label
        storage = [UInt8](repeating: 0, count: min(Int(clamping: expectedSize), Self.chunkSize + 16))
    }

    mutating func read(into buffer: UnsafeMutableRawBufferPointer,
                       convert: (UnsafeMutableRawBufferPointer, UInt64) -> Int) throws -> Int {
        guard !buffer.isEmpty, !isFinished else { return 0 }
        var count = 0
        if delivered < expectedSize {
            while offset == readyEnd {
                let pending = inputEnd - readyEnd
                let remaining = try Checked.sub(expectedSize - delivered, UInt64(pending))
                let requested = min(Int(clamping: remaining), Self.chunkSize, storage.count - pending)
                guard requested > 0 else { throw KaitoError.truncated }
                try storage.withUnsafeMutableBytes { bytes in
                    if pending > 0, readyEnd > 0 {
                        memmove(bytes.baseAddress!, bytes.baseAddress! + readyEnd, pending)
                    }
                    let destination = UnsafeMutableRawBufferPointer(rebasing: bytes[pending..<(pending + requested)])
                    let received = try input.read(into: destination)
                    guard received > 0 else { throw KaitoError.truncated }
                    guard received <= requested else {
                        throw KaitoError.malformed("\(label) input returned too many bytes")
                    }
                    inputEnd = pending + received
                    offset = 0
                    let consumed = convert(UnsafeMutableRawBufferPointer(rebasing: bytes[..<inputEnd]), delivered)
                    guard (0...inputEnd).contains(consumed), inputEnd - consumed < 16 else {
                        throw KaitoError.malformed("\(label) filter produced an invalid boundary")
                    }
                    readyEnd = UInt64(received) == remaining ? inputEnd : consumed
                }
            }
            count = min(buffer.count, readyEnd - offset)
            buffer.copyBytes(from: storage[offset..<(offset + count)])
            offset += count
            delivered += UInt64(count)
        }
        if delivered == expectedSize {
            if !input.isFinished {
                var extra: UInt8 = 0
                let actual = try withUnsafeMutableBytes(of: &extra) { try input.read(into: $0) }
                guard actual == 0, input.isFinished else {
                    throw KaitoError.malformed("\(label) input exceeds its declared size")
                }
            }
            isFinished = true
        }
        return count
    }
}
