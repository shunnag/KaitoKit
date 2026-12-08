import Foundation
import XCTest
@testable import KaitoKit

final class SevenZipRandomEntryTests: XCTestCase {
    // Use the existing corrupt-middle codec fixture. Entries after a dictionary reset
    // have independent bytes, and individual entry CRCs are present.
    private func fixture() throws -> SevenZipParallelTestSupport.Fixture {
        let first = Data(repeating: 65, count: 65_003)
        let prefix = Data(repeating: 66, count: 65_019)
        let last = Data(repeating: 67, count: 65_021)
        let tail = Data(repeating: 68, count: 65_001)
        var compressed = try Hex.data("e00011000800003099abddc0cb070000")
        compressed.removeLast()
        compressed[0] = 0xC0
        compressed[6] = 1
        return SevenZipParallelTestSupport.Fixture(
            packed: SevenZipParallelTestSupport.rawUnit(first) + SevenZipParallelTestSupport.rawUnit(prefix)
                + compressed + SevenZipParallelTestSupport.rawUnit(last) + SevenZipParallelTestSupport.rawUnit(tail) + Data([0]),
            payloads: [first, prefix + Data("abcabcabcabcabcabc".utf8), last, tail])
    }

    private func reader(_ f: SevenZipParallelTestSupport.Fixture) throws -> ArchiveReader {
        var options = ReaderOptions(decodeThreads: 4)
        options.inputLatency = .high
        return try ArchiveReader.open(data: f.archive(), options: options)
    }

    func testIndividualEntryCanSkipAnUnrelatedIndependentUnit() throws {
        let f = try fixture()
        let r = try reader(f)
        XCTAssertEqual(try r.streamForRandomAccess(r.entries[0]).readAll(), f.payloads[0])
        XCTAssertEqual(try r.streamForRandomAccess(r.entries[2]).readAll(), f.payloads[2])
        XCTAssertEqual(try r.streamForRandomAccess(r.entries[3]).readAll(), f.payloads[3])
        let all = try reader(f)
        XCTAssertEqual(try all.stream(all.entries[0]).readAll(), f.payloads[0])
        XCTAssertThrowsError(try all.stream(all.entries[2]).readAll())
        XCTAssertThrowsError(try all.stream(all.entries[1]).readAll())
    }

    func testInitialRandomReadAndSubsequentNormalReadRespectTheirOwnScopes() throws {
        let f = try fixture()
        let r = try reader(f)
        XCTAssertEqual(try r.streamForRandomAccess(r.entries[2]).readAll(), f.payloads[2])
        XCTAssertThrowsError(try r.read(r.entries[3]))
    }

    func testMandatoryPackedCRCAndMissingEntryCRC() throws {
        let f = try fixture()
        var options = ReaderOptions(decodeThreads: 4)
        options.inputLatency = .high
        let badPack = try ArchiveReader.open(data: f.archive(packedCRC: CRC32.checksum(f.packed) ^ 1), options: options)
        XCTAssertThrowsError(try badPack.streamForRandomAccess(badPack.entries[2]).readAll()) {
            XCTAssertEqual($0 as? KaitoError, .checksumMismatch(entry: -1))
        }
        let noEntryChecksum = try ArchiveReader.open(data: f.archive(includeEntryCRCs: false), options: options)
        XCTAssertThrowsError(try noEntryChecksum.streamForRandomAccess(noEntryChecksum.entries[2]).readAll())
    }

    func testRandomStreamReadAllPreservesTheEntryMemoryLimit() throws {
        let parts = SevenZipParallelTestSupport.raw(sizes: Array(repeating: 16_000, count: 6))
        let target = parts.payloads.dropFirst(2).reduce(into: Data()) { $0.append($1) }
        let f = SevenZipParallelTestSupport.Fixture(
            packed: parts.packed, payloads: [parts.payloads[0], parts.payloads[1], target])
        var options = ReaderOptions(limits: ReadLimits(maxInMemorySize: 32_768), decodeThreads: 4)
        options.inputLatency = .high
        let r = try ArchiveReader.open(data: f.archive(), options: options)
        XCTAssertThrowsError(try r.streamForRandomAccess(r.entries[2]).readAll()) { error in
            guard case KaitoError.limitExceeded = error else {
                return XCTFail("expected the entry memory limit, got \(error)")
            }
        }
    }

    func testFiltersAndEncryptionDisableIndependentEntryResume() throws {
        var f = try fixture()
        XCTAssertTrue(try f.factory(workers: 4).canSeekToIndependentEntry)
        f.filters = [([3], [0])]
        XCTAssertFalse(try f.factory(workers: 4).canSeekToIndependentEntry)
        f.filters = []
        f.aesPlaintextSize = UInt64(f.packed.count)
        XCTAssertFalse(try f.factory(workers: 4).canSeekToIndependentEntry)
    }

    func testIndependentReadHonorsCancellation() async throws {
        let f = try fixture()
        let job = Task.detached {
            var options = ReaderOptions(decodeThreads: 4)
            options.inputLatency = .high
            let r = try ArchiveReader.open(data: f.archive(), options: options)
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try r.streamForRandomAccess(r.entries[2]).readAll()
        }
        do { try await job.value; XCTFail("expected cancellation") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testEntryCRCAndFolderIntegrityStillApply() throws {
        var f = try fixture()
        f.entryCRCs = f.payloads.map { CRC32.checksum($0) }
        f.entryCRCs![2] ^= 1
        let r = try reader(f)
        _ = try r.streamForRandomAccess(r.entries[0]).readAll()
        XCTAssertThrowsError(try r.streamForRandomAccess(r.entries[2]).readAll()) {
            XCTAssertEqual($0 as? KaitoError, .checksumMismatch(entry: 2))
        }
        f.folderCRC = CRC32.checksum(f.output)
        let strict = try reader(f)
        _ = try strict.streamForRandomAccess(strict.entries[0]).readAll()
        XCTAssertThrowsError(try strict.streamForRandomAccess(strict.entries[2]).readAll())
    }

    func testNoUsableResetCannotSkipCorruptData() throws {
        let f = try fixture()
        var options = ReaderOptions(decodeThreads: 1)
        options.inputLatency = .high
        let r = try ArchiveReader.open(data: f.archive(), options: options)
        _ = try r.streamForRandomAccess(r.entries[0]).readAll()
        XCTAssertThrowsError(try r.streamForRandomAccess(r.entries[2]).readAll())
    }
}
