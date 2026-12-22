import Foundation
@testable import KaitoKit
import XCTest

// Provenance:
// - Headers use RAR4BuilderTestCase; the member and literal / match streams
//   follow KaitoKit's own RAR4PrefetchTests and RAR29R1Tests bit grammar.
// - The checked-in RAR 3.00 solid fixture supplies writer-made packed bytes.
// - rar is used only as a black-box extraction oracle.
// No unrar, 7-Zip, XADMaster, or The Unarchiver source was used.

/// Version-29 solid groups that declare the smallest RAR4 dictionary (header
/// dictionary bits 0, 64 KiB). The ring is exactly the declared power of two;
/// the 128 KiB lower bound of the RAR5 grammar does not apply to RAR4.
final class RAR4SmallDictionarySolidTests: RAR4BuilderTestCase {
    private static let dictionary64KiB: UInt16 = 0x0000
    private static let dictionary128KiB: UInt16 = 0x0020

    // MARK: - Synthetic group

    private struct Fixture {
        let data: Data
        let payloads: [Data]
        /// Entry indices of the solid group; the other entries are independent.
        let group: ClosedRange<Int>
    }

    /// Entry 0 is independent, 1...4 are one solid group and 5...6 are
    /// independent again, so a multithreaded reader prefetches around the group.
    /// The group outgrows 64 KiB inside its second member, and later members
    /// match at distances up to the whole 64 KiB window.
    private func makeFixture(dictionaryFlags: UInt16) -> Fixture {
        var members: [Data] = []
        var payloads: [Data] = []
        func append(_ stream: SolidLZStream, flags: UInt16) {
            members.append(member(members.count, stream: stream, flags: flags | dictionaryFlags))
            payloads.append(stream.output)
        }
        func independent(seed: UInt64) {
            var stream = SolidLZStream(history: [])
            stream.literals(RAR5TestSupport.deterministicPayload(count: 3_000, seed: seed))
            stream.finish()
            append(stream, flags: 0)
        }

        independent(seed: 1)
        var history: [UInt8] = []
        for position in 0..<4 {
            var stream = SolidLZStream(history: history)
            switch position {
            case 0: stream.literals(RAR5TestSupport.deterministicPayload(count: 40_000, seed: 2))
            case 1: stream.literals(RAR5TestSupport.deterministicPayload(count: 30_000, seed: 3))
            case 2:
                // Only matches: every byte comes from the retained group window.
                for _ in 0..<150 { stream.longMatch(distance: 65_536) }
                for distance in [49_153, 65_535, 50_000, 65_536] { stream.longMatch(distance: distance) }
            default:
                stream.literals(Data("tail".utf8))
                for _ in 0..<40 { stream.longMatch(distance: 60_001) }
            }
            stream.finish()
            history = stream.history
            append(stream, flags: position == 0 ? 0 : RAR4FileFlag.solid)
        }
        independent(seed: 4)
        independent(seed: 5)

        var data = Data(RAR4Reader.signature) + Data(makeMainHeader(flags: RAR4MainFlag.solid))
        for member in members { data.append(member) }
        data.append(contentsOf: makeHeader(type: 0x7b, flags: 0, fields: []))
        return Fixture(data: data, payloads: payloads, group: 1...4)
    }

    private func member(_ index: Int, stream: SolidLZStream, flags: UInt16) -> Data {
        let packed = stream.packed
        let name = Array("entry-\(index).bin".utf8)
        var fields: [UInt8] = []
        fields.appendLittleEndian(UInt32(packed.count))
        fields.appendLittleEndian(UInt32(stream.output.count))
        fields.append(2)
        fields.appendLittleEndian(CRC32.checksum(stream.output))
        fields.appendLittleEndian(UInt32(0))
        fields.append(29)
        fields.append(0x33)
        fields.appendLittleEndian(UInt16(name.count))
        fields.appendLittleEndian(UInt32(0x20))
        fields.append(contentsOf: name)
        return Data(makeHeader(type: 0x74, flags: flags | 0x8000, fields: fields)) + packed
    }

    /// Forward, backward and group-crossing access through the public reader.
    private func assertExtracts(
        _ fixture: Fixture, dictionarySize: Int, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let digests = fixture.payloads.map(\.sha256Hex)
        let forward = Array(digests.indices)
        for threads in [1, 2, 8] {
            for order in [forward, forward.reversed(), [4, 1, 3, 0, 2, 6, 4, 5]] {
                let reader = try ArchiveReader.open(
                    data: fixture.data,
                    options: ReaderOptions(
                        limits: ReadLimits(maxDictionarySize: UInt64(dictionarySize)), decodeThreads: threads
                    )
                )
                XCTAssertEqual(
                    reader.entries.map(\.solidGroup), forward.map { fixture.group.contains($0) ? 1 : -1 },
                    file: file, line: line
                )
                for index in order {
                    XCTAssertEqual(
                        reader.entries[index].formatSpecific["dictionarySize"], String(dictionarySize),
                        file: file, line: line
                    )
                    XCTAssertEqual(
                        try reader.read(reader.entries[index]).sha256Hex, digests[index],
                        "threads \(threads), order \(order), entry \(index)", file: file, line: line
                    )
                }
                let prefetcher = (reader.formatReaderForTesting as? RAR4Reader)?.prefetcherForTesting
                if threads == 1 {
                    XCTAssertNil(prefetcher, file: file, line: line)
                } else if order == forward, LeafDecodePool.shared.capacity >= 2 {
                    // Solid members never enter a batch; both independent
                    // members behind the group are decoded ahead.
                    XCTAssertEqual(prefetcher?.servedMemberCount, 2, file: file, line: line)
                }
            }
        }
    }

    func test64KiBSolidGroupExtractsOnTheSerialAndPrefetchPaths() throws {
        try assertExtracts(makeFixture(dictionaryFlags: Self.dictionary64KiB), dictionarySize: 64 * 1_024)
    }

    func test128KiBSolidGroupStillExtractsOnTheSerialAndPrefetchPaths() throws {
        try assertExtracts(makeFixture(dictionaryFlags: Self.dictionary128KiB), dictionarySize: 128 * 1_024)
    }

    func test64KiBSolidGroupResumesPartialReadsAndReopens() throws {
        let fixture = makeFixture(dictionaryFlags: Self.dictionary64KiB)
        let reader = try ArchiveReader.open(data: fixture.data)
        XCTAssertEqual(try drain(reader.stream(reader.entries[3]), bufferSize: 257), fixture.payloads[3])
        let partial = try reader.stream(reader.entries[4])
        var prefix = Data(count: 100)
        XCTAssertEqual(try prefix.withUnsafeMutableBytes { try partial.read(into: $0) }, 100)
        XCTAssertEqual(prefix, fixture.payloads[4].prefix(100))
        let reopened = try reader.reopen()
        XCTAssertEqual(try reopened.read(reopened.entries[4]), fixture.payloads[4])
        XCTAssertEqual(try prefix + partial.readAll(), fixture.payloads[4])
    }

    /// A match past the 64 KiB window stays an error once the group is accepted.
    func test64KiBSolidGroupRejectsMatchesBeyondItsWindow() throws {
        var leader = SolidLZStream(history: [])
        leader.literals(RAR5TestSupport.deterministicPayload(count: 70_000, seed: 6))
        leader.finish()
        var far = SolidLZStream(history: leader.history)
        far.longMatch(distance: 65_537)
        far.finish()
        for (flags, isValid) in [(Self.dictionary64KiB, false), (Self.dictionary128KiB, true)] {
            var data = Data(RAR4Reader.signature) + Data(makeMainHeader(flags: RAR4MainFlag.solid))
            data.append(member(0, stream: leader, flags: flags))
            data.append(member(1, stream: far, flags: flags | RAR4FileFlag.solid))
            data.append(contentsOf: makeHeader(type: 0x7b, flags: 0, fields: []))
            let reader = try ArchiveReader.open(data: data)
            XCTAssertEqual(try reader.read(reader.entries[0]), leader.output)
            if isValid {
                XCTAssertEqual(try reader.read(reader.entries[1]), far.output)
            } else {
                XCTAssertThrowsError(try reader.read(reader.entries[1])) {
                    XCTAssertEqual($0 as? KaitoError, .malformed("RAR4 match distance is outside the window"))
                }
            }
        }
    }

    // MARK: - Writer-made streams

    /// Both members of the RAR 3.00 solid fixture produce 39 bytes together, so
    /// their packed streams are equally valid with a 64 KiB declaration. Only
    /// the dictionary bits and the header CRC16 are rewritten.
    func testWriterMadeSolidStreamsExtractWithA64KiBDeclaration() throws {
        var bytes = [UInt8](try TestFixtures.base64("rar4/solid_lz_rar300.rar"))
        let listing = try ArchiveReader.open(data: Data(bytes))
        for entry in listing.entries {
            let header = try XCTUnwrap(entry.formatSpecific["headerOffset"].flatMap(Int.init))
            let size = Int(bytes[header + 5]) | Int(bytes[header + 6]) << 8
            bytes[header + 3] &= ~UInt8(RAR4FileFlag.dictionaryMask)
            let checksum = CRC32.checksum(Array(bytes[(header + 2)..<(header + size)]))
            bytes[header] = UInt8(truncatingIfNeeded: checksum)
            bytes[header + 1] = UInt8(truncatingIfNeeded: checksum >> 8)
        }
        let reader = try ArchiveReader.open(data: Data(bytes))
        XCTAssertEqual(reader.entries.map(\.solidGroup), [0, 0])
        XCTAssertEqual(reader.entries.map { $0.formatSpecific["dictionarySize"] }, ["65536", "65536"])
        // The digests RAR4ReaderTests pins for the unmodified fixture.
        let expected = [
            "71c66fb47aa972a496cce5ea8be77f28ceb6733a7687d3247472350dec3b0120",
            "62de6306211cb0e6bd25c6fa452659e65f759b01fce630d027f5b781b14bd858",
        ]
        for index in [1, 0, 1] {
            XCTAssertEqual(try reader.read(reader.entries[index]).sha256Hex, expected[index])
        }
    }

    /// The official tool accepts the synthetic groups and produces the same bytes.
    func testSyntheticGroupsMatchTheRARExtractor() throws {
        try RAR5TestSupport.requireRAR()
        let directory = try ZipTestSupport.temporaryDirectory(label: "rar4-small-dictionary")
        defer { try? FileManager.default.removeItem(at: directory) }
        for flags in [Self.dictionary64KiB, Self.dictionary128KiB] {
            let fixture = makeFixture(dictionaryFlags: flags)
            let url = directory.appendingPathComponent("group-\(flags).rar")
            try fixture.data.write(to: url)
            for (index, payload) in fixture.payloads.enumerated() {
                let oracle = try ZipTestSupport.checkedRun(
                    RAR5TestSupport.executablePath, arguments: ["p", "-inul", url.path, "entry-\(index).bin"]
                ).standardOutput
                XCTAssertEqual(oracle.sha256Hex, payload.sha256Hex, "flags \(flags), entry \(index)")
            }
        }
    }

    // MARK: - Allocation rule

    func testAllocationSizeFrom128KiBEqualsTheFormerSharedRule() throws {
        for exponent in 1...6 {
            let size = 64 * 1_024 << exponent
            XCTAssertEqual(try RAR29Decoder.SolidState.allocationSize(for: UInt64(size)), size)
            XCTAssertEqual(try RAR5Decoder.allocationWindowSize(for: size), size)
        }
    }

    func testAllocationSizeOf64KiBIsTheDeclaredDictionary() throws {
        XCTAssertEqual(try RAR29Decoder.SolidState.allocationSize(for: 64 * 1_024), 64 * 1_024)
        // The other families keep their own rules.
        XCTAssertEqual(try RAR15Decoder.SolidState.allocationSize(for: 64 * 1_024), RAR15Decoder.windowSize)
        XCTAssertEqual(try RAR20Decoder.SolidState.allocationSize(for: 64 * 1_024), RAR20Decoder.windowSize)
        XCTAssertThrowsError(try RAR5Decoder.SolidState.allocationSize(for: 64 * 1_024)) {
            XCTAssertEqual($0 as? KaitoError, .unsupportedMethod(
                "RAR5 dictionary is outside the supported allocation range"
            ))
        }
    }
}

/// One version-29 LZ member with its own Huffman tables, and the bytes it
/// produces. Matches are resolved byte by byte against the group's history, so
/// the expected output never depends on the decoder's ring.
private struct SolidLZStream {
    private(set) var history: [UInt8]
    private let start: Int
    private var bytes: [UInt8] = []
    private var bitCount = 0

    var output: Data { Data(history[start...]) }
    var packed: Data { Data(bytes) }

    init(history: [UInt8]) {
        self.history = history
        start = history.count
        append(0, count: 2) // LZ, clear previous lengths.
        // The level tree gives each length 0...15 its own four-bit code. Main
        // codes are nine bits, distance codes six, low-distance and length five.
        for symbol in 0..<20 { append(symbol < 16 ? 4 : 0, count: 4) }
        for _ in 0..<299 { append(9, count: 4) }
        for _ in 0..<60 { append(6, count: 4) }
        for _ in 0..<(17 + 28) { append(5, count: 4) }
    }

    mutating func literals(_ data: Data) {
        for byte in data { append(Int(byte), count: 9) }
        history.append(contentsOf: data)
    }

    /// Length slot 27 with all five extra bits: 258 bytes, plus the one byte
    /// every distance from 8 KiB adds.
    mutating func longMatch(distance: Int) {
        append(271 + 27, count: 9)
        append(31, count: 5)
        // Slots 31 and 32 start at 49,153 (14 extra bits) and 65,537 (15).
        let (slot, base, extraBits) = distance <= 65_536 ? (31, 49_153, 14) : (32, 65_537, 15)
        let extra = distance - base
        precondition(extra >= 0 && extra < 1 << extraBits)
        append(slot, count: 6)
        append(extra >> 4, count: extraBits - 4)
        append(extra & 15, count: 5)
        for _ in 0..<259 { history.append(history[history.count - distance]) }
    }

    /// End of file; the next member of the group brings its own tables.
    mutating func finish() {
        append(256, count: 9)
        append(1, count: 2)
    }

    private mutating func append(_ value: Int, count: Int) {
        precondition(value >= 0 && value < 1 << count)
        for shift in stride(from: count - 1, through: 0, by: -1) {
            if bitCount.isMultiple(of: 8) { bytes.append(0) }
            if value & (1 << shift) != 0 { bytes[bytes.count - 1] |= 1 << (7 - bitCount % 8) }
            bitCount += 1
        }
    }
}
