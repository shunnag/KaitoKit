@testable import KaitoKit
import XCTest

final class BoundedFIFOCacheTests: XCTestCase {
    func testEvictsInInsertionOrderRegardlessOfHits() {
        var cache = BoundedFIFOCache<Int, String>(capacity: 3)
        XCTAssertEqual(cache.capacity, 3)
        XCTAssertNil(cache.value(for: 1))
        for key in 1...3 { cache.insert("v\(key)", for: key) }
        XCTAssertEqual((1...3).map { cache.value(for: $0) }, ["v1", "v2", "v3"])
        // 当たりは寿命を延ばさない。
        XCTAssertEqual(cache.value(for: 1), "v1")
        // 枠を二周する間、常に直近の 3 件だけが残る。
        for key in 4...9 {
            cache.insert("v\(key)", for: key)
            XCTAssertEqual((1...key).filter { cache.value(for: $0) != nil }, Array(key - 2...key))
        }
        XCTAssertEqual(cache.value(for: 9), "v9")
    }

    func testReplacingAKeyKeepsItsPlaceInTheOrder() {
        var cache = BoundedFIFOCache<Int, String>(capacity: 2)
        cache.insert("a", for: 1)
        cache.insert("b", for: 2)
        cache.insert("a2", for: 1)
        XCTAssertEqual(cache.value(for: 1), "a2")
        XCTAssertEqual(cache.value(for: 2), "b")
        cache.insert("c", for: 3)
        XCTAssertNil(cache.value(for: 1))
        XCTAssertEqual(cache.value(for: 2), "b")
    }

    func testMakesAValueOnlyOnAMissAndKeepsNothingAfterAnError() {
        struct Failure: Error {}
        var cache = BoundedFIFOCache<String, Int>(capacity: 1)
        var made = 0
        func make() -> Int { made += 1; return made }
        XCTAssertThrowsError(try cache.value(for: "a", orInsert: { throw Failure() }))
        XCTAssertNil(cache.value(for: "a"))
        XCTAssertEqual(cache.value(for: "a", orInsert: make), 1)
        XCTAssertEqual(cache.value(for: "a", orInsert: make), 1)
        XCTAssertEqual(cache.value(for: "b", orInsert: make), 2)
        XCTAssertEqual(cache.value(for: "a", orInsert: make), 3)
        // 失敗した作成は、残っている枠も捨てない。
        XCTAssertThrowsError(try cache.value(for: "c", orInsert: { throw Failure() }))
        XCTAssertEqual(cache.value(for: "a"), 3)
    }

    func testReturnedValuesShareStorageUntilMutated() {
        func address(_ bytes: [UInt8]) -> UnsafePointer<UInt8>? { bytes.withUnsafeBufferPointer(\.baseAddress) }
        var cache = BoundedFIFOCache<Int, [UInt8]>()
        let first = cache.value(for: 1) { [1, 2, 3] }
        var second = cache.value(for: 1) { [] }
        XCTAssertEqual(address(first), address(second))
        second[0] = 9
        XCTAssertNotEqual(address(first), address(second))
        XCTAssertEqual(cache.value(for: 1), [1, 2, 3])
        XCTAssertEqual(first, [1, 2, 3])
        // cache 自体も値型で、写しへの変更は元に及ばない。
        var copy = cache
        copy.insert([4], for: 1)
        copy.insert([5], for: 2)
        XCTAssertEqual(cache.value(for: 1), [1, 2, 3])
        XCTAssertNil(cache.value(for: 2))
    }
}
