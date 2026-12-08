import Foundation
@testable import KaitoKit
import XCTest

final class SolidOutputHistoryTests: XCTestCase {
    func testSevenZipRetainsSkippedOutputWithinSharedBudget() throws { try exercise(sevenZip: true) }
    func testRAR5RetainsVerifiedMembersWithinSharedBudget() throws { try exercise(sevenZip: false) }

    func testArenaReservationsAreBoundedAcrossIndependentBudgetsAndReleased() throws {
        let arenas = (0..<4).map { _ in ParallelDecodeMemoryBudget(capacity: 4 << 20) }
        var histories = try arenas.map { try XCTUnwrap(SolidOutputHistory(budget: $0, maximumSize: 8 << 20)) }
        let other = ParallelDecodeMemoryBudget(capacity: 4 << 20)
        XCTAssertNil(SolidOutputHistory(budget: other, maximumSize: 4 << 20))
        XCTAssertEqual(other.availableBytes, other.capacity)
        histories.removeAll()
        XCTAssertTrue(arenas.allSatisfy { $0.availableBytes == $0.capacity })
        XCTAssertNotNil(SolidOutputHistory(budget: other, maximumSize: 4 << 20))
    }

    func testEncryptedSevenZipDataAndHeadersNeverReservePlaintextStorage() throws {
        try SevenZipTestSupport.requireSevenZip()
        let dir = try ZipTestSupport.temporaryDirectory(label: "protected-solid-history")
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = Data(repeating: 65, count: 32 << 10)
        for name in ["a.txt", "b.txt"] { _ = try ZipTestSupport.write(data, relativePath: name, below: dir) }
        for hideNames in [false, true] {
            let path = dir.appendingPathComponent("protected-\(hideNames).7z")
            try SevenZipTestSupport.makeArchive(sourceDirectory: dir, paths: ["a.txt", "b.txt"], archiveURL: path,
                options: ["-ms=on", "-pfixture", hideNames ? "-mhe=on" : "-mhe=off"])
            let budget = ParallelDecodeMemoryBudget(capacity: 256 << 10)
            var options = ReaderOptions(password: hideNames ? "fixture" : nil)
            options.solidHistoryBudget = budget
            let reader = try ArchiveReader.open(url: path, options: options)
            reader.password = "fixture"
            XCTAssertEqual(try reader.read(reader.entries[1]), data)
            XCTAssertEqual(budget.availableBytes, budget.capacity)
        }
    }

    private func exercise(sevenZip: Bool) throws {
        let root = try ZipTestSupport.temporaryDirectory(label: "solid-history")
        defer { try? FileManager.default.removeItem(at: root) }
        var payloads: [String: Data] = [:]
        for index in 0..<12 {
            let name = String(format: "%02d.%@", index, index.isMultiple(of: 2) ? "txt" : "log")
            let line = Array("Panel \(index), chapter \(index / 3).\n".utf8)
            let data = Data((0..<(16 << 10)).map { line[$0 % line.count] })
            _ = try ZipTestSupport.write(data, relativePath: name, below: root)
            payloads[name] = data
        }
        let path = root.appendingPathComponent(sevenZip ? "book.7z" : "book.rar")
        let names = payloads.keys.sorted()
        if sevenZip {
            try SevenZipTestSupport.requireSevenZip()
            try SevenZipTestSupport.makeArchive(sourceDirectory: root, paths: names, archiveURL: path,
                options: ["-ms=on", "-mqs=on", "-m0=lzma2"])
        } else {
            try RAR5TestSupport.makeGeneratedArchive(sourceDirectory: root, paths: names, archiveURL: path,
                options: ["-m3", "-s", "-md1m", "-htb"])
        }
        let source = CountingByteSource(DataByteSource(data: try Data(contentsOf: path)))
        let budget = ParallelDecodeMemoryBudget(capacity: 256 << 10)
        func reads(history: Bool, displayOrder: Bool = false) throws -> UInt64 {
            var options = ReaderOptions(decodeThreads: 1)
            if history { options.solidHistoryBudget = budget }
            let reader = try ArchiveReader.open(source: source, options: options)
            XCTAssertEqual(Set(reader.entries.map(\.solidGroup)), [0])
            let order: [ArchiveEntry]
            if displayOrder {
                order = reader.entries.sorted { $0.name < $1.name }
                XCTAssertNotEqual(order.map(\.name), reader.entries.map(\.name))
            } else {
                let last = try XCTUnwrap(reader.entries.last)
                XCTAssertEqual(try reader.read(last), payloads[last.name])
                order = reader.entries.dropLast().reversed()
            }
            source.reset()
            for entry in order {
                XCTAssertEqual(try reader.read(entry), payloads[entry.name])
            }
            let packed = source.bytesRead
            if history {
                XCTAssertLessThan(budget.availableBytes, budget.capacity)
                XCTAssertGreaterThan(budget.availableBytes, 0, "small groups only reserve their own working set")
                let stale = try reader.stream(reader.entries[1])
                let current = try reader.stream(reader.entries[2])
                var scratch = [UInt8](repeating: 0, count: 32)
                XCTAssertThrowsError(try scratch.withUnsafeMutableBytes { try stale.read(into: $0) })
                XCTAssertEqual(try current.readAll(), payloads[reader.entries[2].name])
                let beforePassword = try reader.stream(reader.entries[3])
                reader.password = "test-credentials"
                _ = try reader.read(reader.entries[4])
                XCTAssertThrowsError(try scratch.withUnsafeMutableBytes { try beforePassword.read(into: $0) })
                XCTAssertEqual(budget.availableBytes, budget.capacity)
            }
            return packed
        }
        let baseline = try reads(history: false)
        let cached = try reads(history: true)
        print("solid history \(sevenZip ? "7z" : "RAR5") 11 reverse members, packed input bytes \(baseline) -> \(cached)")
        XCTAssertGreaterThan(baseline, 0)
        XCTAssertEqual(cached, 0)
        let reordered = try reads(history: false, displayOrder: true)
        let reorderedCached = try reads(history: true, displayOrder: true)
        print("solid history \(sevenZip ? "7z" : "RAR5") filename order, packed input bytes \(reordered) -> \(reorderedCached)")
        XCTAssertLessThan(reorderedCached, reordered)
        XCTAssertEqual(budget.availableBytes, budget.capacity)
    }
}
