import Foundation
import Synchronization
import XCTest
@testable import KaitoKit

final class ArchiveKeyDerivationScopeTests: XCTestCase {
    func testSevenZipReopenAndFreshInputShareDerivedKeysWithinOneBook() throws {
        let data = try TestFixtures.base64("sevenzip-kdf/distinct.7z")
        let limits = ReadLimits(maxSevenZipEntryKDFWork: 256)
        var options = ReaderOptions(password: "anypw")
        options.keyDerivationScope = ArchiveKeyDerivationScope(limits: limits)
        let first = try ArchiveReader.open(data: data, options: options)
        let expected = try first.read(first.entries[0])
        let worker = try first.reopen()
        XCTAssertEqual(try worker.read(worker.entries[0]), expected)
        let fresh = try ArchiveReader.open(data: data, options: options)
        XCTAssertEqual(try fresh.read(fresh.entries[0]), expected)
        XCTAssertThrowsError(try worker.read(worker.entries[1])) {
            XCTAssertEqual($0 as? KaitoError, .limitExceeded("7z book KDF work"))
        }
        options.keyDerivationScope = ArchiveKeyDerivationScope(limits: limits)
        let otherBook = try ArchiveReader.open(data: data, options: options)
        XCTAssertEqual(try otherBook.read(otherBook.entries[1]), expected)
    }

    func testRAR5IndependentWorkerAndFreshOpenReuseNormalPasswordCandidates() throws {
        let data = try TestFixtures.base64("rar5/password-full-p.rar")
        let limits = ReadLimits(maxRAR5EntryKDFWork: 66)
        var options = ReaderOptions(password: String(repeating: "e\u{301}", count: 65))
        options.keyDerivationScope = ArchiveKeyDerivationScope(limits: limits)
        let first = try ArchiveReader.open(data: data, options: options)
        let expected = try first.read(first.entries[0])
        let worker = try first.reopen()
        XCTAssertEqual(try worker.read(worker.entries[0]), expected)
        let reopenedFile = try ArchiveReader.open(data: data, options: options)
        XCTAssertEqual(try reopenedFile.read(reopenedFile.entries[0]), expected)
        XCTAssertThrowsError(try worker.read(worker.entries[1])) {
            XCTAssertEqual($0 as? KaitoError, .limitExceeded("RAR5 book KDF work"))
        }
    }

    func testConcurrentLookupsDeriveOnceAndRefundAnUnstartedRequest() async throws {
        let cache = ScopedKeyCache<String, Int>(capacity: 1, limit: 1, subject: "sample")
        XCTAssertThrowsError(try cache.value(for: "cancelled", work: 1) { throw CancellationError() })
        let derived = Mutex(0)
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    try cache.value(for: "shared", work: 1) { derived.withLock { $0 += 1 }; return 42 }
                }
            }
            for try await value in group { XCTAssertEqual(value, 42) }
        }
        XCTAssertEqual(derived.withLock { $0 }, 1)
    }
}
