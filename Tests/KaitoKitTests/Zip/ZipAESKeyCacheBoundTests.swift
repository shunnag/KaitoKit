import Foundation
@testable import KaitoKit
import XCTest

/// 認証を通った AES の派生鍵の cache: 件数の上限と追い出し、password を変えたときの破棄。
final class ZipAESKeyCacheBoundTests: XCTestCase {
    private let password = "KaitoFuzz"
    /// 7z の鍵の cache（`SevenZipAESKeyCache.capacity`）と同じ件数。
    private let capacity = 64

    func testCacheStaysWithinItsCapacityAndEvictedKeysAreDerivedAgain() throws {
        let count = capacity * 2 + 3
        let bytes = try archive(count: count)
        for threads in [1, 4] {
            let options = ReaderOptions(password: password, decodeThreads: threads)
            let reader = try ZipReader(source: DataByteSource(bytes), options: options)
            func read(_ index: Int) throws -> Data {
                try reader.stream(for: reader.entries[index], limits: options.limits).readAll()
            }
            var largest = 0
            for index in 0..<count {
                XCTAssertEqual(try read(index), plain(index), "threads=\(threads) entry=\(index)")
                largest = max(largest, try cachedSalts(reader).count)
            }
            XCTAssertEqual(largest, capacity, "threads=\(threads)")
            XCTAssertEqual(try cachedSalts(reader), Set((count - capacity..<count).map(salt)), "threads=\(threads)")

            // 残っている鍵を使っても順番は変わらず、追い出した鍵は導出し直して最も古い枠に入る。
            XCTAssertEqual(try read(count - capacity), plain(count - capacity))
            for index in [0, 5, 0] { XCTAssertEqual(try read(index), plain(index), "threads=\(threads) entry=\(index)") }
            XCTAssertEqual(try cachedSalts(reader), Set((Array(count - capacity + 2..<count) + [0, 5]).map(salt)),
                           "threads=\(threads)")
        }
    }

    func testAKeyAuthenticatedTwiceTakesOneSlot() throws {
        let reader = try ZipReader(source: DataByteSource(archive(count: capacity + 1)),
                                   options: ReaderOptions(password: password, decodeThreads: 1))
        // どちらの stream も鍵が cache に入る前に開き、読み終えたときに同じ鍵を入れる。
        let streams = try (0..<2).map { _ in try reader.stream(for: reader.entries[0], limits: ReadLimits()) }
        for stream in streams { XCTAssertEqual(try stream.readAll(), plain(0)) }
        XCTAssertEqual(try cachedSalts(reader), [salt(0)])
        for index in 1..<capacity {
            XCTAssertEqual(try reader.stream(for: reader.entries[index], limits: ReadLimits()).readAll(), plain(index))
        }
        XCTAssertEqual(try cachedSalts(reader), Set((0..<capacity).map(salt)))
        XCTAssertEqual(try reader.stream(for: reader.entries[capacity], limits: ReadLimits()).readAll(), plain(capacity))
        XCTAssertEqual(try cachedSalts(reader), Set((1...capacity).map(salt)))
    }

    func testChangingThePasswordBytesClearsTheCache() throws {
        let reader = try ZipReader(source: DataByteSource(archive(count: 3)),
                                   options: ReaderOptions(password: password, decodeThreads: 1))
        func fill() throws {
            for (index, entry) in reader.entries.enumerated() {
                XCTAssertEqual(try reader.stream(for: entry, limits: ReadLimits()).readAll(), plain(index))
            }
            XCTAssertEqual(try cachedSalts(reader).count, 3)
        }
        try fill()
        reader.setPassword(password)
        XCTAssertEqual(try cachedSalts(reader).count, 3)
        for other in ["wrong", nil] {
            reader.setPassword(other)
            XCTAssertEqual(try cachedSalts(reader), [])
            XCTAssertThrowsError(try reader.stream(for: reader.entries[0], limits: ReadLimits()).readAll()) {
                XCTAssertEqual($0 as? KaitoError, other == nil ? .passwordRequired : .wrongPassword)
            }
            reader.setPassword(password)
            XCTAssertEqual(try cachedSalts(reader), [])
            try fill()
        }
    }

    // MARK: - 補助

    private func cachedSalts(_ reader: ZipReader) throws -> Set<Data> {
        let cache = try XCTUnwrap(Mirror(reflecting: reader).children.first { $0.label == "aesDerivedKeyCache" }?.value
            as? [WinZipAESKeyCacheKey: WinZipAESDerivedKeys])
        XCTAssertTrue(cache.keys.allSatisfy { $0.passwordBytes == Data(password.utf8) })
        return Set(cache.keys.map(\.salt))
    }

    private func plain(_ index: Int) -> Data { Data((0..<(index % 40 + 1)).map { UInt8(truncatingIfNeeded: $0 + index) }) }

    /// entry ごとに違う 16 byte の salt。
    private func salt(_ index: Int) -> Data { Data((0..<16).map { UInt8(truncatingIfNeeded: index &+ $0 * 31) }) }

    private func archive(count: Int) throws -> Data {
        let extra = try ZipTestSupport.extraField(identifier: 0x9901, payload: Data([2, 0, 0x41, 0x45, 3, 0, 0]))
        return try ZipTestSupport.makeArchive(entries: (0..<count).map { index in
            let saltBytes = salt(index)
            let keys = try WinZipAESDerivedKeys.derive(
                for: WinZipAESKeyCacheKey(password: password, salt: saltBytes, strength: .aes256))
            var ctr = try WinZipAESCTR(encryptionKey: keys.encryptionKey)
            let ciphertext = try ctr.transform(plain(index))
            let tag = Data(CommonCryptoPrimitives.hmacSHA1(data: ciphertext, key: keys.authenticationKey).prefix(10))
            return HandZipEntry(name: "entry-\(index)", uncompressedData: plain(index),
                                compressedData: saltBytes + keys.passwordVerifier + ciphertext + tag, method: 99, flags: 0x0801,
                                localExtra: extra, centralExtra: extra, centralCRC32: 0, localCRC32: 0)
        })
    }
}
