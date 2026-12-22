import Darwin
import Foundation
@testable import KaitoKit
import XCTest

/// 小さな file を多数持つ tar の展開を測り、`ArchiveReader.extract` が entry ごとに払う固定費の内訳を `KAITOKIT-PROBE` 行で出す。
///
/// KAITOKIT_EXTRACTION_SCALE_PROBE=1 で動く（無ければ skip）。tar は三つの配置をその場で作る。
/// - `e03`: 100 directory × 空 file 50 個（Documentation/efficiency-proposals.md の E-03）
/// - `three_level`: 10 × 10 × 10 directory に 4 KiB の file を 5 個ずつ
/// - `depth4`: 一つの directory の下の 20 × 5 × 5 directory に 256 byte の file を 10 個ずつ
///
/// `extract` は空の directory への展開全体の時間。残りの区分は、展開し終えた木に対して本番と同じ関数を entry の順に
/// 呼び直した時間で、展開の経路に計測用の分岐を入れない。`share` は区分の時間を同じ回の `extract` で割った値の中央値。
/// - `root_key`: `stableExtractionRootKey`
/// - `url`: root の標準化、entry 名の分解、展開先 URL の組み立てと検査
/// - `create_root`・`open_root`: root の `createDirectory` と、`openRoot` から close まで
/// - `open_parent`: `ExtractionDirectoryCache` を通した親 directory の open と解放
/// - `volume_limit`・`free_space`: `destinationFreeSpaceReserve` を指定したときだけ走る問い合わせ 1 回分（`extract_reserve` に含まれる）
///
/// KAITOKIT_EXTRACTION_SCALE_PROBE_TAR_DIR=<dir> は、同じ配置と、data / resource fork の対 5,000・20,000・50,000 組の tar を
/// dir へ書くだけで測らない。`kaito extract` の新旧比較に使う。
final class ExtractionScaleProbeTests: XCTestCase {
    private struct Layout {
        let name: String
        let entries: [HandTarEntry]
    }

    private enum Phase: String, CaseIterable {
        case rootKey = "root_key", url, createRoot = "create_root", openRoot = "open_root", openParent = "open_parent"
        case volumeLimit = "volume_limit", freeSpace = "free_space"

        var needsReserve: Bool { self == .volumeLimit || self == .freeSpace }
    }

    func testPhaseShares() throws {
        guard ProcessInfo.processInfo.environment["KAITOKIT_EXTRACTION_SCALE_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_EXTRACTION_SCALE_PROBE=1 to measure extraction phases")
        }
        let temporary = try TarTestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temporary) }
        var reserving = ExtractionOptions()
        reserving.destinationFreeSpaceReserve = 0
        for layout in Self.layouts() {
            let reader = try ArchiveReader.open(data: TarTestSupport.makeTar(entries: layout.entries))
            XCTAssertEqual(reader.entries.count, layout.entries.count)
            var plain: [UInt64] = []
            var reserved: [UInt64] = []
            var phases: [Phase: [UInt64]] = [:]
            // 最初の一回は暖機として捨てる。
            for round in 0..<6 {
                let output = temporary.appendingPathComponent("\(layout.name)-\(round)", isDirectory: true)
                let plainTime = try extractAll(reader, to: output, options: ExtractionOptions())
                try verify(layout, below: output)
                let replayed = try replay(reader.entries, below: output)
                try FileManager.default.removeItem(at: output)
                let reservedTime = try extractAll(reader, to: output, options: reserving)
                try FileManager.default.removeItem(at: output)
                guard round > 0 else { continue }
                plain.append(plainTime)
                reserved.append(reservedTime)
                for (phase, time) in replayed { phases[phase, default: []].append(time) }
            }
            report(layout.name, "extract", plain, entries: reader.entries.count)
            report(layout.name, "extract_reserve", reserved, entries: reader.entries.count)
            for phase in Phase.allCases {
                let samples = try XCTUnwrap(phases[phase])
                report(layout.name, phase.rawValue, samples, entries: reader.entries.count,
                       share: zip(samples, phase.needsReserve ? reserved : plain).map { Double($0) / Double($1) })
            }
        }
    }

    func testWriteArchives() throws {
        guard let path = ProcessInfo.processInfo.environment["KAITOKIT_EXTRACTION_SCALE_PROBE_TAR_DIR"] else {
            throw XCTSkip("set KAITOKIT_EXTRACTION_SCALE_PROBE_TAR_DIR to write the probe archives")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for layout in Self.layouts() + [5_000, 20_000, 50_000].map(Self.resourceForkPairs) {
            let url = directory.appendingPathComponent(layout.name + ".tar")
            try TarTestSupport.makeTar(entries: layout.entries).write(to: url)
            print("KAITOKIT-PROBE\textraction\t\(layout.name)\ttar\t\(url.path)")
        }
    }

    private static func layouts() -> [Layout] {
        let block = Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        return [
            Layout(name: "e03", entries: (0..<5_000).map {
                HandTarEntry(name: "d\($0 / 50)/f\($0 % 50)")
            }),
            Layout(name: "three_level", entries: (0..<5_000).map {
                HandTarEntry(name: "a\($0 / 500)/b\($0 / 50 % 10)/c\($0 / 5 % 10)/f\($0 % 5)", contents: block)
            }),
            Layout(name: "depth4", entries: (0..<5_000).map {
                HandTarEntry(name: "top/a\($0 / 250)/b\($0 / 50 % 5)/c\($0 / 10 % 5)/f\($0 % 10)", contents: block.prefix(256))
            }),
        ]
    }

    private static func resourceForkPairs(_ count: Int) -> Layout {
        Layout(name: "forks_\(count)", entries: (0..<count).flatMap { index in
            let name = "d\(index / 100)/f\(index % 100)"
            return [
                HandTarEntry(name: name, contents: Data("data \(index)".utf8)),
                HandTarEntry(name: name + "/..namedfork/rsrc", contents: Data("resource \(index)".utf8)),
            ]
        })
    }

    private func extractAll(_ reader: ArchiveReader, to output: URL, options: ExtractionOptions) throws -> UInt64 {
        let start = now()
        for entry in reader.entries { _ = try reader.extract(entry, to: output, options: options) }
        return now() - start
    }

    /// 一つの entry の区分を本番の順に続けて呼び、区分ごとに合計する。
    private func replay(_ entries: [ArchiveEntry], below output: URL) throws -> [Phase: UInt64] {
        var times = [Phase: UInt64](uniqueKeysWithValues: Phase.allCases.map { ($0, 0) })
        let cache = ExtractionDirectoryCache()
        for entry in entries {
            var last = now()
            func finish(_ phase: Phase) {
                let end = now()
                times[phase]! += end - last
                last = now()
            }
            _ = ArchiveReader.stableExtractionRootKey(output)
            finish(.rootKey)
            let root = output.standardizedFileURL
            let components = try Extractor.safeComponents(for: entry.name, allowArchiveRoot: false)
            _ = try Extractor.destination(of: entry, components: components, below: root)
            finish(.url)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            finish(.createRoot)
            let handle = try ExtractionDirectoryAccess.openRoot(at: root.path)
            finish(.openRoot)
            do {
                let parent = try cache.open(Array(components.dropLast()), below: handle.descriptor, create: true)
                try parent.restoreMode()
            }
            finish(.openParent)
            _ = try Extractor.maximumDestinationFileSize(handle.descriptor)
            finish(.volumeLimit)
            _ = try Extractor.availableDestinationSpace(handle.descriptor)
            finish(.freeSpace)
            try handle.restoreMode()
            handle.close()
            finish(.openRoot)
        }
        return times
    }

    private func verify(_ layout: Layout, below output: URL) throws {
        for entry in layout.entries {
            guard try Data(contentsOf: output.appendingPathComponent(entry.name)) == entry.contents else {
                return XCTFail("\(layout.name): \(entry.name)")
            }
        }
    }

    private func report(_ layout: String, _ metric: String, _ samples: [UInt64], entries: Int, share: [Double]? = nil) {
        let middle = Double(median(samples))
        var line = "KAITOKIT-PROBE\textraction\t\(layout)\t\(metric)"
        line += String(format: "\tms\t%.2f\tus_per_entry\t%.2f", middle / 1e6, middle / 1e3 / Double(entries))
        if let share { line += String(format: "\tshare\t%.3f", median(share)) }
        print(line)
        print("KAITOKIT-PROBE\textraction\t\(layout)\t\(metric)\tsamples_ns\t\(samples.map(String.init).joined(separator: ","))")
    }

    private func median<Value: Comparable>(_ values: [Value]) -> Value { values.sorted()[values.count / 2] }

    private func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
}
