import CryptoKit
import Foundation
private import CommonCrypto

// 参照仕様: 7z AES (method 06 F1 07 01) の公開 property/KDF 記述。
// AES primitive は CommonCrypto、SHA-256 は CryptoKit に限定する。

struct SevenZipAESProperties: Sendable, Equatable {
    let cyclesPower: UInt8
    let salt: Data
    let initializationVector: Data

    init(bytes: [UInt8], maximumCyclesPower: UInt8) throws {
        guard !bytes.isEmpty else {
            throw KaitoError.malformed("7zAES properties are empty")
        }
        let first = bytes[0]
        cyclesPower = first & 0x3F
        guard cyclesPower == 0x3F || cyclesPower <= maximumCyclesPower else {
            throw KaitoError.limitExceeded("7zAES cycle power \(cyclesPower)")
        }

        let second = bytes.count > 1 ? bytes[1] : 0
        let saltSize = Int(first >> 7) + Int(second >> 4)
        let ivSize = Int((first >> 6) & 1) + Int(second & 0x0F)
        guard saltSize <= 16, ivSize <= 16 else {
            throw KaitoError.malformed("invalid 7zAES salt or IV size")
        }
        let payloadSize = try Checked.toInt(
            try Checked.add(UInt64(saltSize), UInt64(ivSize))
        )
        let prefixSize = payloadSize == 0 ? 1 : 2
        guard bytes.count == prefixSize + payloadSize else {
            throw KaitoError.malformed("7zAES property length is inconsistent")
        }
        let saltStart = prefixSize
        let ivStart = saltStart + saltSize
        salt = Data(bytes[saltStart..<ivStart])
        initializationVector = Data(bytes[ivStart..<(ivStart + ivSize)])
    }
}

struct SevenZipAESKeyCacheKey: Hashable, Sendable {
    let passwordUTF16LE: Data
    let salt: Data
    let cyclesPower: UInt8
}

final class SevenZipAESKeyCache {
    @TaskLocal static var didDeriveKey: (@Sendable () -> Void)?
    // reader 内で最大 64 鍵。FIFO で追い出し、再導出は予算に再び課金する。
    static let capacity = 64
    private let scope: ArchiveKeyDerivationScope?

    init(scope: ArchiveKeyDerivationScope? = nil) { self.scope = scope }
    private var values: [SevenZipAESKeyCacheKey: Data] = [:]
    private var insertionOrder: [SevenZipAESKeyCacheKey] = []

    func key(
        password: String,
        properties: SevenZipAESProperties,
        chargeKDFWork: (UInt64) throws -> Void = { _ in },
        refundKDFWork: (UInt64) -> Void = { _ in }
    ) throws -> Data {
        let passwordBytes = Self.passwordBytes(password)
        let cacheKey = SevenZipAESKeyCacheKey(
            passwordUTF16LE: passwordBytes,
            salt: properties.salt,
            cyclesPower: properties.cyclesPower
        )
        if let cached = values[cacheKey] { return cached }
        // direct-key mode（cyclesPower 0x3F）は SHA-256 を回さない。cache miss の直前に課金し、
        // 予算で拒んだ仕事を導出 loop へ進ませない。
        let rounds = properties.cyclesPower == 0x3F
            ? 0 : try Checked.shiftLeft(1, by: UInt64(properties.cyclesPower))
        func derive() throws -> Data {
            try chargeKDFWork(rounds)
            do { return try Self.derive(cacheKey) }
            catch is CancellationError {
                refundKDFWork(rounds)
                throw CancellationError()
            }
        }
        if let scope { return try scope.sevenZip.value(for: cacheKey, work: rounds, derive: derive) }
        let derived = try derive()
        if insertionOrder.count == Self.capacity {
            values.removeValue(forKey: insertionOrder.removeFirst())
        }
        values[cacheKey] = derived
        insertionOrder.append(cacheKey)
        return derived
    }

    func removeAll() {
        values.removeAll(keepingCapacity: false)
        insertionOrder.removeAll(keepingCapacity: false)
    }

    private static func passwordBytes(_ password: String) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(password.utf16.count * 2)
        for unit in password.utf16 {
            bytes.append(UInt8(truncatingIfNeeded: unit))
            bytes.append(UInt8(truncatingIfNeeded: unit >> 8))
        }
        return Data(bytes)
    }

    private static func derive(_ key: SevenZipAESKeyCacheKey) throws -> Data {
        didDeriveKey?()
        if key.cyclesPower == 0x3F {
            var direct = Data()
            direct.reserveCapacity(32)
            direct.append(key.salt)
            direct.append(key.passwordUTF16LE)
            if direct.count < 32 {
                direct.append(contentsOf: repeatElement(0, count: 32 - direct.count))
            }
            return Data(direct.prefix(32))
        }

        let rounds = try Checked.shiftLeft(1, by: UInt64(key.cyclesPower))
        let recordSize64 = try Checked.add(
            try Checked.add(UInt64(key.salt.count), UInt64(key.passwordUTF16LE.count)),
            8
        )
        let recordSize = try Checked.toInt(recordSize64)
        guard recordSize > 0 else {
            throw KaitoError.malformed("invalid 7zAES KDF record size")
        }

        // CryptoKit 呼出し回数を減らすため、4096 counter 分を上限付きでまとめる。
        let recordsPerChunk = max(1, min(4_096, (512 * 1_024) / recordSize))
        let chunkSize = try Checked.toInt(
            try Checked.mul(UInt64(recordSize), UInt64(recordsPerChunk))
        )
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        let salt = [UInt8](key.salt)
        let password = [UInt8](key.passwordUTF16LE)
        var sha = SHA256()
        var counter: UInt64 = 0

        while counter < rounds {
            try Task.checkCancellation()
            let count = try Checked.toInt(min(UInt64(recordsPerChunk), rounds - counter))
            // 最初の cancellation 検査後に固定部分を一度だけ置き、以後は LE64 counter だけを更新する。
            if counter == 0 {
                for record in 0..<count {
                    let base = record * recordSize
                    chunk.replaceSubrange(base..<(base + salt.count), with: salt)
                    let passwordStart = base + salt.count
                    chunk.replaceSubrange(passwordStart..<(passwordStart + password.count), with: password)
                }
            }
            chunk.withUnsafeMutableBytes { bytes in
                for record in 0..<count {
                    let counterStart = record * recordSize + salt.count + password.count
                    bytes.storeBytes(of: (counter + UInt64(record)).littleEndian,
                                     toByteOffset: counterStart, as: UInt64.self)
                }
            }
            chunk.withUnsafeBytes { sha.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<(count * recordSize)])) }
            counter = try Checked.add(counter, UInt64(count))
        }
        return Data(sha.finalize())
    }
}

// CBC の任意位置は、対象 block と直前の暗号 block だけで復号できる。
// そのため巨大な暗号 stream を保持せず ByteSource の random-access 契約を満たす。
final class SevenZipAESByteSource: ByteSource {
    private static let blockSize = 16

    private let randomAccess: AESCBCRandomAccess

    let length: UInt64

    init(
        source: any ByteSource,
        ciphertextOffset: UInt64,
        ciphertextSize: UInt64,
        plaintextSize: UInt64,
        key: Data,
        initializationVector: Data
    ) throws {
        guard key.count == 32 else {
            throw KaitoError.malformed("7zAES key is not 256 bits")
        }
        guard initializationVector.count <= Self.blockSize else {
            throw KaitoError.malformed("7zAES IV is longer than one block")
        }
        let end = try Checked.add(ciphertextOffset, ciphertextSize)
        guard end <= source.length else { throw KaitoError.truncated }
        guard ciphertextSize.isMultiple(of: UInt64(Self.blockSize)) else {
            throw KaitoError.malformed("7zAES ciphertext is not block aligned")
        }
        let paddedPlaintext = try AESCBCRandomAccess.roundedToBlock(plaintextSize)
        guard paddedPlaintext == ciphertextSize else {
            throw KaitoError.malformed("7zAES padded size is inconsistent")
        }

        var iv = [UInt8](repeating: 0, count: Self.blockSize)
        for (index, byte) in initializationVector.enumerated() { iv[index] = byte }
        self.length = plaintextSize
        self.randomAccess = AESCBCRandomAccess(
            source: source,
            ciphertextOffset: ciphertextOffset,
            length: plaintextSize,
            key: key,
            iv: iv,
            invalidRangeMessage: "7zAES output range is invalid",
            decryptECB: SevenZipCommonCrypto.decryptECB
        )
    }

    private init(randomAccess: AESCBCRandomAccess, length: UInt64) {
        self.randomAccess = randomAccess
        self.length = length
    }

    // unit cache は key と位置だけを保持し、worker の一時領域は decoder と一緒に解放する。
    func independent() -> SevenZipAESByteSource {
        SevenZipAESByteSource(randomAccess: randomAccess.independent(), length: length)
    }

    func read(
        into buffer: UnsafeMutableRawBufferPointer,
        at offset: UInt64
    ) throws -> Int {
        try randomAccess.read(into: buffer, at: offset)
    }
}

// CommonCrypto の呼出しは Core/CommonCryptoPrimitives。ここは 7zAES の入力検査と error 文言。
private enum SevenZipCommonCrypto {
    static func decryptECB(blocks: [UInt8], key: Data) throws -> [UInt8] {
        guard !blocks.isEmpty,
              blocks.count.isMultiple(of: kCCBlockSizeAES128),
              key.count == kCCKeySizeAES256 else {
            throw KaitoError.malformed("invalid 7zAES ECB input")
        }
        do {
            return try CommonCryptoPrimitives.aesECBDecrypt(blocks: blocks, key: key)
        } catch {
            throw KaitoError.malformed("CommonCrypto 7zAES failure (\(error.status))")
        }
    }
}
