import Darwin
import Foundation
@testable import KaitoKit
import XCTest

final class EntryStreamProbePinTests: XCTestCase {
    /// payload を返した後の 1 byte の read に `probe` を返し、`finishesAfterProbe` なら終端する。
    private final class Scripted: Decompressor {
        var payload: Int
        let probe: Int
        let finishesAfterProbe: Bool
        var isFinished = false
        var probes = 0
        init(payload: Int, probe: Int, finishesAfterProbe: Bool) {
            self.payload = payload; self.probe = probe; self.finishesAfterProbe = finishesAfterProbe
        }
        func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
            if payload > 0 {
                let count = min(payload, buffer.count)
                buffer[..<count].initializeMemory(as: UInt8.self, repeating: 7)
                payload -= count
                return count
            }
            XCTAssertEqual(buffer.count, 1)
            probes += 1
            if finishesAfterProbe { isFinished = true }
            return probe
        }
    }
    private enum Mode: CaseIterable { case declared, entryLimit, aggregateLimit }

    private func outcome(_ mode: Mode, probe: Int, finishes: Bool) throws -> (KaitoError?, Int, Int) {
        let decoder = Scripted(payload: 4, probe: probe, finishesAfterProbe: finishes)
        var limits = ReadLimits()
        limits.maxEntrySize = mode == .aggregateLimit ? 100 : 4
        let stream = try EntryStream(decompressor: decoder, length: mode == .declared ? 4 : nil,
                                     expectedCRC32: nil, entryIndex: 3, limits: limits)
        var exceeded = 0
        if mode == .aggregateLimit {
            stream.observeProducedSize(availableAdditionalSize: { 4 - $0 }, didProduce: { _ in }, didExceedLimit: { exceeded += 1 })
        }
        var buffer = [UInt8](repeating: 0, count: 16)
        var failure: KaitoError?
        do {
            while try buffer.withUnsafeMutableBytes({ try stream.read(into: $0) }) > 0 {}
            XCTAssertEqual(stream.remaining, 0)
        } catch { failure = error as? KaitoError }
        XCTAssertEqual(decoder.probes, 1)
        return (failure, exceeded, decoder.probes)
    }

    func testProbePrecedence() throws {
        for mode in Mode.allCases {
            for finishes in [false, true] {
                for invalid in [-1, 2] {
                    let result = try outcome(mode, probe: invalid, finishes: finishes)
                    XCTAssertEqual(result.0, .malformed("decompressor returned an invalid byte count"), "\(mode)")
                    XCTAssertEqual(result.1, 0)
                }
                let extra = try outcome(mode, probe: 1, finishes: finishes)
                switch mode {
                case .declared: XCTAssertEqual(extra.0, .malformed("entry output exceeds its declared size"))
                case .entryLimit: XCTAssertEqual(extra.0, .limitExceeded("entry size"))
                case .aggregateLimit: XCTAssertEqual(extra.0, .limitExceeded("total uncompressed size"))
                }
                XCTAssertEqual(extra.1, mode == .aggregateLimit ? 1 : 0)
            }
            XCTAssertEqual(try outcome(mode, probe: 0, finishes: false).0, .truncated, "\(mode)")
            XCTAssertNil(try outcome(mode, probe: 0, finishes: true).0, "\(mode)")
        }
    }

    func testVolumeLimitMatchesDirectQuery() throws {
        let root = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let handle = try ExtractionDirectoryAccess.openRoot(at: root.path)
        let direct = try root.resourceValues(forKeys: [.volumeMaximumFileSizeKey]).volumeMaximumFileSize
        for _ in 0..<3 { XCTAssertEqual(try ExtractionVolume.maximumFileSize(on: handle.descriptor), direct.map(UInt64.init)) }
        var volume = statfs(), info = stat()
        XCTAssertEqual(fstatfs(handle.descriptor, &volume), 0)
        XCTAssertEqual(fstat(handle.descriptor, &info), 0)
        print("TMP-LIMIT", direct as Any, volume.f_fsid.val.0, volume.f_fsid.val.1, info.st_dev)
        XCTAssertEqual(volume.f_fsid.val.0, info.st_dev)
        XCTAssertThrowsError(try ExtractionVolume.maximumFileSize(on: -1)) { XCTAssertEqual($0 as? KaitoError, .io(EBADF)) }
    }
}
