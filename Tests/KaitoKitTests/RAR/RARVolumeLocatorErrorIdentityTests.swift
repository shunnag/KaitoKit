import Foundation
private import CommonCrypto
@testable import KaitoKit
import XCTest

// Provenance:
// - RAR5 volumes are built by RAR5TestSupport from the published header layout. Encrypted headers follow
//   RARLab, "RAR 5.0 archive format" (type-4 envelope, an IV before every header, AES-256-CBC).
// - RAR 1.5-4.x and RAR 1.3 volumes are bare signatures: the locators read nothing else.
// No unrar, 7-Zip, XADMaster, or The Unarchiver source was used.

/// A locator checks a volume before the parser reads it, and its texts differ from the parser's. Which of
/// the two the caller sees depends on that order, so every malformed first header has its error pinned here.
final class RARVolumeLocatorErrorIdentityTests: XCTestCase {
    // MARK: - Volumes

    private static let firstPayload = Data("packed bytes from volume one".utf8)
    private static let lastPayload = Data(" and volume two".utf8)
    private static let signature = Data(RAR5Reader.signature)

    private static let firstPart = RAR5TestSupport.storedFile(
        name: "split.bin", contents: firstPayload, fileFlags: 0x0008, headerFlags: 0x0010
    )
    private static let lastPart = RAR5TestSupport.storedFile(
        name: "split.bin", contents: lastPayload,
        unpackedSize: UInt64((firstPayload + lastPayload).count),
        dataCRC32: CRC32.checksum(firstPayload + lastPayload), headerFlags: 0x0008
    )
    private static let firstVolume = RAR5TestSupport.archive(mainFlags: 1, endFlags: 1, blocks: [firstPart])
    /// What follows the first header of an intact second volume.
    private static let tail = lastPart + RAR5TestSupport.block(type: 5, specific: [0])
    private static let continuationHeader = main(flags: 3, number: 1)

    private static func main(
        flags: UInt64, number: UInt64? = nil, headerFlags: UInt64 = 0, trailing: [UInt8] = [],
        extra: [UInt8] = [], data: Data = Data()
    ) -> Data {
        let number = number.map { RAR5TestSupport.vint($0) } ?? []
        return RAR5TestSupport.block(
            type: 1, flags: headerFlags, specific: RAR5TestSupport.vint(flags) + number + trailing,
            extra: extra, data: data
        )
    }

    /// A header whose size field is written as given, with a CRC that matches it.
    private static func rawHeader(sizeField: [UInt8], body: [UInt8]) -> Data {
        var result: [UInt8] = []
        result.appendLittleEndian(CRC32.checksum(sizeField + body))
        return Data(result + sizeField + body)
    }

    private static func flipping(_ data: Data, at offset: Int) -> Data {
        var bytes = [UInt8](data)
        bytes[offset] ^= 0x40
        return Data(bytes)
    }

    /// Headers encrypted with one PBKDF2 iteration, so a test can derive the key many times.
    private struct HeaderEncryption {
        static let password = "secret"
        let salt = [UInt8](0x10..<0x20)
        let hasPasswordCheck: Bool
        let keys: RAR5DerivedKeys

        init(hasPasswordCheck: Bool = true) throws {
            self.hasPasswordCheck = hasPasswordCheck
            keys = try RAR5KeyDerivation.derive(password: Self.password, salt: salt, count: 0)
        }

        var envelope: Data { makeEnvelope() }

        func makeEnvelope(
            version: UInt64 = 0, flags: UInt64? = nil, count: UInt8 = 0, headerFlags: UInt64 = 0,
            trailing: [UInt8] = []
        ) -> Data {
            let check = hasPasswordCheck ? [UInt8](keys.passwordCheckValue) : []
            return RAR5TestSupport.block(
                type: 4, flags: headerFlags,
                specific: RAR5TestSupport.vint(version) + RAR5TestSupport.vint(flags ?? (hasPasswordCheck ? 1 : 0))
                    + [count] + salt + check + trailing
            )
        }

        /// One block with its header encrypted; the data area is left as it is.
        func encrypt(_ block: Data) throws -> Data {
            var cursor = RAR5ByteCursor([UInt8](block))
            _ = try cursor.readUInt32LE()
            let size = try cursor.readVInt()
            let headerEnd = cursor.offset + Int(size)
            var plaintext = [UInt8](block.prefix(headerEnd))
            plaintext += [UInt8](repeating: 0, count: (16 - plaintext.count % 16) % 16)
            let iv = (0..<16).map { UInt8(truncatingIfNeeded: $0 * 7 + headerEnd) }
            var ciphertext = [UInt8](repeating: 0, count: plaintext.count)
            var written = 0
            let status = CCCrypt(
                CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(0),
                [UInt8](keys.encryptionKey), keys.encryptionKey.count, iv,
                plaintext, plaintext.count, &ciphertext, ciphertext.count, &written
            )
            XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
            XCTAssertEqual(written, plaintext.count)
            return Data(iv + ciphertext) + block.dropFirst(headerEnd)
        }

        func volume(main: Data, blocks: [Data], endFlags: UInt8) throws -> Data {
            try ([main] + blocks + [RAR5TestSupport.block(type: 5, specific: [endFlags])])
                .reduce(into: RARVolumeLocatorErrorIdentityTests.signature + envelope) { $0 += try encrypt($1) }
        }
    }

    // MARK: - Opening

    private struct Configuration: CustomStringConvertible {
        let latency: InputLatency
        let quickOpen: RAR5QuickOpenPolicy
        let recovers: Bool

        static let all: [Configuration] = [InputLatency.low, .high].flatMap { latency in
            [RAR5QuickOpenPolicy.never, .always].flatMap { quickOpen in
                [false, true].map { Configuration(latency: latency, quickOpen: quickOpen, recovers: $0) }
            }
        }

        func options(password: String? = nil, limits: ReadLimits = ReadLimits()) -> ReaderOptions {
            var options = ReaderOptions(
                limits: limits, password: password, recoverDamagedArchives: recovers, decodeThreads: 1
            )
            options.inputLatency = latency
            options.rar5QuickOpenPolicy = quickOpen
            return options
        }

        var description: String { "latency \(latency), quick open \(quickOpen), recovery \(recovers)" }
    }

    /// Writes the volumes as set.part1.rar, set.part2.rar... and hands out the first one's URL.
    private func withVolumeSet(_ volumes: [Data], _ body: (URL) throws -> Void) throws {
        let directory = try TestFixtures.makeTemporaryDirectory(label: "rar-locator-errors")
        defer { try? FileManager.default.removeItem(at: directory) }
        for (index, volume) in volumes.enumerated() {
            try volume.write(to: directory.appendingPathComponent("set.part\(index + 1).rar"))
        }
        try body(directory.appendingPathComponent("set.part1.rar"))
    }

    private func assertContinuation(
        _ continuation: Data, after first: Data = RARVolumeLocatorErrorIdentityTests.firstVolume, password: String? = nil,
        limits: ReadLimits = ReadLimits(), fails expected: KaitoError, _ message: String, line: UInt = #line
    ) throws {
        try withVolumeSet([first, continuation]) { url in
            for configuration in Configuration.all {
                XCTAssertThrowsError(
                    try ArchiveReader.open(url: url, options: configuration.options(password: password, limits: limits)),
                    "\(message), \(configuration)", line: line
                ) { XCTAssertEqual($0 as? KaitoError, expected, "\(message), \(configuration)", line: line) }
            }
        }
    }

    private func assertOpens(
        _ continuation: Data, after first: Data = RARVolumeLocatorErrorIdentityTests.firstVolume,
        password: String? = nil, _ message: String, line: UInt = #line
    ) throws {
        try withVolumeSet([first, continuation]) { url in
            for configuration in Configuration.all {
                let reader = try ArchiveReader.open(url: url, options: configuration.options(password: password))
                XCTAssertEqual(reader.entries.map(\.name), ["split.bin"], "\(message), \(configuration)", line: line)
                XCTAssertEqual(
                    try reader.read(reader.entries[0]), Self.firstPayload + Self.lastPayload,
                    "\(message), \(configuration)", line: line
                )
            }
        }
    }

    // MARK: - RAR5 continuation volumes

    func testContinuationSignatureErrors() throws {
        let intact = Self.signature + Self.continuationHeader + Self.tail
        try assertOpens(intact, "intact")
        for position in 0..<Self.signature.count {
            try assertContinuation(
                Self.flipping(intact, at: position), fails: .malformed("RAR5 volume signature mismatch"),
                "signature byte \(position)"
            )
            try assertContinuation(intact.prefix(position), fails: .truncated, "\(position) bytes")
        }
    }

    func testContinuationCutInsideItsFirstHeaderIsTruncated() throws {
        let intact = Self.signature + Self.continuationHeader + Self.tail
        for count in Self.signature.count...(Self.signature.count + Self.continuationHeader.count) {
            try assertContinuation(intact.prefix(count), fails: .truncated, "\(count) bytes")
        }
        // The declared size is compared with the rest of the volume before the CRC.
        let declared = Self.rawHeader(sizeField: [0x7f], body: [1, 0, 3, 1])
        try assertContinuation(Self.signature + declared, fails: .truncated, "size past the end")
    }

    func testContinuationHeaderCRCErrorIsTheLocators() throws {
        let intact = Self.signature + Self.continuationHeader + Self.tail
        let sizeField = Self.signature.count + 4
        let end = Self.signature.count + Self.continuationHeader.count
        for position in Self.signature.count..<end where position != sizeField {
            try assertContinuation(
                Self.flipping(intact, at: position), fails: .malformed("RAR5 volume main header CRC mismatch"),
                "header byte \(position)"
            )
        }
    }

    func testContinuationHeaderSizeErrors() throws {
        let body: [UInt8] = [1, 0, 3, 1]
        let cases: [(String, [UInt8], [UInt8], KaitoError)] = [
            ("four size bytes", [0x84, 0x80, 0x80, 0], body, .malformed("RAR5 header-size vint exceeds 3 bytes")),
            ("eleven size bytes", [UInt8](repeating: 0x80, count: 10) + [0], body, .malformed("RAR vint exceeds 10 bytes")),
            ("size zero", [0], [], .malformed("RAR5 header size is too small")),
            ("size one", [1], [1], .malformed("RAR5 header size is too small")),
            ("no archive flags", [2], [1, 0], .truncated),
            ("no volume number", [3], [1, 0, 3], .truncated),
        ]
        for (name, sizeField, body, expected) in cases {
            try assertContinuation(
                Self.signature + Self.rawHeader(sizeField: sizeField, body: body) + Self.tail, fails: expected, name
            )
        }
    }

    func testContinuationHeaderPastTheMetadataLimit() throws {
        var limits = ReadLimits()
        limits.maxMetadataSize = 64
        // The unknown extra record makes the body 107 bytes long.
        let long = Self.main(flags: 3, number: 1, extra: RAR5TestSupport.extraRecord(
            type: 0x20, payload: [UInt8](repeating: 0x5a, count: 100)
        ))
        let expected = KaitoError.limitExceeded("size 107 exceeds limit 64")
        try assertOpens(Self.signature + long + Self.tail, "default limit")
        try assertContinuation(Self.signature + long + Self.tail, limits: limits, fails: expected, "over the limit")
        // The limit is checked before the length of the volume and before the CRC.
        try assertContinuation(Self.signature + long.prefix(20), limits: limits, fails: expected, "cut")
        try assertContinuation(
            Self.flipping(Self.signature + long, at: 8), limits: limits, fails: expected, "wrong CRC"
        )
    }

    /// The limit also bounds the read-ahead, down to one byte at a time.
    func testLocatorAppliesTheSmallestMetadataLimits() throws {
        let intact = Self.signature + Self.continuationHeader + Self.tail
        try withVolumeSet([Self.firstVolume, intact]) { url in
            for limit in UInt64(0)...8 {
                let locator: RARVolumeLocator
                do {
                    locator = try RARVolumeLocator(firstVolumeURL: url, naming: .rar5, maxMetadataSize: limit)
                    XCTAssertGreaterThanOrEqual(limit, 3)
                } catch {
                    XCTAssertEqual(error as? KaitoError, .limitExceeded("size 3 exceeds limit \(limit)"))
                    XCTAssertLessThan(limit, 3)
                    continue
                }
                if limit == 3 {
                    XCTAssertThrowsError(try locator.locate(volumeNumber: 1)) {
                        XCTAssertEqual($0 as? KaitoError, .limitExceeded("size 4 exceeds limit 3"))
                    }
                } else {
                    XCTAssertEqual(try locator.locate(volumeNumber: 1).number, 1)
                }
            }
        }
    }

    func testContinuationWithAnotherFirstBlockOrVolumeNumber() throws {
        let notFirst = KaitoError.malformed("RAR5 volume does not start with a main header")
        let notVolume = KaitoError.malformed("RAR5 continuation is not marked as a volume")
        func number(_ value: UInt64) -> KaitoError {
            .malformed("RAR5 volume number \(value) does not match expected 1")
        }
        let cases: [(String, Data, KaitoError)] = [
            ("file block first", Data(), notFirst),
            ("end block first", RAR5TestSupport.block(type: 5, specific: [0]), notFirst),
            ("service block first", RAR5TestSupport.block(type: 3, specific: [0]), notFirst),
            ("skippable block first", RAR5TestSupport.block(type: 9, flags: 4, specific: []) + Self.continuationHeader, notFirst),
            ("not a volume", Self.main(flags: 0), notVolume),
            ("number without the volume flag", Self.main(flags: 2, number: 1), notVolume),
            ("no number", Self.main(flags: 1), number(0)),
            ("number zero", Self.main(flags: 3, number: 0), number(0)),
            ("number two", Self.main(flags: 3, number: 2), number(2)),
            ("largest number", Self.main(flags: 3, number: .max), number(.max)),
            // The locator leaves these to the parser.
            ("trailing field", Self.main(flags: 3, number: 1, trailing: [0]), .malformed("RAR5 main header has trailing fields")),
            ("data area", Self.main(flags: 3, number: 1, data: Data([0])), .malformed("RAR5 main header has a data area")),
            ("solid flag", Self.main(flags: 7, number: 1), .malformed("RAR5 solid archive flag changes between volumes")),
        ]
        for (name, header, expected) in cases {
            try assertContinuation(Self.signature + header + Self.tail, fails: expected, name)
        }
    }

    /// Malformed envelopes that are reported the same way whatever the first volume looks like.
    private func malformedEnvelopes(_ encryption: HeaderEncryption) -> [(String, Data, KaitoError)] {
        let trailing = KaitoError.malformed("RAR5 archive encryption header has trailing fields")
        return [
            ("common flags", encryption.makeEnvelope(headerFlags: 4),
             .malformed("RAR5 archive encryption header has invalid common flags")),
            ("version", encryption.makeEnvelope(version: 1), .unsupportedMethod("RAR5 archive encryption version 1")),
            ("flags", encryption.makeEnvelope(flags: 0x12), .unsupportedMethod("RAR5 archive encryption flags 0x12")),
            ("short salt", RAR5TestSupport.block(type: 4, specific: [0, 0, 0, 1, 2, 3]), .truncated),
            ("missing password check", RAR5TestSupport.block(type: 4, specific: [0, 1, 0] + encryption.salt), .truncated),
            ("undeclared password check", encryption.makeEnvelope(flags: 0), trailing),
            ("trailing byte", encryption.makeEnvelope(trailing: [0]), trailing),
            ("CRC", Self.flipping(encryption.envelope, at: 0), .malformed("RAR5 volume main header CRC mismatch")),
            ("cut", encryption.envelope.prefix(20), .truncated),
        ]
    }

    func testEncryptedContinuationOfAPlainVolume() throws {
        let encryption = try HeaderEncryption()
        for (name, envelope, expected) in malformedEnvelopes(encryption) {
            try assertContinuation(Self.signature + envelope, fails: expected, name)
        }
        // Neither the password nor the KDF count matters before the mode is compared.
        let changed = KaitoError.malformed("RAR5 header encryption mode changes between volumes")
        for count in [0, 24, 255] as [UInt8] {
            try assertContinuation(Self.signature + encryption.makeEnvelope(count: count), fails: changed, "KDF count \(count)")
        }
    }

    func testContinuationOfAnEncryptedVolume() throws {
        let password = HeaderEncryption.password
        for hasPasswordCheck in [true, false] {
            let encryption = try HeaderEncryption(hasPasswordCheck: hasPasswordCheck)
            let first = try encryption.volume(main: Self.main(flags: 1), blocks: [Self.firstPart], endFlags: 1)
            func continuation(_ main: Data) throws -> Data {
                try encryption.volume(main: main, blocks: [Self.lastPart], endFlags: 0)
            }
            let intact = try continuation(Self.continuationHeader)
            try assertOpens(intact, after: first, password: password, "intact, check \(hasPasswordCheck)")
            for (name, envelope, expected) in malformedEnvelopes(encryption) where hasPasswordCheck {
                try assertContinuation(Self.signature + envelope, after: first, password: password, fails: expected, name)
            }

            // The locator sees only the envelope. The parser and the publisher check the main header.
            let mainOffset = Self.signature.count + encryption.envelope.count
            let cases: [(String, Data, KaitoError)] = [
                ("plain volume", Self.signature + Self.continuationHeader + Self.tail,
                 .malformed("RAR5 header encryption mode changes between volumes")),
                ("KDF count", Self.signature + encryption.makeEnvelope(count: 25), .unsupportedMethod("RAR5 KDF count 25")),
                ("number two", try continuation(Self.main(flags: 3, number: 2)),
                 .malformed("RAR5 volume number 2 does not match expected 1")),
                ("no number", try continuation(Self.main(flags: 1)),
                 .malformed("RAR5 volume number 0 does not match expected 1")),
                ("not a volume", try continuation(Self.main(flags: 0)),
                 .malformed("RAR5 continuation is not marked as a volume")),
                ("envelope only", intact.prefix(mainOffset), .malformed("RAR5 main header is missing")),
                ("cut main header", intact.prefix(mainOffset + 20), hasPasswordCheck ? .truncated : .wrongPassword),
                // Changes the CRC field of the first plaintext block and nothing else.
                ("main header CRC", Self.flipping(intact, at: mainOffset), hasPasswordCheck
                    ? .malformed("RAR5 encrypted header CRC mismatch at offset \(mainOffset)") : .wrongPassword),
            ]
            for (name, volume, expected) in cases {
                try assertContinuation(
                    volume, after: first, password: password, fails: expected, "\(name), check \(hasPasswordCheck)"
                )
            }
        }
    }

    /// Main headers around and past one read-ahead window of the parser (16 KiB) and of a ByteReader (256 KiB).
    func testLongContinuationHeaders() throws {
        let window = 16 * 1_024
        for payload in [window - 40, window - 24, window - 23, window - 22, window - 21, window - 20, window - 8, window,
                        3 * window, 256 * 1_024 + 5] {
            let header = Self.main(flags: 3, number: 1, extra: RAR5TestSupport.extraRecord(
                type: 0x20, payload: [UInt8](repeating: 0x5a, count: payload)
            ))
            let volume = Self.signature + header + Self.tail
            try assertOpens(volume, "payload \(payload)")
            try assertContinuation(
                Self.flipping(volume, at: Self.signature.count + header.count - 1),
                fails: .malformed("RAR5 volume main header CRC mismatch"), "payload \(payload)"
            )
            try assertContinuation(
                volume.prefix(Self.signature.count + header.count - 1), fails: .truncated, "payload \(payload)"
            )
        }
    }

    // MARK: - RAR5 first volumes

    /// The locator checks the first volume after the parser accepted it, so only what the parser allows
    /// and the locator does not can still fail there.
    func testFirstVolumeErrorsAfterTheParser() throws {
        let skippable = RAR5TestSupport.block(type: 9, flags: 4, specific: [])
        let first = Self.signature + skippable + Self.main(flags: 1) + Self.firstPart
            + RAR5TestSupport.block(type: 5, specific: [1])
        try assertContinuation(
            Self.signature + Self.continuationHeader + Self.tail, after: first,
            fails: .malformed("RAR5 volume does not start with a main header"), "skippable block"
        )
        XCTAssertEqual(try ArchiveReader.open(data: first).entries.map(\.name), ["split.bin"])
    }

    /// RAR5VolumeParser itself refuses a numbered first volume on every path that can return a state:
    /// plain, quick open, encrypted headers, recovery. Nothing after it has to look at the number again.
    func testParserRejectsANumberedFirstVolumeOnEveryPath() throws {
        let blocks = [Self.firstPart]
        func plain(_ main: Data) -> Data {
            blocks.reduce(Self.signature + main, +) + RAR5TestSupport.block(type: 5, specific: [0])
        }
        let checked = try HeaderEncryption(), unchecked = try HeaderEncryption(hasPasswordCheck: false)
        let paths: [(String, (UInt64, UInt64?) throws -> Data)] = [
            ("plain", { plain(Self.main(flags: $0, number: $1)) }),
            ("skippable block first", {
                Self.signature + RAR5TestSupport.block(type: 9, flags: 4, specific: [])
                    + plain(Self.main(flags: $0, number: $1)).dropFirst(Self.signature.count)
            }),
            ("cut after the main header", { Self.signature + Self.main(flags: $0, number: $1) }),
            ("cut inside a file header", { plain(Self.main(flags: $0, number: $1)).prefix(30) }),
            ("quick open", {
                try RAR5QuickOpenTestSupport.fixture(mainFlags: $0, volumeNumber: $1).data()
            }),
            ("encrypted", { try checked.volume(main: Self.main(flags: $0, number: $1), blocks: blocks, endFlags: 0) }),
            ("encrypted without a password check", {
                try unchecked.volume(main: Self.main(flags: $0, number: $1), blocks: blocks, endFlags: 0)
            }),
        ]
        func parse(_ data: Data, _ options: ReaderOptions) throws -> RAR5VolumeParseState {
            var password = options.password
            var budget = RAR5HeaderKDFWorkBudget(limit: options.limits.maxRAR5HeaderKDFWork)
            return try RAR5VolumeParser.parseVolume(
                source: DataByteSource(data: data), volumeNumber: 0, options: options, password: &password,
                keyCache: RAR5KeyCache(), expectedHeaderEncryption: nil, headerKDFBudget: &budget
            )
        }
        for (name, build) in paths {
            for configuration in Configuration.all {
                let options = configuration.options(password: HeaderEncryption.password)
                let label = "\(name), \(configuration)"
                for (flags, number, expected) in [
                    (3, 1, .malformed("RAR5 volume number 1 does not match expected 0")),
                    (3, .max, .malformed("RAR5 volume number \(UInt64.max) does not match expected 0")),
                    (3, 0, .malformed("RAR5 first volume has an explicit volume number")),
                    (7, 0, .malformed("RAR5 first volume has an explicit volume number")),
                    (2, 0, .malformed("RAR5 non-volume has a volume number")),
                    (2, 1, .malformed("RAR5 non-volume has a volume number")),
                ] as [(UInt64, UInt64, KaitoError)] {
                    let data = try build(flags, number)
                    XCTAssertThrowsError(try parse(data, options), "\(label), \(flags) \(number)") {
                        XCTAssertEqual($0 as? KaitoError, expected, "\(label), \(flags) \(number)")
                    }
                    XCTAssertThrowsError(try ArchiveReader.open(data: data, options: options), "\(label), \(flags) \(number)") {
                        XCTAssertEqual($0 as? KaitoError, expected, "\(label), \(flags) \(number)")
                    }
                }
                // The same volume without a number is accepted, and its state says so.
                guard !name.hasPrefix("cut") || configuration.recovers else { continue }
                let state = try parse(build(1, nil), options)
                XCTAssertTrue(state.sawMainHeader, label)
                XCTAssertEqual(state.volumeNumber, 0, label)
                XCTAssertFalse(state.archiveFlags.contains(.volumeNumber), label)
                XCTAssertEqual(state.headersEncrypted, name.hasPrefix("encrypted"), label)
                let usesQuickOpen = name == "quick open" && configuration.quickOpen == .always && !configuration.recovers
                XCTAssertEqual(state.pending.contains { $0.headerGuards.contains { $0 != nil } }, usesQuickOpen, label)
            }
        }
        // Without any main header there is no state either, whatever recovery would accept.
        for configuration in Configuration.all {
            XCTAssertThrowsError(try parse(Self.signature, configuration.options())) {
                XCTAssertEqual($0 as? KaitoError, .malformed("RAR5 main header is missing"))
            }
        }
    }

    // MARK: - RAR5 published fields

    /// Twelve kinds of entries, three times over: more kinds than the publisher keeps at once.
    func testPublishedFieldsOfAlternatingEntries() throws {
        let digest = (0..<32).map { UInt8(truncatingIfNeeded: $0 * 9) }
        let digits = digest.map { String(format: "%02x", $0) }.joined()
        var blocks: [Data] = []
        var expected: [[String: String]] = []
        for index in 0..<36 {
            let kind = index % 12
            let method = kind % 6, exponent = kind % 4
            let compression = UInt64(method << 7 | exponent << 10)
            let isUnix = kind % 2 == 1
            let attributes: UInt64 = isUnix ? 0o100_644 : 0x20
            let hasHash = kind % 3 == 0
            blocks.append(RAR5TestSupport.storedFile(
                name: "\(index).bin", contents: Data([UInt8(index)]), hostOS: isUnix ? 1 : 0, attributes: attributes,
                compressionInfo: compression, extra: hasHash ? RAR5TestSupport.extraRecord(type: 2, payload: [0] + digest) : []
            ))
            var fields = [
                "rarVersion": "5", "compressionInfo": "0x" + String(compression, radix: 16), "method": "\(method)",
                "dictionarySize": "\(128 * 1_024 << exponent)", "hostOS": isUnix ? "1" : "0",
                "attributes": isUnix ? "0x81a4" : "0x20", "solid": "false", "splitBefore": "false", "splitAfter": "false",
                "multiVolume": "false", "volumeSegmentCount": "1", "unpackedSizeUnknown": "false", "encryption": "none",
            ]
            if hasHash {
                fields["hashType"] = "BLAKE2sp"
                fields["hash"] = digits
            }
            expected.append(fields)
        }
        let reader = try ArchiveReader.open(data: RAR5TestSupport.archive(blocks: blocks))
        XCTAssertEqual(reader.entries.map(\.formatSpecific), expected)
    }

    // MARK: - RAR 1.3-4.x locators

    private static let rar4Signature = Data(RAR4Reader.signature)
    private static let rar13Signature = Data(RAR13Reader.signature)

    private func withDirectory(_ files: [String: Data], _ body: (URL) throws -> Void) throws {
        let directory = try TestFixtures.makeTemporaryDirectory(label: "rar-old-volumes")
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, data) in files { try data.write(to: directory.appendingPathComponent(name)) }
        try body(directory)
    }

    /// Locates one volume of an old-numbered set through the locator of either format.
    private func locateOld(
        rar13: Bool, _ first: URL, volumeNumber: UInt64, maxVolumeCount: Int = .max
    ) throws -> RARLocatedVolume {
        guard rar13 else {
            return try RARVolumeLocator(firstVolumeURL: first, naming: .rar4Old, maxVolumeCount: maxVolumeCount)
                .locate(volumeNumber: volumeNumber)
        }
        return try RAR13VolumeLocator(
            firstVolumeURL: first, firstVolumeSource: FileByteSource(url: first), firstVolumeDirectory: nil,
            firstVolumeIdentitySource: nil, firstVolumeSignatureOffset: 0, maxVolumeCount: maxVolumeCount
        ).locate(volumeNumber: volumeNumber)
    }

    func testOldVolumeNamesOfBothLocators() throws {
        let names: [(UInt64, String)] = [
            (1, "r00"), (2, "r01"), (10, "r09"), (11, "r10"), (100, "r99"), (101, "s00"), (200, "s99"),
            (201, "t00"), (801, "z00"), (810, "z09"), (900, "z99"),
        ]
        for rar13 in [false, true] {
            let signature = rar13 ? Self.rar13Signature : Self.rar4Signature
            let label = rar13 ? "RAR1.3" : "RAR4"
            for first in ["set.rar", "Two.Dots.RAR", "sfx.exe"] {
                let stem = String(first.dropLast(4))
                var files = [first: signature]
                for (_, suffix) in names { files[stem + "." + suffix] = signature }
                try withDirectory(files) { directory in
                    let url = directory.appendingPathComponent(first)
                    for (number, suffix) in names {
                        let located = try locateOld(rar13: rar13, url, volumeNumber: number)
                        XCTAssertEqual(located.url?.lastPathComponent, stem + "." + suffix, "\(label) \(number)")
                        XCTAssertEqual(located.number, number)
                    }
                    let tooLarge = rar13 ? "RAR1.3 volume number is too large" : "RAR4 old volume number is too large"
                    for number in [901, 902, 1_000, 25_701, UInt64(Int.max) - 1] as [UInt64] {
                        XCTAssertThrowsError(try locateOld(rar13: rar13, url, volumeNumber: number)) {
                            XCTAssertEqual($0 as? KaitoError, .limitExceeded(tooLarge), "\(label) \(number)")
                        }
                    }
                    // The configured count comes before the name.
                    XCTAssertThrowsError(try locateOld(rar13: rar13, url, volumeNumber: 901, maxVolumeCount: 901)) {
                        XCTAssertEqual($0 as? KaitoError, .limitExceeded("\(label) volume count"))
                    }
                }
            }
        }
    }

    func testOldVolumeErrorsOfBothLocators() throws {
        for rar13 in [false, true] {
            let signature = rar13 ? Self.rar13Signature : Self.rar4Signature
            let mismatch = KaitoError.malformed(
                rar13 ? "RAR1.3 continuation volume signature" : "RAR4 volume signature mismatch"
            )
            var cases: [(Data, KaitoError)] = [(Data(repeating: 0, count: 64), mismatch)]
            for position in 0..<signature.count {
                cases.append((Self.flipping(signature + Data(repeating: 0, count: 9), at: position), mismatch))
                cases.append((signature.prefix(position), .truncated))
            }
            for (data, expected) in cases {
                try withDirectory(["set.rar": signature, "set.r00": data]) { directory in
                    let url = directory.appendingPathComponent("set.rar")
                    XCTAssertThrowsError(try locateOld(rar13: rar13, url, volumeNumber: 1)) {
                        XCTAssertEqual($0 as? KaitoError, expected, "\(rar13) \(data.count) bytes")
                    }
                    XCTAssertThrowsError(try locateOld(rar13: rar13, url, volumeNumber: 2)) {
                        XCTAssertEqual($0 as? KaitoError, .truncated, "missing volume")
                    }
                }
            }
            // The extension of the first volume comes before the range of the number.
            let notRAR = KaitoError.malformed(
                rar13 ? "RAR1.3 old-numbered first volume is not .rar" : "RAR4 old-numbered first volume is not .rar"
            )
            for name in ["set.dat", "set.r00", "set"] {
                try withDirectory([name: signature]) { directory in
                    for number in [1, 901] as [UInt64] {
                        XCTAssertThrowsError(try locateOld(
                            rar13: rar13, directory.appendingPathComponent(name), volumeNumber: number
                        )) { XCTAssertEqual($0 as? KaitoError, notRAR, "\(name) \(number)") }
                    }
                }
            }
        }
    }

    // MARK: - Reads per volume

    /// Reads of every FileByteSource, by source. The sources are kept so that an identifier is not reused.
    private final class VolumeReads: @unchecked Sendable {
        struct Tally {
            let source: FileByteSource
            var calls = 0
            var bytes = 0
        }
        private let lock = NSLock()
        private var stored: [Tally] = []
        var tallies: [Tally] { lock.withLock { stored } }

        func record(_ source: FileByteSource, _ count: Int) {
            lock.withLock {
                let index = stored.firstIndex { $0.source === source } ?? stored.endIndex
                if index == stored.endIndex { stored.append(Tally(source: source)) }
                stored[index].calls += 1
                stored[index].bytes += count
            }
        }
    }

    /// The parts of one stored file, each longer than the 256 KiB of a default ByteReader.
    private static func storedVolumeSet(count: Int, partSize: Int) -> (volumes: [Data], contents: Data) {
        let contents = RAR5TestSupport.deterministicPayload(count: count * partSize, seed: 0x32)
        let volumes = (0..<count).map { index in
            let isLast = index == count - 1
            let part = contents.subdata(in: (index * partSize)..<((index + 1) * partSize))
            return RAR5TestSupport.archive(
                mainFlags: index == 0 ? 1 : 3, mainVolumeNumber: UInt64(index), endFlags: isLast ? 0 : 1,
                blocks: [RAR5TestSupport.storedFile(
                    name: "split.bin", contents: part, unpackedSize: UInt64(contents.count),
                    dataCRC32: isLast ? CRC32.checksum(contents) : nil,
                    headerFlags: (index == 0 ? 0 : 0x0008) | (isLast ? 0 : 0x0010)
                )]
            )
        }
        return (volumes, contents)
    }

    /// The locator opens continuation volumes itself, so the reads are counted at FileByteSource.
    func testReadsPerContinuationVolume() throws {
        let set = Self.storedVolumeSet(count: 20, partSize: 300 * 1_024)
        try withVolumeSet(set.volumes) { url in
            // The locator reads one window of 16 KiB. The parser then reads its own, or the whole small volume
            // where every call is slow.
            let budgets = [
                (.low, 4, 48 * 1_024), (.high, 3, set.volumes[1].count + 32 * 1_024),
            ] as [(InputLatency, Int, Int)]
            for (latency, maximumCalls, maximumBytes) in budgets {
                let reads = VolumeReads()
                let opened = try FileByteSource.openAnchored(url: url)
                var options = ReaderOptions(decodeThreads: 1)
                options.inputLatency = latency
                let reader = try FileByteSource.$testingDidRead.withValue({ source, _, count in
                    reads.record(source, count)
                }) {
                    try RAR5Reader(
                        source: opened.source, options: options, sourceURL: url, sourceDirectoryAnchor: opened.directory
                    )
                }
                let continuations = reads.tallies.filter { $0.source !== opened.source }
                XCTAssertEqual(continuations.count, 19)
                print("KAITOKIT-PROBE\trar5-volume-reads\t\(latency)\tcalls\t\(continuations.map(\.calls))"
                    + "\tbytes\t\(continuations.map(\.bytes))")
                for tally in continuations {
                    XCTAssertLessThanOrEqual(tally.calls, maximumCalls, "\(latency)")
                    XCTAssertLessThanOrEqual(tally.bytes, maximumBytes, "\(latency)")
                }
                XCTAssertEqual(reader.entries.map(\.uncompressedSize), [UInt64(set.contents.count)])
                XCTAssertTrue(
                    try reader.stream(for: reader.entries[0], limits: ReadLimits()).readAll() == set.contents
                )
            }
        }
    }
}
