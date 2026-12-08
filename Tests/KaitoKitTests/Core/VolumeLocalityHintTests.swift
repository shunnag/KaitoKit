import Darwin
import Foundation
import XCTest
@testable import KaitoKit

final class VolumeLocalityHintTests: XCTestCase {
    private func file() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        try Data([1, 2, 3]).write(to: url)
        return url
    }
    func testTemporaryFileIsLocal() throws {
        XCTAssertFalse(byteSourceIsOnNonLocalVolume(try FileByteSource(url: file())))
    }
    func testHintCapturedAtOpenNotPerRead() throws {
        let counter = HintCounter()
        let url = try file()
        let moved = url.appendingPathExtension("moved")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: moved)
        }
        try FileByteSource.$testingVolumeIsLocal.withValue({ _ in counter.increment(); return false }) {
            let source = try FileByteSource(url: url, accessPolicy: .bounded)
            XCTAssertTrue(byteSourceIsOnNonLocalVolume(source))
            XCTAssertEqual(counter.value, 1)
            for _ in 0..<3 {
                XCTAssertEqual(try readByteRange(source: source, offset: 0, count: 1), [1])
            }
            FileAccessPolicy.releaseIdleCachedHandles()
            try FileManager.default.moveItem(at: url, to: moved)
            XCTAssertEqual(try readByteRange(source: source, offset: 0, count: 3), [1, 2, 3])
            XCTAssertTrue(byteSourceIsOnNonLocalVolume(source))
            FileAccessPolicy.releaseIdleCachedHandles()
            try Data([9, 8, 7]).write(to: url)
            XCTAssertThrowsError(try readByteRange(source: source, offset: 0, count: 3)) {
                XCTAssertEqual($0 as? KaitoError, .io(ESTALE))
            }
            XCTAssertTrue(byteSourceIsOnNonLocalVolume(source))
            XCTAssertEqual(counter.value, 1)
        }
    }
    func testBoundedRebasedConcatenatedForwardHint() throws {
        let source = CallCountingByteSource(DataByteSource(data: Data([1, 2, 3])), reportsNonLocalVolume: true)
        let bounded = try BoundedByteSource(source: source, baseOffset: 0, length: 2)
        let rebased = try RebasedByteSource(source: bounded, baseOffset: 1)
        let joined = try ConcatenatedByteSource(segments: [SourceSegment(source: rebased, offset: 0, length: 1)], maximumLength: 100, label: "test")
        for view: any ByteSource in [bounded, rebased, joined] { XCTAssertTrue(byteSourceIsOnNonLocalVolume(view)) }
    }
    func testDataByteSourceIsLocal() {
        XCTAssertFalse(byteSourceIsOnNonLocalVolume(DataByteSource(data: Data())))
    }
}

private final class HintCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
