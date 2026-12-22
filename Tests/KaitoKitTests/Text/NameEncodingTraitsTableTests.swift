import Dispatch
import Foundation
@testable import KaitoKit
import XCTest

/// 名前判定が先に求めておく表が元の定義と一致することを、BMP の全 scalar で確かめる。
/// KAITOKIT_NAME_COLD_START_PROBE=1 なら、新しい process の最初の判定と二回目、表ごとの構築の時間を
/// `KAITOKIT-PROBE` 行で出す（release のみ。無ければ skip）。
final class NameEncodingTraitsTableTests: XCTestCase {
    func testTableMatchesMakeTraitsForEveryBMPScalar() {
        let table = NameEncodingScorer.basicTraits
        XCTAssertEqual(table.count, 0x10000)
        // Traits に field を足したら、sameTraits の比較にも足す。
        XCTAssertEqual(Mirror(reflecting: table[0x41]).children.count, 14)
        let mismatches = table.indices.filter { !sameTraits(table[$0], NameEncodingScorer.makeTraits(UInt32($0))) }
        XCTAssertEqual(mismatches, [])
    }

    func testPrecomputedCandidateFieldsMatchTheValuesByName() throws {
        for candidate in NameEncodingCandidates.all {
            let prior = try XCTUnwrap(NameEncodingScorer.Tuning.priors[candidate.name], candidate.name)
            XCTAssertEqual(candidate.prior.bitPattern, prior.bitPattern, candidate.name)
            XCTAssertEqual(NameEncodingScorer.prior(for: candidate).bitPattern, prior.bitPattern, candidate.name)
            XCTAssertEqual(candidate.isMac, candidate.name.contains("mac"), candidate.name)
            XCTAssertEqual(candidate.stripsDirectionControls, ["x-mac-arabic", "x-mac-farsi"].contains(candidate.name), candidate.name)
        }
        let indices = [
            ("cp950", NameEncodingCandidates.cp950Index), ("big5-hkscs", NameEncodingCandidates.hkscsIndex),
            ("windows-1251", NameEncodingCandidates.windows1251Index), ("x-mac-cyrillic", NameEncodingCandidates.macCyrillicIndex),
            ("windows-1252", NameEncodingCandidates.windows1252Index), ("iso-8859-15", NameEncodingCandidates.latin9Index),
            ("cp874", NameEncodingCandidates.cp874Index), ("windows-1254", NameEncodingCandidates.windows1254Index),
            ("windows-1255", NameEncodingCandidates.windows1255Index), ("viscii", NameEncodingCandidates.visciiIndex),
        ]
        for (name, index) in indices {
            XCTAssertEqual(NameEncodingCandidates.all.indices.filter { NameEncodingCandidates.all[$0].name == name }, [index], name)
        }
    }

    private func sameTraits(_ a: NameEncodingScorer.Traits, _ b: NameEncodingScorer.Traits) -> Bool {
        a.scalar == b.scalar && a.category == b.category && a.script == b.script
            && a.mainMask == b.mainMask && a.auxiliaryMask == b.auxiliaryMask
            && a.letter == b.letter && a.number == b.number && a.mark == b.mark
            && a.upper == b.upper && a.lower == b.lower && a.vowel == b.vowel
            && a.bad == b.bad && a.acute == b.acute && a.alphabetFlags == b.alphabetFlags
    }

    /// 書庫の標本は、出現数で並べた名前の列を最大 512 に等分した中点から取り、区切りを含めて 256 KiB に収まらない名前だけを飛ばす。
    /// 期待値は同じ規則を Python で計算した値。
    func testArchiveSampleKeepsItsNameAndByteBounds() {
        let trails: [UInt8] = [0xA2, 0xA4, 0xA6, 0xA8, 0xAA, 0xAB, 0xAD, 0xAF, 0xB1, 0xB3, 0xB5, 0xB7, 0xB9, 0xBB, 0xBD, 0xBF,
                               0xC1, 0xC4, 0xC6, 0xC8, 0xCA, 0xCB, 0xCC, 0xCD, 0xCE, 0xCF, 0xD2, 0xD5, 0xD8, 0xDB, 0xDE, 0xDF]
        // EUC-JP のひらがな。CP932 では半角カナに読めるので、すべて Foundation の標本に入る。
        let distinct = (0..<16).map { i -> [UInt8] in
            var name: [UInt8] = []
            for j in 0..<(150 + (i * 137) % 400) { name += [0xA4, trails[(i * 7 + j * (2 * i + 1)) % 32]] }
            return name + Array("-\(i).txt".utf8)
        }
        let names = (0..<64).flatMap { _ in distinct }
        let (encoding, metrics) = EncodingDetector.detectArchiveEncodingWithMetrics(
            names: names, policy: .automatic(likelyLanguage: nil))
        XCTAssertEqual(encoding, .japaneseEUC)
        XCTAssertEqual(metrics.ambiguousNameCount, 1_024)
        XCTAssertEqual(metrics.scoredAmbiguousNameCount, 16)
        XCTAssertEqual(metrics.foundationSampleCandidateCount, 512)
        XCTAssertEqual(metrics.foundationSampleNameCount, 414)
        XCTAssertEqual(metrics.foundationSampleByteCount, 262_125)
    }

    /// 全候補の採点も、呼出側の byte 上限に収まる名前だけを読む。
    func testArchiveScoringReadsOnlyNamesWithinTheCallerByteLimit() throws {
        let cyrillic = Array(try XCTUnwrap("Синий дом у реки".data(using: .windowsCP1251)))
        XCTAssertEqual(cyrillic.count, 16)
        let japanese = try (1...3).map {
            Array(try XCTUnwrap("ひらがなとカタカナの長い名前を並べた第\($0)巻.txt".data(using: .japaneseEUC)))
        }
        func detected(_ limit: Int) -> ArchiveNameEncoding? {
            EncodingDetector.detectArchiveNameEncoding(names: japanese + [cyrillic], policy: .automatic(likelyLanguage: nil),
                                                       maximumBatchByteCount: limit)
        }
        XCTAssertEqual(detected(0), .foundation(.isoLatin1))
        XCTAssertEqual(detected(15), .foundation(.isoLatin1))
        XCTAssertEqual(detected(16), .foundation(.windowsCP1251))
        XCTAssertEqual(detected(4_096), .foundation(.japaneseEUC))
    }

    /// 全候補の採点は、名前の間の区切りも上限に数える。標本の順は西欧の 7、10 byte の名前、キリル文字の 12 byte の名前で、
    /// 三件目は区切り 2 byte を足した 31 byte から入る。順と上限は同じ規則を Python で計算した値。
    func testArchiveScoringCountsSeparatorsBetweenNames() throws {
        let western = try ["Été.txt", "Façade.txt"].map { Array(try XCTUnwrap($0.data(using: .windowsCP1252))) }
        let cyrillic = Array(try XCTUnwrap("Старый город".data(using: .windowsCP1251)))
        XCTAssertEqual((western + [cyrillic]).map(\.count), [7, 10, 12])
        func detected(_ limit: Int) -> ArchiveNameEncoding? {
            EncodingDetector.detectArchiveNameEncoding(names: [cyrillic] + western, policy: .automatic(likelyLanguage: nil),
                                                       maximumBatchByteCount: limit)
        }
        XCTAssertEqual(detected(30), .foundation(.windowsCP1252))
        XCTAssertEqual(detected(31), .foundation(.windowsCP1251))
    }

    /// CP932 だけに読める名前と EUC-JP だけに読める名前が同数なら、曖昧な名前がなくても全名前の標本を Foundation に渡す。
    /// 票は名前の数、全候補の採点は byte 数で重み付けるので、CP932 の名前を長くして日本語の候補を先に勝たせる。
    /// 標本は重複の件数を保つ。空の名前は厳密 UTF-8 なので、標本にも件数にも入らない。期待値は同じ規則を Python で計算した値。
    func testTiedJapaneseArchiveSamplesAllLegacyNames() throws {
        let distinct = try (0..<3).flatMap { i -> [[UInt8]] in
            let suffix = String(repeating: "0", count: i * 7) + ".txt"
            return [Array(try XCTUnwrap(("日本語の資料をまとめた長い名前" + suffix).data(using: .shiftJIS))),
                    Array(try XCTUnwrap(("語" + suffix).data(using: .japaneseEUC)))]
        }
        let names = distinct.flatMap { Array(repeating: $0, count: 100) }
        for input in [names, Array(repeating: [], count: 50) + names] {
            let (encoding, metrics) = EncodingDetector.detectArchiveEncodingWithMetrics(
                names: input, policy: .automatic(likelyLanguage: "ja"))
            XCTAssertEqual(encoding, .shiftJIS)
            XCTAssertEqual(metrics.ambiguousNameCount, 0)
            XCTAssertEqual(metrics.foundationSampleCandidateCount, 512)
            XCTAssertEqual(metrics.foundationSampleNameCount, 512)
            XCTAssertEqual(metrics.foundationSampleByteCount, 14_307)
        }
    }

    // MARK: - 最初の判定の時間（KAITOKIT_NAME_COLD_START_PROBE）

    /// 表は process で一度だけ作るので、測定のたびに新しい process を起こす。
    func testFirstDetectionInFreshProcess() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["KAITOKIT_NAME_COLD_START_PROBE"] == "1" else {
            throw XCTSkip("set KAITOKIT_NAME_COLD_START_PROBE=1; run in release")
        }
        #if DEBUG
        throw XCTSkip("run NameEncodingTraitsTableTests with -c release")
        #else
        if let mode = environment["KAITOKIT_NAME_COLD_START_CHILD"] {
            let sample = try XCTUnwrap(coldStartSample(mode), mode)
            print("NAME-COLD-START-SAMPLE " + String(decoding: try JSONEncoder().encode(sample), as: UTF8.self))
            return
        }
        let modes = ["single", "archive", "japanese", "tables"]
        var samples: [String: [String: [Double]]] = [:]
        for _ in 0..<11 {
            for mode in modes {
                for (metric, value) in try coldStartChild(mode) { samples[mode, default: [:]][metric, default: []].append(value) }
            }
        }
        for mode in modes {
            for (metric, values) in samples[mode, default: [:]].sorted(by: { $0.key < $1.key }) {
                let sorted = values.sorted()
                XCTAssertEqual(sorted.count, 11)
                print("KAITOKIT-PROBE\tname-cold-start\t\(mode)\t\(metric)\tmedian=\(sorted[5])\tmin=\(sorted[0])\tmax=\(sorted[10])")
            }
        }
        #endif
    }

    /// 単位は ms。single と archive は同じ西欧の名前、japanese は Foundation の判定器も読み込む CP932 の名前、
    /// tables は表を依存の順に一つずつ作る時間で、合計がおおよそ single の初回と二回目の差に当たる。
    private func coldStartSample(_ mode: String) -> [String: Double]? {
        var checksum = 0
        func milliseconds(_ body: () -> Int) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            checksum &+= body()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }
        let policy = EncodingPolicy.automatic(likelyLanguage: nil)
        func detect(_ bytes: [UInt8]) -> Int { EncodingDetector.detect(bytes: bytes, policy: policy).string.utf8.count }
        let western: [UInt8] = [0x43, 0x61, 0x66, 0xE9]
        var sample: [String: Double] = [:]
        switch mode {
        case "single":
            sample["first"] = milliseconds { detect(western) }
            sample["second"] = milliseconds { detect(western) }
        case "archive":
            for call in ["first", "second"] {
                sample[call] = milliseconds {
                    EncodingDetector.detectArchiveNameEncoding(names: [western], policy: policy) == nil ? 0 : 1
                }
            }
        case "japanese":
            let name: [UInt8] = [0x93, 0xFA, 0x96, 0x7B, 0x8C, 0xEA]
            sample["first"] = milliseconds { detect(name) }
            sample["second"] = milliseconds { detect(name) }
        case "tables":
            sample["1-exemplars"] = milliseconds { NameEncodingScorer.exemplarSets.count + NameEncodingScorer.vowels.count }
            sample["2-basicTraits"] = milliseconds { NameEncodingScorer.basicTraits.count }
            sample["3-candidates"] = milliseconds { NameEncodingCandidates.all.count }
            sample["4-byteTraits"] = milliseconds {
                NameEncodingScorer.byteTraits.count + NameEncodingScorer.singleByteTraits.count
            }
            sample["5-languageData"] = milliseconds { NameEncodingScorer.languageData.count }
            sample["6-byteScores"] = milliseconds {
                NameEncodingScorer.byteScores.count + NameEncodingScorer.singleByteScores.count
            }
            sample["7-equivalentTables"] = milliseconds {
                NameEncodingScorer.equivalentTables.count + NameEncodingScorer.oneToOneTables.count
                    + NameEncodingScorer.expandingBytes.count
            }
            sample["8-first"] = milliseconds { detect(western) }
            sample["9-second"] = milliseconds { detect(western) }
        default: return nil
        }
        XCTAssertGreaterThan(checksum, 0)
        return sample
    }

    private func coldStartChild(_ mode: String) throws -> [String: Double] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["xctest", "-XCTest",
            "KaitoKitTests.NameEncodingTraitsTableTests/testFirstDetectionInFreshProcess",
            Bundle(for: NameEncodingTraitsTableTests.self).bundleURL.path]
        var environment = ProcessInfo.processInfo.environment
        environment["KAITOKIT_NAME_COLD_START_CHILD"] = mode
        process.environment = environment
        let text = try ZipTestSupport.capture(process).diagnostics
        XCTAssertEqual(process.terminationStatus, 0, text)
        let prefix = "NAME-COLD-START-SAMPLE "
        let line = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix(prefix) }, text)
        return try JSONDecoder().decode([String: Double].self, from: Data(line.dropFirst(prefix.count).utf8))
    }
}
