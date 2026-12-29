import CryptoKit
import Foundation
@testable import KaitoKit
import XCTest

// Provenance:
// - RAR 1.3 archives are built from bitplane/rar-research's RAR13_FORMAT_SPECIFICATION.md §3-4 and §7.
// - RAR 2.x streams are built from the RAR 1.5-4.x format notes §16-17, the same notes RAR20Decoder cites.
// No unrar, 7-Zip, XADMaster, or The Unarchiver source was used.

/// The RAR 1.3 cipher at any offset, and the other state of the old RAR decoders that is set up once per
/// key, member or block: the RAR3 key schedule, and the window and tables of the RAR 2.x decoder.
final class RAR13CryptoRandomAccessTests: XCTestCase {
    // MARK: - RAR 1.3

    /// The cipher written out step by step, without the closed form.
    private struct ReplayedCipher {
        private var key0: UInt8 = 0
        private var key1: UInt8 = 0
        private var key2: UInt8 = 0

        init(_ password: String) {
            for byte in password.utf8 {
                key0 = key0 &+ byte
                key1 = key1 ^ byte
                key2 = key2 &+ byte
                key2 = key2 << 1 | key2 >> 7
            }
        }

        mutating func next() -> UInt8 {
            key1 = key1 &+ key2
            key0 = key0 &+ key1
            return key0
        }

        static func encrypt(_ plain: [UInt8], password: String) -> [UInt8] {
            var cipher = ReplayedCipher(password)
            return plain.map { $0 &+ cipher.next() }
        }
    }

    private static let passwords = ["", "a", "password", "RAR 1.3 key ~!"]

    private static func randomBytes(_ count: Int, seed: UInt64) -> [UInt8] {
        var random = ZipDeterministicRandom(state: seed)
        return (0..<count).map { _ in UInt8(random.next(256)) }
    }

    /// A RAR 1.3 archive of stored members.
    private static func rar13Archive(
        _ members: [(name: String, contents: [UInt8])], password: String? = nil, comment: [UInt8]? = nil
    ) -> Data {
        var result = RAR13Reader.signature
        result.appendLittleEndian(UInt16(7 + (comment.map { 2 + $0.count } ?? 0)))
        result.append(comment == nil ? 0 : 0x02)
        if let comment {
            result.appendLittleEndian(UInt16(comment.count))
            result += comment
        }
        for (name, contents) in members {
            var checksum: UInt16 = 0
            for byte in contents {
                checksum = checksum &+ UInt16(byte)
                checksum = checksum << 1 | checksum >> 15
            }
            result.appendLittleEndian(UInt32(contents.count))
            result.appendLittleEndian(UInt32(contents.count))
            result.appendLittleEndian(checksum)
            result.appendLittleEndian(UInt16(21 + name.utf8.count))
            result.appendLittleEndian(UInt32(0))
            result += [0x20, password == nil ? 0 : 0x04, 2, UInt8(name.utf8.count), 0]
            result += Array(name.utf8)
            result += password.map { ReplayedCipher.encrypt(contents, password: $0) } ?? contents
        }
        return Data(result)
    }

    private func read(_ source: some ByteSource, at offset: UInt64, count: Int) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0xa5, count: count)
        let read = try buffer.withUnsafeMutableBytes { try source.read(into: $0, at: offset) }
        return Array(buffer.prefix(read))
    }

    func testEncryptedReadsMatchTheReplayAtEveryOffset() throws {
        let plain = Self.randomBytes(4_096 + 48, seed: 0x33)
        for password in Self.passwords {
            let packed = Data([0xff, 0xff, 0xff] + ReplayedCipher.encrypt(plain, password: password) + [0xff])
            let source = try RAR13EncryptedByteSource(
                source: DataByteSource(packed), offset: 3, length: UInt64(plain.count), password: password
            )
            for offset in 0...4_096 {
                guard try read(source, at: UInt64(offset), count: 16) == Array(plain[offset..<(offset + 16)]) else {
                    return XCTFail("\(password) at \(offset)")
                }
            }
        }
    }

    func testEncryptedReadBounds() throws {
        let plain = Self.randomBytes(100, seed: 0x34)
        let packed = DataByteSource(Data(ReplayedCipher.encrypt(plain, password: "password")))
        let source = try RAR13EncryptedByteSource(source: packed, offset: 0, length: 100, password: "password")
        XCTAssertEqual(source.length, 100)
        XCTAssertEqual(try read(source, at: 90, count: 64), Array(plain[90...]))
        XCTAssertEqual(try read(source, at: 50, count: 0), [])
        for offset in [100, 101, UInt64.max] { XCTAssertEqual(try read(source, at: offset, count: 8), []) }

        XCTAssertThrowsError(try RAR13EncryptedByteSource(source: packed, offset: 1, length: 100, password: "a")) {
            XCTAssertEqual($0 as? KaitoError, .truncated)
        }
        XCTAssertThrowsError(try RAR13EncryptedByteSource(source: packed, offset: 0, length: 100, password: "鍵")) {
            XCTAssertEqual($0 as? KaitoError, .unsupportedMethod("RAR1.3 password must be ASCII"))
        }
    }

    /// The next eight key bytes. Three of them already determine the whole state.
    private func fingerprint(_ cipher: RAR13LegacyCipher) -> [UInt8] {
        var cipher = cipher
        return (0..<8).map { _ in cipher.decrypt(0) }
    }

    func testClosedFormStateMatchesTheReplay() {
        var random = ZipDeterministicRandom(state: 0x13)
        for password in Self.passwords {
            let start = RAR13LegacyCipher(password: Array(password.utf8))
            var replayed = start
            for offset in 0...4_096 as ClosedRange<UInt64> {
                guard fingerprint(start.advanced(by: offset)) == fingerprint(replayed) else {
                    return XCTFail("\(password) after \(offset)")
                }
                _ = replayed.decrypt(0)
            }

            // Large offsets are reached by addition: each part is checked against the replay above or
            // against a sum of smaller parts.
            var doubled = start.advanced(by: 4_096)
            for shift in 12..<63 as Range<UInt64> {
                XCTAssertEqual(fingerprint(doubled), fingerprint(start.advanced(by: 1 << shift)), "\(password) 2^\(shift)")
                doubled = doubled.advanced(by: 1 << shift)
            }
            for _ in 0..<2_000 {
                let left = UInt64(random.next(1 << 40)) << 22 | UInt64(random.next(1 << 22))
                let right = UInt64(random.next(4_097))
                let sum = start.advanced(by: left + right)
                XCTAssertEqual(fingerprint(sum), fingerprint(start.advanced(by: left).advanced(by: right)))
                var stepped = start.advanced(by: left)
                for _ in 0..<(right % 600) { _ = stepped.decrypt(0) }
                XCTAssertEqual(fingerprint(stepped), fingerprint(start.advanced(by: left + right % 600)))
            }
            XCTAssertEqual(fingerprint(start.advanced(by: .max).advanced(by: 1)), fingerprint(start))
        }
    }

    func testEncryptedReadsAtRandomLargeOffsets() throws {
        let plain = Self.randomBytes(3 * 1_024 * 1_024 + 77, seed: 0x36)
        let source = try RAR13EncryptedByteSource(
            source: DataByteSource(Data(ReplayedCipher.encrypt(plain, password: "password"))),
            offset: 0, length: UInt64(plain.count), password: "password"
        )
        var random = ZipDeterministicRandom(state: 0x37)
        for _ in 0..<500 {
            let offset = random.next(plain.count)
            let expected = Array(plain[offset..<min(offset + 200, plain.count)])
            guard try read(source, at: UInt64(offset), count: 200) == expected else { return XCTFail("offset \(offset)") }
        }
    }

    /// A member of 4 MiB is read in 64 blocks. Replaying the cipher from the start of the member for each
    /// of them would read the packed data 2,016 more times.
    func testEncryptedMemberIsReadOnce() throws {
        let contents = Self.randomBytes(4 * 1_024 * 1_024, seed: 0x35)
        let counting = CallCountingByteSource(DataByteSource(
            Self.rar13Archive([("large.bin", contents)], password: "password")
        ))
        let reader = try ArchiveReader.open(source: counting, options: ReaderOptions(password: "password"))
        counting.reset()
        XCTAssertTrue(try drain(reader.stream(reader.entries[0]), bufferSize: 64 * 1_024) == Data(contents))
        XCTAssertLessThanOrEqual(counting.readCount, 66)
        XCTAssertLessThanOrEqual(counting.readBytes, contents.count + 64 * 1_024)
    }

    func testEveryEntryPublishesTheArchiveComment() throws {
        let members = (0..<4).map { (name: "FILE\($0).TXT", contents: Array("contents \($0)".utf8)) }
        // CP932 bytes: the comment is decoded with the encoding detected from the names.
        let comments: [([UInt8], String)] = [
            (Array("The comment.\r\n".utf8), "The comment.\r\n"), ([], ""), ([0x83, 0x65, 0x83, 0x58, 0x83, 0x67], "テスト"),
        ]
        for (bytes, text) in comments {
            let reader = try ArchiveReader.open(
                data: Self.rar13Archive(members, comment: bytes),
                options: ReaderOptions(encodingPolicy: .fixed(.shiftJIS))
            )
            XCTAssertEqual(reader.entries.map { $0.formatSpecific["archiveComment"] }, Array(repeating: text, count: 4))
            for (entry, member) in zip(reader.entries, members) {
                XCTAssertEqual(entry.name, member.name)
                XCTAssertEqual(try reader.read(entry), Data(member.contents))
            }
        }
        let plain = try ArchiveReader.open(data: Self.rar13Archive(members))
        XCTAssertEqual(plain.entries.compactMap { $0.formatSpecific["archiveComment"] }, [])
        let empty = try ArchiveReader.open(data: Self.rar13Archive([], comment: comments[0].0))
        XCTAssertEqual(empty.entries.count, 0)
    }

    // MARK: - RAR3 key derivation

    /// The key schedule as the format notes state it: one update per round.
    private static func referenceRAR3Key(password: Data, salt: [UInt8]) -> RAR3DerivedKey {
        var sha1 = Insecure.SHA1()
        var vector: [UInt8] = []
        for round in 0..<0x40_000 {
            sha1.update(data: [UInt8](password) + salt
                + [UInt8(truncatingIfNeeded: round), UInt8(truncatingIfNeeded: round >> 8), UInt8(truncatingIfNeeded: round >> 16)])
            if round % 0x4000 == 0 { vector.append(Array(sha1.finalize())[19]) }
        }
        let digest = Array(sha1.finalize())
        let key = stride(from: 0, to: 16, by: 4).flatMap { digest[$0..<($0 + 4)].reversed() }
        return RAR3DerivedKey(key: Data(key), initializationVector: Data(vector))
    }

    /// 28 characters and the salt fill one SHA-1 block. Longer passwords take the other path.
    func testRAR3KeyMatchesOneUpdatePerRound() throws {
        let salt: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xab, 0xcd, 0xef]
        for count in [0, 1, 8, 20, 27, 28] {
            let password = RAR3KeyDerivation.passwordBytes(String("RAR3 password of many letters".prefix(count)))
            XCTAssertEqual(password.count, count * 2)
            XCTAssertEqual(
                try RAR3KeyDerivation.derive(passwordUTF16LE: password, salt: salt),
                Self.referenceRAR3Key(password: password, salt: salt), "\(count) characters"
            )
        }
    }

    // MARK: - RAR 2.x

    /// One RAR 2.x LZ stream and the bytes it stands for.
    private struct RAR20Stream {
        private static let lengthBases = [0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 14, 16, 20,
            24, 28, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224]
        private static let lengthBits = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2,
            2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5]
        private static let shortBases = [0, 4, 8, 16, 32, 64, 128, 192]
        private static let shortBits = [2, 2, 3, 4, 5, 6, 6, 6]
        /// The first distance of every slot less one, and the bits that follow it.
        private static let distances: [(base: Int, bits: Int)] = {
            var result: [(base: Int, bits: Int)] = []
            var base = 0
            for slot in 0..<48 {
                let bits = slot < 4 ? 0 : min(slot / 2 - 1, 16)
                result.append((base, bits))
                base += 1 << bits
            }
            return result
        }()

        private(set) var output: [UInt8] = []
        private(set) var packed: [UInt8] = []
        private let size: Int
        private var pending: UInt64 = 0
        private var pendingBits = 0
        private var codeLength = 0
        private var oldDistances = [0, 0, 0, 0]
        private var matches = 0
        private var lastLength = 0

        /// Literals and every kind of match, with new tables now and then. codeLengths above 10 leave the
        /// decoder's primary table.
        init(size: Int, seed: UInt64, codeLengths: ClosedRange<Int> = 9...15) {
            self.size = size
            var random = ZipDeterministicRandom(state: seed)
            func length() -> Int { codeLengths.lowerBound + random.next(codeLengths.count) }
            output.reserveCapacity(size)
            writeTables(codeLength: length(), keepingPrevious: false)
            while output.count < size {
                let choice = random.next(100)
                if choice < 30 || output.count < 4 {
                    let byte = UInt8(random.next(256))
                    write(Int(byte), codeLength)
                    output.append(byte)
                } else if choice < 32 {
                    write(269, codeLength)
                    writeTables(codeLength: length(), keepingPrevious: random.next(2) == 0)
                } else if choice < 38, matches > 0 {
                    write(256, codeLength)
                    copy(distance: oldDistances[(matches - 1) & 3], length: lastLength)
                } else if choice < 50, matches > 0 {
                    let age = 1 + random.next(min(4, matches))
                    let distance = oldDistances[(matches - age) & 3]
                    write(256 + age, codeLength)
                    let slot = random.next(28), extra = random.next(1 << Self.lengthBits[slot])
                    write(slot, codeLength)
                    write(extra, Self.lengthBits[slot])
                    copy(distance: distance, length: Self.lengthBases[slot] + 2 + extra
                        + (distance >= 0x101 ? 1 : 0) + Self.farBonus(distance))
                } else if choice < 60 {
                    let slot = random.next(8), extra = random.next(1 << Self.shortBits[slot])
                    let distance = Self.shortBases[slot] + 1 + extra
                    guard distance <= output.count else { continue }
                    write(261 + slot, codeLength)
                    write(extra, Self.shortBits[slot])
                    copy(distance: distance, length: 2)
                } else {
                    let slot = random.next(28), extra = random.next(1 << Self.lengthBits[slot])
                    write(270 + slot, codeLength)
                    write(extra, Self.lengthBits[slot])
                    // One in four reaches the oldest byte that is still in the window.
                    let oldest = min(output.count, RAR20Decoder.windowSize)
                    let distance = random.next(4) == 0 ? oldest : 1 + random.next(oldest)
                    let distanceSlot = Self.distances.lastIndex { $0.base < distance }!
                    write(distanceSlot, codeLength)
                    write(distance - 1 - Self.distances[distanceSlot].base, Self.distances[distanceSlot].bits)
                    copy(distance: distance, length: Self.lengthBases[slot] + 3 + extra + Self.farBonus(distance))
                }
            }
            write(0, (8 - pendingBits % 8) % 8)
        }

        private static func farBonus(_ distance: Int) -> Int {
            (distance >= 0x2000 ? 1 : 0) + (distance >= 0x40000 ? 1 : 0)
        }

        private mutating func copy(distance: Int, length: Int) {
            for _ in 0..<min(length, size - output.count) { output.append(output[output.count - distance]) }
            oldDistances[matches & 3] = distance
            matches += 1
            lastLength = length
        }

        /// Codes of one length, so the code of a symbol is the symbol. The only level symbol is the
        /// difference to the previous length, and its code is a single 0.
        private mutating func writeTables(codeLength length: Int, keepingPrevious: Bool) {
            write(keepingPrevious ? 0b01 : 0b00, 2)
            let difference = keepingPrevious ? (length - codeLength) & 15 : length
            for symbol in 0..<19 { write(symbol == difference ? 1 : 0, 4) }
            for _ in 0..<(298 + 48 + 28) { write(0, 1) }
            codeLength = length
        }

        private mutating func write(_ value: Int, _ count: Int) {
            pending = pending << UInt64(count) | UInt64(value)
            pendingBits += count
            while pendingBits >= 8 {
                pendingBits -= 8
                packed.append(UInt8(truncatingIfNeeded: pending >> UInt64(pendingBits)))
            }
        }
    }

    private struct RAR20Outcome: Equatable {
        var bytes = Data()
        var error: KaitoError?
    }

    private func decodeRAR20(
        _ packed: Data, size: Int, bufferSize: Int, state: RAR20Decoder.SolidState?
    ) throws -> RAR20Outcome {
        var outcome = RAR20Outcome()
        do {
            let decoder = try RAR20Decoder(
                source: DataByteSource(packed), offset: 0, compressedSize: UInt64(packed.count),
                expectedSize: UInt64(size), unpackVersion: 20, method: 0x35, dictionarySize: 1 << 20,
                isSolid: false, limits: ReadLimits(), solidState: state
            )
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            while !decoder.isFinished {
                let count = try buffer.withUnsafeMutableBytes { try decoder.read(into: $0) }
                outcome.bytes.append(contentsOf: buffer.prefix(count))
            }
        } catch let error as KaitoError {
            outcome.error = error
        }
        return outcome
    }

    /// The packed bytes and the size of the first member of a RAR 2.x fixture.
    private func rar20Member(_ name: String) throws -> (packed: Data, size: Int, crc32: UInt32) {
        let bytes = [UInt8](try TestFixtures.base64("rar20/\(name).rar"))
        let start = 20 + Int(LittleEndian.uint16(bytes, at: 25))
        let packedSize = Int(LittleEndian.uint32(bytes, at: 27))
        return (
            Data(bytes[start..<(start + packedSize)]), Int(LittleEndian.uint32(bytes, at: 31)),
            LittleEndian.uint32(bytes, at: 36)
        )
    }

    /// A decoder with a state of its own and one that is handed a state agree on every stream, also where a
    /// match reaches the first byte, the window's oldest byte, and across the end of the window.
    func testRAR20StreamsWithOwnAndSuppliedState() throws {
        let window = RAR20Decoder.windowSize
        let sizes = [1, 2, 300, 4_096, 65_537, window - 1, window, window + 1, 2 * window + 12_345]
        for (index, size) in sizes.enumerated() {
            let stream = RAR20Stream(size: size, seed: UInt64(0x35 + index))
            XCTAssertEqual(stream.output.count, size)
            for bufferSize in [997, 65_536, 1_500_000] where bufferSize > 997 || size <= window + 1 {
                let packed = Data(stream.packed)
                let own = try decodeRAR20(packed, size: size, bufferSize: bufferSize, state: nil)
                XCTAssertNil(own.error)
                XCTAssertTrue(own.bytes == Data(stream.output), "\(size) \(bufferSize)")
                let supplied = try decodeRAR20(
                    packed, size: size, bufferSize: bufferSize,
                    state: RAR20Decoder.SolidState(dictionarySize: 1 << 20)
                )
                XCTAssertTrue(own == supplied, "\(size) \(bufferSize)")
            }
        }
    }

    /// Damaged streams ask for distances before the first byte and lengths past the end of the member.
    func testDamagedRAR20StreamsWithOwnAndSuppliedState() throws {
        var random = ZipDeterministicRandom(state: 0x20)
        var members = try ["autorej", "audio", "switch-20", "biglz"].map(rar20Member)
        members.append((Data(RAR20Stream(size: 3_000, seed: 1).packed), 3_000, 0))
        members.append((Data(RAR20Stream(size: 20_000, seed: 2, codeLengths: 9...10).packed), 20_000, 0))
        var errors: Set<String> = []
        for (packed, size, _) in members {
            for round in 0..<(packed.count > 10_000 ? 40 : 400) {
                let damaged = round % 8 == 0 ? packed : random.mutate(packed, operation: random.next(4))
                let declared = [size, size, 1 + random.next(size), size + 1 + random.next(size)][random.next(4)]
                let bufferSize = [61, 1_021, 65_536][random.next(3)]
                let own = try decodeRAR20(damaged, size: declared, bufferSize: bufferSize, state: nil)
                let supplied = try decodeRAR20(
                    damaged, size: declared, bufferSize: bufferSize,
                    state: RAR20Decoder.SolidState(dictionarySize: 1 << 20)
                )
                guard own == supplied else {
                    return XCTFail("round \(round) of \(packed.count) bytes: \(String(describing: own.error))")
                }
                errors.insert(own.error.map { "\($0)" } ?? "none")
            }
        }
        for expected in [KaitoError.truncated, .malformed("RAR4 match distance exceeds history")] {
            XCTAssertTrue(errors.contains("\(expected)"), "\(errors.sorted())")
        }
        XCTAssertTrue(errors.contains("none"))
    }

    /// A table that is built again answers like a new one, and a failed build leaves it as it was.
    func testRebuiltRAR20TablesMatchNewOnes() throws {
        var random = ZipDeterministicRandom(state: 0x1015)
        let rebuilt = RAR20HuffmanTable()
        var current: [UInt8] = [1, 1]
        try rebuilt.build(current)
        for round in 0..<300 {
            var lengths = [UInt8](repeating: 0, count: [19, 28, 48, 257, 298][random.next(5)])
            var available = 1 << 15
            for index in lengths.indices where random.next(3) > 0 {
                let length = 1 + random.next(15)
                if round % 5 != 0 { guard available >= 1 << (15 - length) else { continue } }
                available -= 1 << (15 - length)
                lengths[index] = UInt8(length)
            }
            if round % 7 == 0 { lengths[random.next(lengths.count)] = 16 }
            if round % 11 == 0 { lengths = [UInt8](repeating: 0, count: lengths.count) }
            let requireSymbol = random.next(2) == 0
            let fresh = RAR20HuffmanTable()
            let expected = Result { try fresh.build(lengths, requireSymbol: requireSymbol) }
            let actual = Result { try rebuilt.build(([9] + lengths)[1...], requireSymbol: requireSymbol) }
            switch (expected, actual) {
            case (.success, .success):
                current = lengths
            case (.failure(let left), .failure(let right)):
                XCTAssertEqual(left as? KaitoError, right as? KaitoError)
                XCTAssertNotNil(left as? KaitoError)
                try fresh.build(current, requireSymbol: false)
            default:
                return XCTFail("round \(round): \(expected) \(actual)")
            }
            let input = Self.randomBytes(200, seed: UInt64(round))
            var left = MSBFirstBitReader(bytes: input), right = MSBFirstBitReader(bytes: input)
            for _ in 0..<200 {
                let one = Result { try fresh.decode(&left) }, other = Result { try rebuilt.decode(&right) }
                XCTAssertEqual(try? one.get(), try? other.get(), "round \(round)")
                if case .failure(let first) = one, case .failure(let second) = other {
                    XCTAssertEqual(first as? KaitoError, second as? KaitoError)
                }
            }
            XCTAssertEqual(left.overrun, right.overrun)
        }
    }

    // MARK: - Probes

    /// KAITOKIT_RAR3_KDF_PROBE=1 prints the time of one key derivation.
    func testRAR3KeyDerivationProbe() throws {
        guard ProcessInfo.processInfo.environment["KAITOKIT_RAR3_KDF_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_RAR3_KDF_PROBE=1 to measure the RAR3 key derivation")
        }
        for count in [8, 20, 28] {
            let password = RAR3KeyDerivation.passwordBytes(String("RAR3 password of many letters".prefix(count)))
            var samples: [Double] = []
            for round in 0...40 {
                let start = ContinuousClock.now
                _ = try RAR3KeyDerivation.derive(passwordUTF16LE: password, salt: [1, 2, 3, 4, 5, 6, 7, UInt8(round)])
                let elapsed = start.duration(to: .now).components
                // The first derivation is the warm-up.
                if round > 0 { samples.append(Double(elapsed.seconds) * 1e3 + Double(elapsed.attoseconds) / 1e15) }
            }
            samples.sort()
            let result = String(format: "%.4f\tmin\t%.4f", samples[samples.count / 2], samples[0])
            print("KAITOKIT-PROBE\trar3-kdf\tcharacters\t\(count)\tms_per_key\t\(result)")
        }
    }

    /// KAITOKIT_RAR20_PROBE_DIR=<directory> writes the RAR 2.x archives for decode-ab.
    func testWriteRAR20ProbeArchives() throws {
        guard let path = ProcessInfo.processInfo.environment["KAITOKIT_RAR20_PROBE_DIR"], !path.isEmpty else {
            throw XCTSkip("set KAITOKIT_RAR20_PROBE_DIR to write the RAR 2.x archives for decode-ab")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let deep = RAR20Stream(size: 4 * 1_024 * 1_024, seed: 0x1015, codeLengths: 11...15)
        // The fixture members were packed with a 64 KiB dictionary. The deep-tree stream copies from anywhere in
        // the 1 MiB window, so its header has to declare 1 MiB.
        let archives: [(String, (packed: Data, size: Int, crc32: UInt32), Int, UInt16)] = try [
            ("rar20-small", rar20Member("autorej"), 30_000, 0),
            ("rar20-biglz", rar20Member("biglz"), 400, 0),
            ("rar20-audio", rar20Member("audio"), 1_000, 0),
            ("rar20-deep-tree", (Data(deep.packed), deep.output.count, CRC32.checksum(deep.output)), 16, 4),
        ]
        for (name, member, copies, dictionaryExponent) in archives {
            let url = directory.appendingPathComponent("\(name).rar")
            try Self.rar20Archive(member, copies: copies, dictionaryExponent: dictionaryExponent).write(to: url)
            let reader = try ArchiveReader.open(url: url)
            XCTAssertEqual(reader.entries.count, copies)
            XCTAssertEqual(reader.entries[0].formatSpecific["dictionarySize"], String(65_536 << dictionaryExponent))
            for entry in [reader.entries[0], reader.entries[copies - 1]] {
                XCTAssertEqual(try reader.read(entry).count, member.size)
            }
            print("KAITOKIT-PROBE\trar20-archive\t\(name)\tmembers\t\(copies)\tbytes\t\(copies * member.size)\t\(url.path)")
        }
    }

    /// The members declare a dictionary of 64 KiB << dictionaryExponent.
    private static func rar20Archive(
        _ member: (packed: Data, size: Int, crc32: UInt32), copies: Int, dictionaryExponent: UInt16
    ) -> Data {
        func header(type: UInt8, flags: UInt16, fields: [UInt8]) -> [UInt8] {
            var body = [type]
            body.appendLittleEndian(flags)
            body.appendLittleEndian(UInt16(7 + fields.count))
            body += fields
            var result: [UInt8] = []
            result.appendLittleEndian(UInt16(truncatingIfNeeded: CRC32.checksum(body)))
            return result + body
        }
        var archive = Data(RAR4Reader.signature + header(type: 0x73, flags: 0, fields: [0, 0, 0, 0, 0, 0]))
        for index in 0..<copies {
            let name = Array(String(format: "M%07d.BIN", index).utf8)
            var fields: [UInt8] = []
            fields.appendLittleEndian(UInt32(member.packed.count))
            fields.appendLittleEndian(UInt32(member.size))
            fields.append(0)
            fields.appendLittleEndian(member.crc32)
            fields.appendLittleEndian(UInt32(0))
            fields += [20, 0x35]
            fields.appendLittleEndian(UInt16(name.count))
            fields.appendLittleEndian(UInt32(0x20))
            archive.append(contentsOf: header(type: 0x74, flags: 0x8000 | dictionaryExponent << 5, fields: fields + name))
            archive.append(member.packed)
        }
        return archive
    }
}
