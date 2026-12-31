import Foundation
@testable import KaitoKit
import XCTest

// Provenance:
// - Headers use RAR4BuilderTestCase. The bit grammar of the synthetic streams
//   and the two fingerprint-only filter programs follow KaitoKit's own
//   RAR4PrefetchTests, RAR29R1Tests and RAR4SmallDictionarySolidTests.
// - Writer-made streams are the checked-in rar4, rar15 and rar20 fixtures.
// - Every expected output is the serial decoder's, or is computed byte by byte
//   while a stream is built.
// No unrar, 7-Zip, XADMaster, or The Unarchiver source was used.

/// What the shared RAR4 paths must keep: the solid groups of every unpack
/// version, the independent members of one prefetch batch, and the listing.
final class RAR4PrefetchStateReuseTests: RAR4BuilderTestCase {
    /// Bytes delivered before the end or the error, and the error itself.
    private struct Outcome: Equatable, CustomStringConvertible {
        var bytes = Data()
        var error: KaitoError?
        var description: String { "\(bytes.count) bytes, \(error.map { "\($0)" } ?? "no error")" }
    }

    private func outcome(_ reader: ArchiveReader, _ index: Int, bufferSize: Int = 4_099) throws -> Outcome {
        var result = Outcome()
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        do {
            let stream = try reader.stream(reader.entries[index])
            while true {
                let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
                if count == 0 { break }
                result.bytes.append(contentsOf: buffer[..<count])
            }
        } catch {
            result.error = try XCTUnwrap(error as? KaitoError, "\(error)")
        }
        return result
    }

    private struct Header {
        var name = "member.bin"
        var packed = Data([0])
        var unpackedSize = 1
        var crc32: UInt32 = 0
        var version: UInt8 = 29
        var method: UInt8 = 0x33
        var hostOS: UInt8 = 2
        var attributes: UInt32 = 0x20
        var flags: UInt16 = 0
        var salt: [UInt8] = []
    }

    private func bytes(of header: Header) -> Data {
        var fields: [UInt8] = []
        fields.appendLittleEndian(UInt32(header.packed.count))
        fields.appendLittleEndian(UInt32(header.unpackedSize))
        fields.append(header.hostOS)
        fields.appendLittleEndian(header.crc32)
        fields.appendLittleEndian(UInt32(0))
        fields.append(header.version)
        fields.append(header.method)
        fields.appendLittleEndian(UInt16(header.name.utf8.count))
        fields.appendLittleEndian(header.attributes)
        fields.append(contentsOf: header.name.utf8)
        fields.append(contentsOf: header.salt)
        let flags = header.flags | RAR4FileFlag.additionalSize | (header.salt.isEmpty ? 0 : RAR4FileFlag.salt)
        return Data(makeHeader(type: RAR4HeaderType.file.rawValue, flags: flags, fields: fields)) + header.packed
    }

    private func archive(_ members: [Data], mainFlags: UInt16 = 0) -> Data {
        var result = Data(RAR4Reader.signature) + Data(makeMainHeader(flags: mainFlags))
        for member in members { result.append(member) }
        result.append(contentsOf: makeHeader(type: RAR4HeaderType.end.rawValue, flags: 0, fields: []))
        return result
    }

    private struct FixtureMember {
        let header: Data
        let packed: Data
        let contents: Data
        let dictionaryFlags: UInt16
    }

    /// The members of a checked-in fixture with the bytes the serial reader gives them.
    private func fixtureMembers(_ name: String) throws -> [FixtureMember] {
        let data = try TestFixtures.base64(name)
        let reader = try ArchiveReader.open(data: data, options: ReaderOptions(decodeThreads: 1))
        return try reader.entries.map { entry in
            let start = try XCTUnwrap(entry.formatSpecific["headerOffset"].flatMap(Int.init))
            let end = start + Int(data[start + 5]) + Int(data[start + 6]) << 8
            let packedSize = try XCTUnwrap(entry.compressedSize.flatMap(Int.init(exactly:)))
            return FixtureMember(
                header: data.subdata(in: start..<end), packed: data.subdata(in: end..<(end + packedSize)),
                contents: try reader.read(entry),
                dictionaryFlags: UInt16(data[start + 3]) & RAR4FileFlag.dictionaryMask
            )
        }
    }

    /// Rewrites header bytes and the header CRC16 that covers them.
    private func rewriting(_ header: Data, _ change: (inout [UInt8]) -> Void) -> Data {
        var bytes = [UInt8](header)
        change(&bytes)
        let checksum = CRC32.checksum(Array(bytes[2...]))
        bytes[0] = UInt8(truncatingIfNeeded: checksum)
        bytes[1] = UInt8(truncatingIfNeeded: checksum >> 8)
        return Data(bytes)
    }

    // MARK: - Solid groups of every unpack version

    /// The first header leads the group and the others continue it.
    private func solidGroup(_ headers: [Header]) -> Data {
        archive(headers.enumerated().map { index, header in
            var header = header
            header.name = "member-\(index).bin"
            if index > 0 { header.flags |= RAR4FileFlag.solid }
            return bytes(of: header)
        }, mainFlags: RAR4MainFlag.solid)
    }

    private func assertGroup(
        _ headers: [Header], fails expected: KaitoError, _ message: String, line: UInt = #line
    ) throws {
        let reader = try ArchiveReader.open(data: solidGroup(headers))
        XCTAssertEqual(reader.entries.map(\.solidGroup), headers.map { _ in 0 }, message, line: line)
        // A rejected group is validated again, not remembered as a coordinator.
        for _ in 0..<2 {
            XCTAssertEqual(try outcome(reader, 0), Outcome(error: expected), message, line: line)
        }
    }

    func testSolidGroupValidationOrderForEveryUnpackVersion() throws {
        let stored = KaitoError.unsupportedMethod("RAR4 solid group containing a stored entry")
        let dictionary = KaitoError.malformed("RAR4 solid dictionary size changes within a group")
        let split = KaitoError.unsupportedMethod("multi-volume from Data")
        for (version, checksDictionary) in [(15, true), (20, false), (26, false), (29, true)] as [(UInt8, Bool)] {
            let lead = Header(version: version)
            var member = Header(
                version: 99, method: 0x36, flags: 0x0040 | RAR4FileFlag.splitAfter
            )
            try assertGroup([lead, member], fails: stored, "method, version \(version)")
            member.method = 0x33
            try assertGroup([lead, member], fails: .unsupportedMethod("RAR4 solid unpack version 99"),
                            "version, version \(version)")
            member.version = version
            try assertGroup([lead, member], fails: checksDictionary ? dictionary : split,
                            "dictionary, version \(version)")
            member.flags = RAR4FileFlag.splitAfter
            try assertGroup([lead, member], fails: split, "split, version \(version)")
            // Members are checked in archive order, every rule at each member.
            try assertGroup([lead, member, Header(version: version, method: 0x36)], fails: split,
                            "member order, version \(version)")
            try assertGroup([Header(version: version, method: 0x36), lead], fails: stored,
                            "leader, version \(version)")

            let url = try TestFixtures.makeTemporaryDirectory(label: "rar4-solid-rules")
            defer { try? FileManager.default.removeItem(at: url) }
            let file = url.appendingPathComponent("group.rar")
            try solidGroup([lead, member]).write(to: file)
            let reader = try ArchiveReader.open(url: file)
            XCTAssertEqual(try outcome(reader, 0), Outcome(error: .truncated), "split file, version \(version)")
        }
    }

    func testSolidGroupRejectsMembersOfAnotherUnpackVersionFamily() throws {
        for (leader, other) in [(15, 20), (15, 29), (20, 15), (20, 29), (26, 15), (26, 29),
                                (29, 15), (29, 20), (29, 26), (36, 36), (36, 15)] as [(UInt8, UInt8)] {
            // An unknown leader takes the version-29 rules and fails on itself.
            let rejected = leader == 36 ? leader : other
            try assertGroup([Header(version: leader), Header(version: other)],
                            fails: .unsupportedMethod("RAR4 solid unpack version \(rejected)"),
                            "\(leader) then \(other)")
        }
    }

    func testEncryptedSolidMembersKeepTheirErrorsForEveryUnpackVersion() throws {
        for version in [15, 20, 26, 29] as [UInt8] {
            var header = Header(
                packed: Data(repeating: 0x5a, count: 16), unpackedSize: 64, version: version,
                flags: RAR4FileFlag.encrypted
            )
            func result(password: String?) throws -> Outcome {
                let reader = try ArchiveReader.open(
                    data: solidGroup([header, header]), options: ReaderOptions(password: password)
                )
                return try outcome(reader, 1, bufferSize: 7)
            }
            XCTAssertEqual(try result(password: nil), Outcome(error: .passwordRequired), "version \(version)")
            XCTAssertEqual(try result(password: "pw"), Outcome(
                error: .unsupportedMethod("RAR4 encrypted file data without a RAR3 salt")
            ), "version \(version)")
            // Garbage plaintext is a wrong password, wherever the decoder notices it.
            for salt in [[1, 2, 3, 4, 5, 6, 7, 8], [8, 7, 6, 5, 4, 3, 2, 1]] as [[UInt8]] {
                header.salt = salt
                XCTAssertEqual(try result(password: "pw").error, .wrongPassword, "version \(version), salt \(salt)")
            }
        }
    }

    /// RAR 2.x windows have one size, so only versions 15 and 29 compare the
    /// declared dictionaries; versions 20 and 26 may share a group.
    func testSolidDictionaryDeclarationMayChangeOnlyForVersions20And26() throws {
        func patched(_ fixture: String, _ change: (inout [UInt8]) -> Void) throws -> (reader: ArchiveReader, contents: [Data]) {
            let members = try fixtureMembers(fixture)
            XCTAssertEqual(members.count, 2)
            let reader = try ArchiveReader.open(data: archive([
                members[0].header + members[0].packed, rewriting(members[1].header, change) + members[1].packed,
            ], mainFlags: RAR4MainFlag.solid))
            XCTAssertEqual(reader.entries.map(\.solidGroup), [0, 0])
            return (reader, members.map(\.contents))
        }
        for change in [{ $0[3] ^= 0x20 }, { $0[24] = 26 }, { $0[3] ^= 0x20; $0[24] = 26 }] as [(inout [UInt8]) -> Void] {
            let (reader, contents) = try patched("rar20/solid.rar", change)
            for index in [0, 1, 0, 1] {
                XCTAssertEqual(try outcome(reader, index), Outcome(bytes: contents[index]), "entry \(index)")
            }
        }
        for fixture in ["rar15/solid.rar", "rar4/solid_lz_rar300.rar"] {
            let (reader, _) = try patched(fixture) { $0[3] ^= 0x20 }
            for index in [0, 1] {
                XCTAssertEqual(try outcome(reader, index), Outcome(
                    error: .malformed("RAR4 solid dictionary size changes within a group")
                ), "\(fixture) entry \(index)")
            }
        }
    }

    private static let solidFixtures = [
        "rar15/solid.rar", "rar20/solid.rar", "rar4/solid_lz_rar300.rar", "rar4/r0-ppmd-solid.rar",
    ]

    /// One archive with a group of each version: entries 2n and 2n + 1 form group n.
    private func mixedSolidArchive() throws -> (data: Data, contents: [Data]) {
        let members = try Self.solidFixtures.flatMap { try fixtureMembers($0) }
        XCTAssertEqual(members.count, 2 * Self.solidFixtures.count)
        return (archive(members.map { $0.header + $0.packed }, mainFlags: RAR4MainFlag.solid), members.map(\.contents))
    }

    func testSolidGroupsOfDifferentVersionsShareOneActiveCoordinator() throws {
        let (data, contents) = try mixedSolidArchive()
        let stale = KaitoError.malformed("a newer RAR4 solid stream invalidated this stream")
        let reader = try ArchiveReader.open(data: data)
        XCTAssertEqual(reader.entries.map(\.solidGroup), [0, 0, 2, 2, 4, 4, 6, 6])
        let forward = Array(contents.indices)
        for order: [Int] in [forward, forward.reversed(), [1, 3, 5, 7, 0, 2, 4, 6, 7, 1, 6, 3, 5]] {
            for index in order {
                XCTAssertEqual(try outcome(reader, index, bufferSize: 5), Outcome(bytes: contents[index]), "entry \(index)")
            }
        }
        // Opening any other member ends the previous group's stream, whatever
        // the two versions are.
        for first in contents.indices {
            for second in contents.indices where second != first {
                let partial = try reader.stream(reader.entries[first])
                var byte = [UInt8](repeating: 0, count: 1)
                XCTAssertEqual(try byte.withUnsafeMutableBytes { try partial.read(into: $0) }, 1)
                XCTAssertEqual(byte[0], contents[first][contents[first].startIndex])
                XCTAssertEqual(try outcome(reader, second), Outcome(bytes: contents[second]), "\(first) then \(second)")
                XCTAssertThrowsError(try partial.readAll()) { XCTAssertEqual($0 as? KaitoError, stale) }
            }
        }
    }

    func testChangingThePasswordInvalidatesSolidStreamsOfEveryVersion() throws {
        let (data, contents) = try mixedSolidArchive()
        for index in contents.indices {
            let reader = try RAR4Reader(source: DataByteSource(data: data), options: ReaderOptions())
            func partial() throws -> EntryStream {
                let stream = try reader.stream(for: reader.entries[index], limits: ReadLimits())
                var byte = [UInt8](repeating: 0, count: 1)
                XCTAssertEqual(try byte.withUnsafeMutableBytes { try stream.read(into: $0) }, 1)
                return stream
            }
            let kept = try partial()
            reader.setPassword(nil) // unchanged
            XCTAssertEqual(try kept.readAll(), contents[index].dropFirst())
            let dropped = try partial()
            reader.setPassword("password")
            XCTAssertThrowsError(try dropped.readAll()) {
                XCTAssertEqual($0 as? KaitoError, .malformed("a newer RAR4 solid stream invalidated this stream"))
            }
            XCTAssertEqual(try reader.stream(for: reader.entries[index], limits: ReadLimits()).readAll(), contents[index])
        }
    }

    func testSolidHistoryServesEveryVersion() throws {
        let (data, contents) = try mixedSolidArchive()
        let source = CountingByteSource(DataByteSource(data: data))
        var options = ReaderOptions(decodeThreads: 1)
        options.solidHistoryBudget = ParallelDecodeMemoryBudget(capacity: 1 << 20)
        let reader = try ArchiveReader.open(source: source, options: options)
        for group in Self.solidFixtures.indices {
            for index in [2 * group, 2 * group + 1] {
                XCTAssertEqual(try reader.read(reader.entries[index]), contents[index])
            }
            source.reset()
            XCTAssertEqual(try reader.read(reader.entries[2 * group]), contents[2 * group])
            XCTAssertEqual(source.bytesRead, 0, Self.solidFixtures[group])
        }
    }

    // MARK: - Independent members of one prefetch batch

    /// A member of the mixed batch, with what the serial reader makes of it.
    private struct BatchMember {
        let name: String
        let packed: Data
        /// The declared size and CRC-32 are taken from these bytes.
        let contents: Data
        var dictionaryFlags: UInt16 = 0
        /// The error of the serial decoder; nil for an intact member.
        var error: KaitoError?
        /// PPMd is left to the serial decoder even when the member is intact.
        var usesPPMd = false

        var isServed: Bool { error == nil && !usesPPMd }
    }

    /// Two programs with the fingerprints of the stock Delta and E8E9 filters.
    private static let delta: [UInt8] = [UInt8](repeating: 0, count: 23) + [0xE0, 0xD4, 0x13, 0x7F, 0x58, 0]
    private static let e8e9: [UInt8] = [UInt8](repeating: 0, count: 51) + [0x74, 0x9A, 0x98, 0x1D, 0x6B, 0]

    /// What a decoder with its own new state makes of a stream.
    private func decodedAlone(_ packed: Data, size: Int) throws -> Data {
        try drain(RAR29Decoder(
            source: DataByteSource(data: packed), offset: 0, compressedSize: UInt64(packed.count),
            expectedSize: UInt64(size), unpackVersion: 29, method: 0x33, dictionarySize: 4 << 20,
            isSolid: false, limits: ReadLimits()
        ))
    }

    /// Members that leave every kind of decoder state behind, and members that
    /// come out differently, or not at all, when any of it is still there.
    private func mixedBatch() throws -> [BatchMember] {
        var members: [BatchMember] = []
        func add(
            _ name: String, dictionaryFlags: UInt16 = 0, error: KaitoError? = nil,
            _ build: (inout IndependentStream) -> Void
        ) {
            var stream = IndependentStream()
            build(&stream)
            members.append(BatchMember(name: name, packed: Data(stream.packed), contents: Data(stream.output),
                                       dictionaryFlags: dictionaryFlags, error: error))
        }
        func noise(_ count: Int, _ seed: UInt64) -> Data { RAR5TestSupport.deterministicPayload(count: count, seed: seed) }

        add("one-byte") { $0.tables(); $0.literals(Data([0x7e])); $0.finish() }
        // Leaves four repeat distances, a last match and a low distance.
        add("matches") { stream in
            stream.tables()
            stream.literals(noise(3_000, 1))
            for (distance, length) in [(1, 40), (7, 11), (130, 258), (2_900, 90), (513, 17), (64, 200)] {
                stream.match(distance: distance, length: length)
            }
            stream.repeatMatch(2, length: 30)
            stream.finish()
        }
        // Reads its code lengths as differences from the previous table, which
        // is all zero at the start of an independent member.
        add("previous-lengths") { stream in
            stream.tables(keepingPreviousLengths: true)
            stream.literals(noise(500, 2))
            stream.match(distance: 333, length: 50)
            stream.finish()
        }
        // "Repeat the last match" does nothing before the first match.
        add("last-match") { stream in
            stream.tables()
            stream.repeatLast()
            stream.literals(noise(3_500, 3))
            stream.repeatLast()
            stream.literals(noise(100, 4))
            stream.finish()
        }
        // No repeat distance exists before the first match.
        add("repeat-distance", error: .malformed("RAR4 match distance is outside the window")) { stream in
            stream.tables()
            stream.literals(noise(3_500, 5))
            stream.unavailableRepeatMatch()
            stream.finish()
        }
        // Registers two programs and ends with the second one selected.
        var stacked = IndependentStream()
        stacked.tables()
        stacked.filter(program: 0, length: 18, channels: 2, bytecode: Self.delta)
        stacked.filter(program: 1, length: 18, channels: 3)
        stacked.filter(program: 2, length: 18, bytecode: Self.e8e9)
        for _ in 0..<4 { stacked.literals(Data([0x90, 0xE8, 0x20, 0, 0, 0, 0xE9, 7])) }
        stacked.finish()
        members.append(BatchMember(name: "two-programs", packed: Data(stacked.packed),
                                   contents: try decodedAlone(Data(stacked.packed), size: stacked.output.count)))
        // Defines the first program without naming its number.
        var implicit = IndependentStream()
        implicit.tables()
        implicit.filter(program: nil, length: 200, channels: 5, bytecode: Self.delta)
        implicit.literals(noise(260, 6))
        implicit.finish()
        members.append(BatchMember(name: "unnumbered-program", packed: Data(implicit.packed),
                                   contents: try decodedAlone(Data(implicit.packed), size: implicit.output.count)))
        // Uses a second program that only another member defines.
        add("undefined-program", error: .malformed("RAR3 filter program number is invalid")) { stream in
            stream.tables()
            stream.filter(program: 2, length: 18, channels: 2)
            stream.literals(noise(64, 7))
            stream.finish()
        }
        // Needs a larger ring than every other member.
        add("large-ring", dictionaryFlags: 0x00c0) { stream in
            stream.tables()
            stream.literals(noise(40_000, 8))
            while stream.output.count < 280_000 { stream.match(distance: 40_000, length: 250) }
            stream.match(distance: 270_000, length: 100)
            stream.finish()
        }
        // Wraps the 64 KiB ring its dictionary allows.
        add("wrapped-ring") { stream in
            stream.tables()
            stream.literals(noise(30_000, 9))
            while stream.output.count < 66_000 { stream.match(distance: 30_000, length: 240) }
            stream.literals(noise(3_000, 10))
            for distance in [65_536, 65_535, 50_001] { stream.match(distance: distance, length: 200) }
            stream.finish()
        }
        // One byte further than its dictionary. The declared CRC-32 is that of
        // the bytes a larger ring would still hold.
        add("beyond-dictionary", error: .malformed("RAR4 match distance is outside the window")) { stream in
            stream.tables()
            stream.literals(noise(30_000, 11))
            while stream.output.count < 66_000 { stream.match(distance: 30_000, length: 240) }
            stream.match(distance: 65_537, length: 200)
            stream.finish()
        }
        // Fails after all 404 code lengths were stored.
        add("bad-tables", error: .malformed("oversubscribed RAR4 Huffman table")) { stream in
            stream.tables(mainCodeLength: 3)
            stream.literals(noise(80, 12))
            stream.finish()
        }
        // Ends inside its code lengths.
        var short = IndependentStream()
        short.tables()
        members.append(BatchMember(name: "short-tables", packed: Data(short.packed.prefix(90)),
                                   contents: noise(80, 13), error: .truncated))
        var damaged = IndependentStream()
        damaged.tables()
        damaged.literals(noise(2_000, 14))
        damaged.match(distance: 1_999, length: 60)
        damaged.finish()
        var wrong = Data(damaged.output)
        wrong[1_000] ^= 1
        members.append(BatchMember(name: "damaged", packed: Data(damaged.packed), contents: wrong,
                                   error: .checksumMismatch(entry: -1)))
        for name in ["r0-e8.rar", "r0-delta.rar", "r0-rgb.rar", "r0-audio.rar"] {
            let member = try XCTUnwrap(try fixtureMembers("rar4/" + name).first)
            members.append(BatchMember(name: name, packed: member.packed, contents: member.contents,
                                       dictionaryFlags: member.dictionaryFlags))
        }
        let ppmd = try XCTUnwrap(try fixtureMembers("rar4/r0-ppmd-solid.rar").first)
        members.append(BatchMember(name: "ppmd", packed: ppmd.packed, contents: ppmd.contents,
                                   dictionaryFlags: ppmd.dictionaryFlags, usesPPMd: true))
        var switched = IndependentStream()
        switched.tables()
        switched.literals(noise(700, 15))
        switched.match(distance: 600, length: 44)
        switched.continueWithPPMd(ppmd.packed)
        members.append(BatchMember(name: "lz-then-ppmd", packed: Data(switched.packed),
                                   contents: Data(switched.output) + ppmd.contents,
                                   dictionaryFlags: ppmd.dictionaryFlags, usesPPMd: true))
        return members
    }

    /// The archive's member order is the order in which a batch decodes.
    private func archive(of members: [BatchMember]) -> Data {
        archive(members.map { member in
            bytes(of: Header(
                name: member.name, packed: member.packed, unpackedSize: member.contents.count,
                crc32: CRC32.checksum(member.contents), flags: member.dictionaryFlags
            ))
        })
    }

    /// Decodes every member in one batch, then reads the archive in order.
    private func assertBatch(
        _ members: [BatchMember], of reader: ArchiveReader, matches expected: [Outcome], _ message: String
    ) throws {
        let prefetcher = try XCTUnwrap((reader.formatReaderForTesting as? RAR4Reader)?.prefetcherForTesting)
        prefetcher.schedule(after: -1)
        prefetcher.waitForScheduledBatchesForTesting()
        XCTAssertEqual(prefetcher.liveBatchCount, 1, message)
        for index in members.indices {
            let served = prefetcher.servedMemberCount
            XCTAssertEqual(try outcome(reader, index), expected[index], "\(members[index].name), \(message)")
            // A state left over from another member mostly ends in a CRC
            // mismatch, which the serial fallback would hide.
            XCTAssertEqual(prefetcher.servedMemberCount - served, members[index].isServed ? 1 : 0,
                           "\(members[index].name), \(message)")
        }
        XCTAssertEqual(prefetcher.liveBatchCount, 0, message)
    }

    func testMixedBatchMatchesSerialOutputInEveryMemberOrder() throws {
        try XCTSkipIf(LeafDecodePool.shared.capacity < 2, "needs two workers")
        let members = try mixedBatch()
        XCTAssertLessThan(members.reduce(0) { $0 + $1.contents.count + 1 }, IndependentEntryPrefetcher.batchOutputTarget)
        XCTAssertEqual(Set(members.map {
            RAR29Decoder.retainedWindowSize(expectedSize: UInt64($0.contents.count),
                                            dictionarySize: 65_536 << Int($0.dictionaryFlags >> 5))
        }).count, 10, "distinct ring sizes")

        let bySize = members.sorted { $0.contents.count < $1.contents.count }
        var orders: [[BatchMember]] = [members, members.reversed(), bySize, bySize.reversed()]
        var seed: UInt64 = 27
        for _ in 0..<4 {
            var shuffled = members
            for index in shuffled.indices.reversed() where index > 0 {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                shuffled.swapAt(index, Int(seed >> 33) % (index + 1))
            }
            orders.append(shuffled)
        }
        for (number, order) in orders.enumerated() {
            let data = archive(of: order)
            let serial = try ArchiveReader.open(data: data, options: ReaderOptions(decodeThreads: 1))
            let expected = try order.indices.map { try outcome(serial, $0) }
            for (index, member) in order.enumerated() {
                switch member.error {
                case nil: XCTAssertEqual(expected[index], Outcome(bytes: member.contents), member.name)
                case .checksumMismatch: XCTAssertEqual(expected[index].error, .checksumMismatch(entry: index), member.name)
                case let error: XCTAssertEqual(expected[index].error, error, member.name)
                }
            }
            for threads: Int? in number == 0 ? [nil, 2, 3, 8] : [2 + number % 3] {
                let reader = try ArchiveReader.open(data: data, options: ReaderOptions(decodeThreads: threads))
                try assertBatch(order, of: reader, matches: expected,
                                "order \(number), threads \(String(describing: threads))")
            }
            guard number < 2 else { continue }
            // A file adds the shared packed read of a batch.
            let directory = try TestFixtures.makeTemporaryDirectory(label: "rar4-mixed-batch")
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("batch.rar")
            try data.write(to: url)
            let reader = try ArchiveReader.open(url: url, options: ReaderOptions(decodeThreads: 2))
            try assertBatch(order, of: reader, matches: expected, "file, order \(number)")
        }
    }

    /// Every damaged member between two intact ones: the neighbours are still
    /// decoded ahead, and the damaged one reports its serial error.
    func testDamagedMemberLeavesItsBatchNeighboursIntact() throws {
        try XCTSkipIf(LeafDecodePool.shared.capacity < 2, "needs two workers")
        let members = try mixedBatch()
        let intact = members.filter { ["matches", "previous-lengths", "last-match", "unnumbered-program"].contains($0.name) }
        XCTAssertEqual(intact.count, 4)
        let failing = members.filter { !$0.isServed }
        XCTAssertEqual(failing.count, 8)
        for damaged in failing {
            for (first, last) in zip(intact, intact.dropFirst() + intact.prefix(1)) {
                let order = [first, damaged, last]
                let data = archive(of: order)
                let serial = try ArchiveReader.open(data: data, options: ReaderOptions(decodeThreads: 1))
                let expected = try order.indices.map { try outcome(serial, $0) }
                XCTAssertEqual(expected[0], Outcome(bytes: first.contents))
                XCTAssertEqual(expected[1].error == nil, damaged.usesPPMd, damaged.name)
                XCTAssertEqual(expected[2], Outcome(bytes: last.contents))
                let reader = try ArchiveReader.open(data: data, options: ReaderOptions(decodeThreads: 2))
                try assertBatch(order, of: reader, matches: expected, "\(first.name), \(damaged.name), \(last.name)")
            }
        }
    }

    // MARK: - One decoder state for several independent members

    private struct Decoded: Equatable, CustomStringConvertible {
        var outcome = Outcome()
        var isFinished = false
        /// What the decoder left behind, by field.
        var state: [String: String] = [:]
        var description: String { "\(outcome), finished \(isFinished), \(state.sorted { $0.key < $1.key })" }
    }

    /// The fields that keep their storage: nothing in it is read after a reset.
    private static let stateStorage: Set<String> = [
        "window", "windowCapacity", "mainTable", "distanceTable", "lowDistanceTable", "lengthTable",
    ]
    /// The fields a reset has to put back.
    private static let resetFields: Set<String> = [
        "windowSize", "windowMask", "previousLengths", "windowPosition", "historySize",
        "oldOffset0", "oldOffset1", "oldOffset2", "oldOffset3", "lastOffset", "lastLength",
        "lastLowOffset", "lowOffsetRepeatCount", "filterPrograms", "lastFilterProgram",
        "ppmdModel", "ppmdEscape", "tablesWereRead", "nextFileRequiresTables", "continuationReady",
    ]

    private func fields(of state: RAR29Decoder.SolidState) -> [String: String] {
        var result: [String: String] = [:]
        for child in Mirror(reflecting: state).children {
            guard let label = child.label, !Self.stateStorage.contains(label) else { continue }
            let value = String(describing: child.value)
            // The model is an object of its own; what matters is whether it is there.
            result[label] = label == "ppmdModel" && value != "nil" ? "a model" : value
        }
        return result
    }

    /// Decodes with `shared`, or with a state of the decoder's own.
    private func decode(_ member: BatchMember, sharing shared: RAR29Decoder.SolidState?) throws -> Decoded {
        let decoder = try RAR29Decoder(
            source: DataByteSource(data: member.packed), offset: 0, compressedSize: UInt64(member.packed.count),
            expectedSize: UInt64(member.contents.count), unpackVersion: 29, method: 0x33,
            dictionarySize: 65_536 << UInt64(member.dictionaryFlags >> 5), isSolid: false, limits: ReadLimits(),
            independentState: shared
        )
        let state = try XCTUnwrap(Mirror(reflecting: decoder).descendant("solidState") as? RAR29Decoder.SolidState)
        if let shared { XCTAssertTrue(state === shared, "\(member.name) did not use the shared state") }
        var result = Decoded()
        var buffer = [UInt8](repeating: 0, count: 4_099)
        do {
            while !decoder.isFinished {
                let count = try buffer.withUnsafeMutableBytes { try decoder.read(into: $0) }
                if count == 0 { break }
                result.outcome.bytes.append(contentsOf: buffer[..<count])
            }
        } catch {
            result.outcome.error = try XCTUnwrap(error as? KaitoError, "\(error)")
        }
        result.isFinished = decoder.isFinished
        result.state = fields(of: state)
        return result
    }

    /// The small members of the mixed batch, and streams that only a leftover
    /// PPMd model or escape byte, or a pending low-distance run, can change.
    private func auditedMembers() throws -> [BatchMember] {
        var members = try mixedBatch().filter { $0.contents.count < 30_000 }
        var run = IndependentStream()
        run.tables()
        run.literals(RAR5TestSupport.deterministicPayload(count: 900, seed: 16))
        run.match(distance: 100, length: 20)
        run.matchRepeatingLowDistance(distance: 116, length: 20)
        run.finish()
        members.append(BatchMember(name: "low-distance-run", packed: Data(run.packed), contents: Data(run.output)))

        // The fixture's first block header: new model, 16 MiB, its own escape byte.
        let ppmd = try XCTUnwrap(try fixtureMembers("rar4/r0-ppmd-solid.rar").first)
        let packed = [UInt8](ppmd.packed)
        XCTAssertEqual(Array(packed.prefix(3)), [0xe7, 0x0f, 0xff])
        members.append(BatchMember(
            name: "ppmd-continued-model", packed: Data([0xc7]) + packed[2...], contents: ppmd.contents,
            dictionaryFlags: ppmd.dictionaryFlags, error: .malformed("RAR4 PPMd continuation has no model")
        ))
        // Two more bytes than the text has: they show which byte is the escape.
        members.append(BatchMember(
            name: "ppmd-default-escape", packed: Data([0xa7, 0x0f]) + packed[3...], contents: ppmd.contents + Data([0, 0]),
            dictionaryFlags: ppmd.dictionaryFlags
        ))
        return members
    }

    /// Every stored property is either storage or one of the fields a reset
    /// restores, and the audited members disturb each of those fields.
    func testResetRestoresEveryFieldThatDecodingChanges() throws {
        let fresh = try RAR29Decoder.SolidState(dictionarySize: 65_536)
        XCTAssertEqual(Set(Mirror(reflecting: fresh).children.compactMap { $0.label }),
                       Self.stateStorage.union(Self.resetFields),
                       "a new property of SolidState needs a line in resetForIndependentEntry")
        let initial = fields(of: fresh)
        XCTAssertEqual(Set(initial.keys), Self.resetFields)

        let shared = try RAR29Decoder.SolidState(dictionarySize: 65_536)
        var changed: Set<String> = []
        for member in try auditedMembers() {
            let decoded = try decode(member, sharing: shared)
            changed.formUnion(Self.resetFields.filter { decoded.state[$0] != initial[$0] })
            shared.resetForIndependentEntry(windowSize: 65_536)
            XCTAssertEqual(fields(of: shared), initial, "after \(member.name)")
        }
        XCTAssertEqual(changed, Self.resetFields)
    }

    func testSharedStateDecodesEveryPairLikeANewState() throws {
        let members = try auditedMembers()
        let alone = try members.map { try decode($0, sharing: nil) }
        for (member, decoded) in zip(members, alone) where member.error != nil {
            guard case .checksumMismatch? = member.error else {
                XCTAssertEqual(decoded.outcome.error, member.error, member.name)
                continue
            }
        }
        for first in members.indices {
            for second in members.indices {
                let shared = try RAR29Decoder.SolidState(dictionarySize: 65_536)
                _ = try decode(members[first], sharing: shared)
                XCTAssertEqual(try decode(members[second], sharing: shared), alone[second],
                               "\(members[second].name) after \(members[first].name)")
            }
        }
    }

    /// A ring larger than the member's own must not lengthen its history, and
    /// a smaller one must not be used.
    func testSharedStateGivesEachMemberItsOwnRingSize() throws {
        let members = try mixedBatch()
        func member(_ name: String) throws -> BatchMember { try XCTUnwrap(members.first { $0.name == name }) }
        let large = try member("large-ring")
        let largeAlone = try decode(large, sharing: nil)
        let shared = try RAR29Decoder.SolidState(dictionarySize: 524_288)
        for next in try ["beyond-dictionary", "wrapped-ring", "one-byte", "r0-rgb.rar", "matches", "beyond-dictionary"].map(member) {
            XCTAssertEqual(try decode(large, sharing: shared), largeAlone, "before \(next.name)")
            let decoded = try decode(next, sharing: shared)
            XCTAssertEqual(decoded, try decode(next, sharing: nil), next.name)
            XCTAssertEqual(decoded.outcome.error, next.error, next.name)
            XCTAssertEqual(shared.windowCapacity, 524_288)
        }

        let small = try RAR29Decoder.SolidState(dictionarySize: 4_096)
        let untouched = fields(of: small)
        let decoder = try RAR29Decoder(
            source: DataByteSource(data: large.packed), offset: 0, compressedSize: UInt64(large.packed.count),
            expectedSize: UInt64(large.contents.count), unpackVersion: 29, method: 0x33,
            dictionarySize: 4 << 20, isSolid: false, limits: ReadLimits(), independentState: small
        )
        XCTAssertEqual(try drain(decoder), large.contents)
        XCTAssertEqual(fields(of: small), untouched)
    }

    // MARK: - Listing

    /// The published fields, written out the way they were first published.
    private func expectedFields(of header: Header, mainFlags: UInt16, offset: Int) -> [String: String] {
        func flag(_ isSet: Bool) -> String { isSet ? "true" : "false" }
        let flags = header.flags | RAR4FileFlag.additionalSize | (header.salt.isEmpty ? 0 : RAR4FileFlag.salt)
        let isDirectory = flags & 0x00e0 == 0x00e0
        let hosts = ["MS-DOS", "OS/2", "Windows", "Unix", "Mac OS", "BeOS", "WinCE"]
        let host = hosts.indices.contains(Int(header.hostOS)) ? hosts[Int(header.hostOS)] : "unknown \(header.hostOS)"
        let dictionarySize = isDirectory ? 0 : 65_536 << Int(flags >> 5 & 7)
        var fields: [String: String] = [
            "attributes": String(format: "0x%08x", header.attributes),
            "dictionarySize": String(dictionarySize),
            "flags": String(format: "0x%04x", flags),
            "headerOffset": String(offset),
            "hostOS": host,
            "mainSolid": flag(mainFlags & 0x0008 != 0),
            "method": String(format: "0x%02x", header.method),
            "newVolumeNumbering": flag(mainFlags & 0x0010 != 0),
            "splitAfter": flag(flags & 0x0002 != 0),
            "splitBefore": flag(flags & 0x0001 != 0),
            "unpackVersion": String(header.version),
            "volume": flag(mainFlags & 0x0001 != 0),
            "firstVolume": flag(mainFlags & 0x0100 != 0),
            "versionedName": flag(flags & 0x0800 != 0),
            "nameSource": flags & 0x0200 != 0 ? "unicode" : "legacy",
        ]
        if !isDirectory, (3...5).contains(header.hostOS), header.attributes & 0o170000 == 0o120000 {
            fields["linkTargetStoredAsData"] = "true"
        }
        return fields
    }

    /// Headers that differ in one published field at a time, each of them twice:
    /// next to its copy and again after all the others.
    private func listedHeaders() -> [Header] {
        var headers: [Header] = []
        for attributes in [0, 1, 0x20, 0xa1ff, 0x81a4, 0xffff_ffff, 0x8000_0010] as [UInt32] {
            for hostOS in [0, 2, 3, 4, 5, 6, 7, 255] as [UInt8] {
                headers.append(Header(hostOS: hostOS, attributes: attributes))
            }
        }
        for method in [0, 0x0f, 0x30, 0x31, 0x32, 0x34, 0x35, 0x36, 0xff] as [UInt8] {
            for version in [0, 15, 20, 26, 29, 255] as [UInt8] {
                headers.append(Header(version: version, method: method))
            }
        }
        for flags in [0x0001, 0x0002, 0x0003, 0x0004, 0x0020, 0x0040, 0x00c0, 0x00e0, 0x0200, 0x0800, 0x4000] as [UInt16] {
            headers.append(Header(flags: flags))
            headers.append(Header(flags: flags, salt: [1, 2, 3, 4, 5, 6, 7, 8]))
        }
        return headers.flatMap { [$0, $0] } + headers
    }

    func testListedFieldsAndTheirMetadataCostStayExact() throws {
        let headers = listedHeaders()
        for mainFlags in [0, 0x0008, 0x0001, 0x0110, 0x0119] as [UInt16] {
            var offsets: [Int] = []
            var members: [Data] = []
            var offset = RAR4Reader.signature.count + makeMainHeader(flags: mainFlags).count
            for header in headers {
                let member = bytes(of: header)
                members.append(member)
                offsets.append(offset)
                offset += member.count
            }
            let data = archive(members, mainFlags: mainFlags)
            let reader = try ArchiveReader.open(data: data)
            XCTAssertEqual(reader.entries.count, headers.count)
            let rar4 = try XCTUnwrap(reader.formatReaderForTesting as? RAR4Reader)
            var cost = 0
            for (index, header) in headers.enumerated() {
                let expected = expectedFields(of: header, mainFlags: mainFlags, offset: offsets[index])
                XCTAssertEqual(reader.entries[index].formatSpecific, expected, "entry \(index)")
                // The name is charged as stored, as the fallback and, when it
                // is declared to be Unicode, once more as decoded.
                let nameCopies = header.flags & 0x0200 != 0 ? 3 : 2
                cost += 256 + nameCopies * header.name.utf8.count
                for (key, value) in expected where key != "nameSource" { cost += key.utf8.count + value.utf8.count }
                if let candidate = rar4.prefetchCandidateForTesting(index) {
                    XCTAssertEqual(candidate.headerOffset, UInt64(offsets[index]))
                }
            }
            XCTAssertNotNil(rar4.prefetchCandidateForTesting(2), "a compressed Windows file")

            var limits = ReadLimits()
            limits.maxTotalMetadataSize = UInt64(cost)
            XCTAssertEqual(try ArchiveReader.open(data: data, options: ReaderOptions(limits: limits)).entries.count, headers.count)
            limits.maxTotalMetadataSize = UInt64(cost - 1)
            XCTAssertThrowsError(try ArchiveReader.open(data: data, options: ReaderOptions(limits: limits))) {
                XCTAssertEqual($0 as? KaitoError, .limitExceeded("size \(cost) exceeds limit \(cost - 1)"))
            }
        }
    }

    /// The CRC16 covers every header byte after itself, from the shortest
    /// header there is to one with a name and a salt.
    func testHeaderChecksumCoversEveryByteAfterItself() throws {
        let file = bytes(of: Header(packed: Data(), unpackedSize: 0, salt: [1, 2, 3, 4, 5, 6, 7, 8]))
        let end = Data(makeHeader(type: RAR4HeaderType.end.rawValue, flags: 0, fields: []))
        XCTAssertEqual(end.count, 7)
        let start = RAR4Reader.signature.count + makeMainHeader().count
        let data = archive([file])
        XCTAssertEqual(try ArchiveReader.open(data: data).entries.count, 1)
        for (offset, count) in [(start, file.count), (start + file.count, end.count)] {
            // Bytes 5 and 6 hold the size that decides how much is read.
            for position in 0..<count where position != 5 && position != 6 {
                var changed = data
                changed[offset + position] ^= 0x10
                XCTAssertThrowsError(try ArchiveReader.open(data: changed), "offset \(offset + position)") {
                    XCTAssertEqual($0 as? KaitoError, .malformed("RAR4 header CRC mismatch at offset \(offset)"))
                }
            }
        }
    }
}

/// One independent version-29 stream under construction and the bytes it has to
/// produce. Matches are resolved byte by byte, so nothing here depends on the
/// size of a decoder's ring. Filters are not applied to `output`.
private struct IndependentStream {
    private(set) var output: [UInt8] = []
    private(set) var packed: [UInt8] = []
    private var bitCount = 0
    private var lastMatch: (distance: Int, length: Int)?
    private var repeats: [Int] = []

    /// Extra bits per slot; each slot starts where the range of the one before ends.
    private static let lengthBits: [Int] = (0..<28).map { $0 < 8 ? 0 : $0 / 4 - 1 }
    private static let distanceBits: [Int] = (0..<60).map {
        if $0 < 4 { return 0 }
        if $0 < 36 { return $0 / 2 - 1 }
        return $0 < 48 ? 16 : 18
    }

    private static func slot(of value: Int, in widths: [Int]) -> (index: Int, extra: Int, bits: Int) {
        var base = 0
        for (index, bits) in widths.enumerated() {
            if value < base + 1 << bits { return (index, value - base, bits) }
            base += 1 << bits
        }
        preconditionFailure("value outside the slot table")
    }

    /// An LZ block header. All codes of a tree have one length, so a code is
    /// its symbol: nine bits for main symbols, six for distances, five for low
    /// distances and lengths.
    mutating func tables(keepingPreviousLengths: Bool = false, mainCodeLength: Int = 9) {
        while !bitCount.isMultiple(of: 8) { append(0, count: 1) }
        append(keepingPreviousLengths ? 1 : 0, count: 2)
        for symbol in 0..<20 { append(symbol < 16 ? 4 : 0, count: 4) }
        for _ in 0..<299 { append(mainCodeLength, count: 4) }
        for _ in 0..<60 { append(6, count: 4) }
        for _ in 0..<(17 + 28) { append(5, count: 4) }
    }

    mutating func literals(_ data: Data) {
        for byte in data { append(Int(byte), count: 9) }
        output.append(contentsOf: data)
    }

    mutating func match(distance: Int, length: Int) {
        let bonus = (distance >= 0x2_000 ? 1 : 0) + (distance >= 0x4_0000 ? 1 : 0)
        let lengthSlot = Self.slot(of: length - 3 - bonus, in: Self.lengthBits)
        append(271 + lengthSlot.index, count: 9)
        append(lengthSlot.extra, count: lengthSlot.bits)
        let distanceSlot = Self.slot(of: distance - 1, in: Self.distanceBits)
        append(distanceSlot.index, count: 6)
        if distanceSlot.index > 9 {
            append(distanceSlot.extra >> 4, count: distanceSlot.bits - 4)
            append(distanceSlot.extra & 15, count: 5)
        } else {
            append(distanceSlot.extra, count: distanceSlot.bits)
        }
        repeats = [distance] + repeats.prefix(3)
        copy(distance: distance, length: length)
    }

    /// A match whose distance has the low four bits of the previous long one.
    /// It starts a run of sixteen distances that leave those bits out.
    mutating func matchRepeatingLowDistance(distance: Int, length: Int) {
        let lengthSlot = Self.slot(of: length - 3, in: Self.lengthBits)
        append(271 + lengthSlot.index, count: 9)
        append(lengthSlot.extra, count: lengthSlot.bits)
        let distanceSlot = Self.slot(of: distance - 1, in: Self.distanceBits)
        append(distanceSlot.index, count: 6)
        append(distanceSlot.extra >> 4, count: distanceSlot.bits - 4)
        append(16, count: 5)
        repeats = [distance] + repeats.prefix(3)
        copy(distance: distance, length: length)
    }

    mutating func repeatMatch(_ index: Int, length: Int) {
        append(259 + index, count: 9)
        let lengthSlot = Self.slot(of: length - 2, in: Self.lengthBits)
        append(lengthSlot.index, count: 5)
        append(lengthSlot.extra, count: lengthSlot.bits)
        let distance = repeats.remove(at: index)
        repeats.insert(distance, at: 0)
        copy(distance: distance, length: length)
    }

    /// A repeated distance in a stream without any match before it. The model
    /// takes distance one, as if some earlier member had left it.
    mutating func unavailableRepeatMatch() {
        repeats = [1]
        repeatMatch(0, length: 10)
    }

    mutating func repeatLast() {
        append(258, count: 9)
        if let lastMatch { copy(distance: lastMatch.distance, length: lastMatch.length) }
    }

    /// A filter over the next `length` bytes. Program 0 clears the table and
    /// defines the first one, n selects or defines the n-th, and nil leaves
    /// the number out, which stands for the program used last.
    mutating func filter(program: Int?, length: Int, channels: Int? = nil, bytecode: [UInt8] = []) {
        var payload = IndependentStream()
        if let program { payload.number(program) }
        payload.number(0)
        payload.number(length)
        if let channels {
            payload.append(1, count: 7)
            payload.number(channels)
        }
        if !bytecode.isEmpty {
            payload.number(bytecode.count)
            for byte in bytecode { payload.append(Int(byte), count: 8) }
        }
        append(257, count: 9)
        let flags = 0x20 | (program == nil ? 0 : 0x80) | (channels == nil ? 0 : 0x10)
        let count = payload.packed.count
        if count <= 6 {
            append(flags | (count - 1), count: 8)
        } else {
            append(flags | 6, count: 8)
            append(count - 7, count: 8)
        }
        for byte in payload.packed { append(Int(byte), count: 8) }
    }

    /// Ends the block and hands the rest of the member to a PPMd stream.
    mutating func continueWithPPMd(_ stream: Data) {
        append(256, count: 9)
        append(1, count: 1)
        while !bitCount.isMultiple(of: 8) { append(0, count: 1) }
        for byte in stream { append(Int(byte), count: 8) }
    }

    /// End of file; the next solid member would keep the tables.
    mutating func finish() {
        append(256, count: 9)
        append(0, count: 2)
    }

    private mutating func copy(distance: Int, length: Int) {
        for _ in 0..<length { output.append(output[output.count - distance]) }
        lastMatch = (distance, length)
    }

    private mutating func number(_ value: Int) {
        if value < 16 {
            append(0, count: 2)
            append(value, count: 4)
        } else if value < 256 {
            append(1, count: 2)
            append(value, count: 8)
        } else {
            append(2, count: 2)
            append(value, count: 16)
        }
    }

    private mutating func append(_ value: Int, count: Int) {
        precondition(value >= 0 && value < 1 << count)
        for shift in stride(from: count - 1, through: 0, by: -1) {
            if bitCount.isMultiple(of: 8) { packed.append(0) }
            if value & (1 << shift) != 0 { packed[packed.count - 1] |= 1 << (7 - bitCount % 8) }
            bitCount += 1
        }
    }
}
