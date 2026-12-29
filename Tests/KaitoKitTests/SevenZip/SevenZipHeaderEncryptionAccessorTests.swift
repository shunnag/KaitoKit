import Foundation
@_spi(SevenZipEditLayout) @testable import KaitoKit
import XCTest

/// `sevenZipHeaderIsEncrypted()` が、編集用の snapshot と同じ条件で nil になり、その header と同じ値を返すことを固定する。
final class SevenZipHeaderEncryptionAccessorTests: XCTestCase {
    /// 平文・圧縮だけ・暗号化した header の代表。
    private let headerForms: [(name: String, isEncrypted: Bool)] = [
        ("g_plain.7z", false), ("z_default.7z", false), ("g_aesh.7z", true), ("z_aesh.7z", true), ("z_aesonlyh.7z", true)
    ]

    private func options(recording: Bool = true) -> ReaderOptions {
        var options = ReaderOptions(password: "secret", scanForSFXInData: true)
        options.recordsSevenZipEditLayout = recording
        return options
    }

    private func bytes(_ name: String) throws -> Data {
        try Data(contentsOf: SevenZipGoldenCorpus.root.appendingPathComponent(name))
    }

    /// 開いた reader と、それを開き直した reader の両方で確かめる。
    private func assertAccessor(_ reader: ArchiveReader, returns expected: Bool?, _ message: String,
                                file: StaticString = #filePath, line: UInt = #line) throws {
        for reader in [reader, try reader.reopen()] {
            XCTAssertEqual(reader.sevenZipHeaderIsEncrypted(), expected, message, file: file, line: line)
            XCTAssertEqual(reader.sevenZipEditingSnapshot()?.header.isEncrypted, expected, message, file: file, line: line)
        }
    }

    func testEveryFrozenArchiveMatchesItsSnapshot() throws {
        let encrypted: Set = ["g_aesh.7z", "z_aesh.7z", "z_aeshdirs.7z", "z_aesonlyh.7z"]
        let archives = try SevenZipGoldenCorpus.archives().filter { $0.lastPathComponent != "empty_7zz.7z" }
        XCTAssertEqual(archives.count, 32)
        for url in archives {
            let name = url.lastPathComponent
            try assertAccessor(ArchiveReader.open(url: url, options: options()), returns: encrypted.contains(name), name)
        }
    }

    func testPrefixedArchivesMatchTheirSnapshots() throws {
        let prefix = try bytes("sfx.7z").prefix(4096)
        for (name, isEncrypted) in headerForms {
            let reader = try ArchiveReader.open(data: prefix + bytes(name), options: options())
            XCTAssertEqual(reader.sevenZipEditingSnapshot()?.baseOffset, 4096, name)
            try assertAccessor(reader, returns: isEncrypted, name)
        }
    }

    func testReadersWithoutASnapshotReturnNil() throws {
        for (name, _) in headerForms {
            let archive = try bytes(name), directory = try SevenZipTestSupport.temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            try assertAccessor(ArchiveReader.open(data: archive, options: options(recording: false)), returns: nil, name + " not recorded")

            let gate = directory.appendingPathComponent("split.7z.001")
            try archive.prefix(archive.count / 2).write(to: gate)
            try archive.dropFirst(archive.count / 2).write(to: directory.appendingPathComponent("split.7z.002"))
            let split = try ArchiveReader.open(url: gate, options: options())
            XCTAssertNotNil(split.volumeSet, name)
            try assertAccessor(split, returns: nil, name + " split")

            let source = DataByteSource(archive)
            let joined = try ConcatenatedByteSource(segments: [
                SourceSegment(source: source, offset: 0, length: source.length)
            ], maximumLength: .max, label: "7z test")
            try assertAccessor(ArchiveReader.open(source: joined, options: options()), returns: nil, name + " joined")
        }
        let tar = try TarTestSupport.makeTar(entries: [HandTarEntry(name: "a", contents: Data())])
        try assertAccessor(ArchiveReader.open(data: tar, options: options()), returns: nil, "tar")
    }

    func testAccessorNeitherReadsNorNeedsThePassword() throws {
        for (name, isEncrypted) in headerForms {
            let source = CountingByteSource(DataByteSource(try bytes(name)))
            let reader = try ArchiveReader.open(source: source, options: options())
            source.reset()
            reader.password = nil
            try assertAccessor(reader, returns: isEncrypted, name)
            XCTAssertEqual(source.bytesRead, 0, name)
        }
    }
}
