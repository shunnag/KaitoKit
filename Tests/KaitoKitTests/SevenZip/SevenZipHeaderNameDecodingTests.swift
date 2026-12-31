import Foundation
@testable import KaitoKit
import XCTest

/// FilesInfo の Name から名前を作る経路。終端・奇数長・予算・対にならない surrogate の扱いを、1 code unit ずつ
/// 読んでいた処理の写しと比べる。名前から作る path component と、folder ごとに求める method 表記も見る。
final class SevenZipHeaderNameDecodingTests: XCTestCase {
    private static let invalidName = KaitoError.malformed("invalid UTF-16LE 7z file name")
    private static let trailingBytes = KaitoError.malformed("7z Name property has trailing bytes")
    private static let rawLimit = KaitoError.limitExceeded("7z file-name metadata exceeds aggregate 7z metadata limit")
    private static let decodedLimit = KaitoError.limitExceeded(
        "7z decoded file-name metadata exceeds aggregate 7z metadata limit")

    /// 名前は UTF-8 の byte で比べる（String の等価比較は NFC / NFD を同一視する）。
    private struct Outcome: Equatable {
        var raw: [[UInt8]] = []
        var names: [[UInt8]] = []
        /// 上限に達したときの途中の使用量は比べない。
        var used: UInt64?
        var error: KaitoError?

        static func failure(_ error: KaitoError, budget: SevenZipMetadataBudget) -> Outcome {
            if case .limitExceeded = error { return Outcome(error: error) }
            return Outcome(used: budget.used, error: error)
        }
    }

    private func current(_ table: [UInt8], count: Int, limit: UInt64 = .max) throws -> Outcome {
        let budget = SevenZipMetadataBudget(limit: limit)
        do {
            let parsed = try SevenZipHeaderParser.parse(
                bytes: header(table, count: count), limits: ReadLimits(), budget: budget) { _, _ in [] }
            return Outcome(raw: parsed.files.map(\.rawName), names: parsed.files.map { Array($0.name.utf8) },
                           used: budget.used)
        } catch let error as KaitoError {
            return .failure(error, budget: budget)
        }
    }

    /// 1 code unit ごとに予算を引いて配列へ足す、置き換え前の読み方の写し。
    private func reference(_ table: [UInt8], count: Int, limit: UInt64 = .max) throws -> Outcome {
        let budget = SevenZipMetadataBudget(limit: limit)
        do {
            try budget.reserve(count: count, bytesPerRecord: 256, description: "7z file metadata")
            var values = SevenZipHeaderCursor(table)
            var outcome = Outcome()
            for _ in 0..<count {
                var raw: [UInt8] = []
                var terminated = false
                while values.remaining >= 2 {
                    let low = try values.readUInt8()
                    let high = try values.readUInt8()
                    if low == 0, high == 0 {
                        terminated = true
                        break
                    }
                    try budget.reserve(2, description: "7z file-name metadata")
                    raw.append(low)
                    raw.append(high)
                }
                guard terminated, !raw.isEmpty,
                      let name = String(data: Data(raw), encoding: .utf16LittleEndian),
                      !name.isEmpty,
                      !name.unicodeScalars.contains(where: { $0.value == 0 }) else {
                    throw Self.invalidName
                }
                try budget.reserve(UInt64(name.utf8.count), description: "7z decoded file-name metadata")
                outcome.raw.append(raw)
                outcome.names.append(Array(name.utf8))
            }
            guard values.isAtEnd else { throw Self.trailingBytes }
            outcome.used = budget.used
            return outcome
        } catch let error as KaitoError {
            return .failure(error, budget: budget)
        }
    }

    // MARK: - 終端と長さ

    func testLongNonASCIINamesKeepEveryUnit() throws {
        // U+3000 と U+0100 は 1 unit の中に 0x00 を含む。𠮷 は surrogate pair。
        let pattern = "頁é𠮷a\u{3000}\u{100}第/が"
        let names = [0, 1, 3, 4, 100, 2_000].map { String(repeating: pattern, count: $0) + "z" }
        let table = nameTable(names)
        let outcome = try current(table, count: names.count)
        XCTAssertNil(outcome.error)
        XCTAssertEqual(outcome.raw, names.map { bytes($0.utf16) })
        XCTAssertEqual(outcome.names, names.map { Array($0.utf8) })
        let rawSize = table.count - 2 * names.count
        let decodedSize = names.reduce(0) { $0 + $1.utf8.count }
        XCTAssertEqual(outcome.used, UInt64(256 * names.count + rawSize + decodedSize))
        XCTAssertEqual(outcome, try reference(table, count: names.count))
    }

    func testTerminatorIsAlignedAndStaysInsideTheProperty() throws {
        // "a" + U+3000 は 61 00 | 00 30。unit の境界をまたぐ 00 00 は終端ではない。
        let straddling = bytes("a\u{3000}".utf16)
        XCTAssertEqual(straddling, [0x61, 0, 0, 0x30])
        XCTAssertEqual(try current(straddling + [0, 0], count: 1).raw, [straddling])

        // property の直後には FilesInfo と header の終端の 0 が二つ続く。それを名前の終端に使わない。
        for (table, count, error): ([UInt8], Int, KaitoError) in [
            // 終端がない。奇数長の余りの 1 byte も、後続の 0 と組にしない。
            ([], 1, Self.invalidName), ([0], 1, Self.invalidName),
            ([0x61, 0, 0x62, 0], 1, Self.invalidName), ([0x61, 0, 0x62, 0, 0], 1, Self.invalidName),
            ([0x61, 0, 0x62, 0, 0x63], 1, Self.invalidName), ([0x61, 0, 0, 0, 0x62, 0], 2, Self.invalidName),
            // 空の名前と、件数より少ない名前。
            ([0, 0], 1, Self.invalidName), ([0x61, 0, 0, 0], 2, Self.invalidName),
            ([0x61, 0, 0, 0, 0, 0], 2, Self.invalidName),
            // 最後の名前の後の余り。
            ([0x61, 0, 0, 0, 0], 1, Self.trailingBytes), ([0x61, 0, 0, 0, 0, 0], 1, Self.trailingBytes),
            ([0x61, 0, 0, 0, 0x62, 0, 0, 0], 1, Self.trailingBytes),
        ] {
            let outcome = try current(table, count: count)
            XCTAssertEqual(outcome.error, error, "\(table) count=\(count)")
            XCTAssertEqual(outcome, try reference(table, count: count), "\(table) count=\(count)")
        }
    }

    // MARK: - 予算

    func testBudgetLimitWinsOverMalformedAtTheExactByte() throws {
        let name = bytes("名前.txt".utf16), ended = name + [0, 0], odd = name + [0x61]
        let raw = UInt64(256 + name.count), all = raw + UInt64("名前.txt".utf8.count)
        for (table, limit, error): ([UInt8], UInt64, KaitoError?) in [
            (ended, all, nil), (ended, all - 1, Self.decodedLimit),
            (ended, raw, Self.decodedLimit), (ended, raw - 1, Self.rawLimit),
            // 終端がない名前でも、予算を超えた分は malformed より先に limitExceeded になる。
            (name, raw, Self.invalidName), (name, raw - 1, Self.rawLimit),
            (odd, raw, Self.invalidName), (odd, raw - 1, Self.rawLimit),
            // 空の名前は予算を使わない。
            ([0, 0], 256, Self.invalidName),
        ] {
            let outcome = try current(table, count: 1, limit: limit)
            XCTAssertEqual(outcome.error, error, "\(table.count) bytes, limit \(limit)")
            XCTAssertEqual(outcome, try reference(table, count: 1, limit: limit), "\(table.count) bytes, limit \(limit)")
        }
    }

    // MARK: - Foundation の decode

    func testLoneSurrogatesAndByteOrderMarksFollowFoundation() throws {
        let sequences: [[UInt16]] = [
            [0xD800], [0xDC00], [0x61, 0xD83D], [0xD83D, 0x61], [0xDE00, 0x61], [0xDC00, 0xD800],
            [0xD83D, 0xD83D, 0xDE00], [0xFEFF], [0xFEFF, 0x61], [0xFFFE], [0xFFFE, 0x6100], [0x61, 0xFEFF],
            [0xFFFF], [0xFDD0, 0x61], [0x01, 0x7F],
        ]
        for units in sequences {
            let table = bytes(units) + [0, 0]
            XCTAssertEqual(try current(table, count: 1), try reference(table, count: 1), "\(units)")
        }
        XCTAssertEqual(try current(bytes([0xD83D, 0xDE00]) + [0, 0], count: 1).names, [Array("😀".utf8)])
    }

    func testRandomNameTablesMatchThePerUnitLoop() throws {
        let palette: [[UInt16]] = [[0x61], [0x2F], [0x2E], [0x3000], [0x100], [0x3042], [0xFF01], [0x30, 0x3099],
                                   [0xD842, 0xDFB7], [0xD800], [0xDC00], [0xFEFF], [0xFFFE], [0xFFFF], [0x00FF]]
        var state: UInt64 = 0x7A5E_2026
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        var failures = 0, successes = 0
        for iteration in 0..<4_000 {
            var count = 1 + next(5)
            // 半分は decode できる文字だけにして、最後の名前まで進ませる。
            let choices = next(2) == 0 ? palette : Array(palette[..<9])
            var table: [UInt8] = []
            for _ in 0..<count {
                for _ in 0..<(1 + next(24)) { table += bytes(choices[next(choices.count)]) }
                table += [0, 0]
            }
            switch next(8) {
            case 0: table.removeLast(1 + next(3))
            case 1: table.append(UInt8(next(3)))
            case 2: table.insert(UInt8(next(2)), at: next(table.count))
            case 3: table[next(table.count)] = 0
            case 4: count = max(1, count + next(3) - 1)
            default: break
            }
            let needed = 256 * count + table.count * 5 / 2
            let limit: UInt64 = next(3) == 0 ? UInt64(256 * count + next(needed - 256 * count + 1)) : .max
            let expected = try reference(table, count: count, limit: limit)
            XCTAssertEqual(try current(table, count: count, limit: limit), expected,
                           "iteration \(iteration) count=\(count) limit=\(limit) table=\(table)")
            if expected.error == nil { successes += 1 } else { failures += 1 }
        }
        // 乱数列は固定。成功と失敗の両方を十分に通ったことを確かめる。
        XCTAssertGreaterThan(successes, 500)
        XCTAssertGreaterThan(failures, 500)
    }

    // MARK: - path component

    func testPathComponentsSplitOnlyAtSlash() throws {
        let names = ["x", "a/b", "a/c", "a//d/", "/a/e", "a/", "a", "が/1", "か\u{3099}/2", "が/3", "が/深い/階層/4",
                     "が/深い/階層/5", "が/深い/6", "a\\b/c:d", "./x", "../x", "a/b", String(repeating: "d/", count: 40) + "z"]
        let reader = try open(names)
        XCTAssertEqual(reader.entries.map { Array($0.name.utf8) }, names.map { Array($0.utf8) })
        XCTAssertEqual(reader.entries.map { $0.pathComponents.map { Array($0.utf8) } }, names.map {
            $0.utf8.split(separator: 0x2F, omittingEmptySubsequences: true).map { Array($0) }
        })
    }

    func testPathErrorsKeepTheirLabelsAndOrder() throws {
        let empty = KaitoError.malformed("7z entry has an empty path")
        let tooDeep = KaitoError.limitExceeded("7z path component count")
        for (names, limit, error): ([String], Int, KaitoError?) in [
            (["a/b", "a//b/"], 2, nil), (["a/b/c"], 2, tooDeep), (["a/b", "a/b/c"], 2, tooDeep),
            (["/"], 2, empty), (["//"], 0, empty), (["x"], 0, tooDeep),
            (["/", "a/b/c"], 2, empty), (["a/b/c", "/"], 2, tooDeep),
        ] {
            let limits = ReadLimits(maxPathComponentCount: limit)
            if let error {
                XCTAssertThrowsError(try open(names, limits: limits), "\(names)") {
                    XCTAssertEqual($0 as? KaitoError, error, "\(names)")
                }
            } else {
                XCTAssertNoThrow(try open(names, limits: limits), "\(names)")
            }
        }
    }

    // MARK: - folder ごとの値

    func testEntriesOfEachFolderShareItsMethodAndEncryption() throws {
        struct Folder { let coders: [(id: [UInt8], properties: [UInt8])]; let packed: Int; let sizes: [Int] }
        let lzma2: (id: [UInt8], properties: [UInt8]) = ([0x21], [8]), copy: (id: [UInt8], properties: [UInt8]) = ([0], [])
        let folders = [
            Folder(coders: [copy], packed: 6, sizes: [1, 2, 3]),
            Folder(coders: [lzma2], packed: 10, sizes: [4]),
            Folder(coders: [lzma2, ([3], [3])], packed: 11, sizes: [5, 6]),
            Folder(coders: [([6, 0xF1, 7, 1], [0x3F]), lzma2], packed: 16, sizes: [7]),
            Folder(coders: [([0x7F, 1], [])], packed: 13, sizes: [8]),
            Folder(coders: [copy], packed: 0, sizes: []),
            Folder(coders: [copy], packed: 9, sizes: [9]),
        ]
        var header: [UInt8] = [0x01, 0x04, 0x06, 0] + number(folders.count) + [0x09]
        for folder in folders { header += number(folder.packed) }
        header += [0, 0x07, 0x0B] + number(folders.count) + [0]
        for folder in folders {
            header += number(folder.coders.count)
            for coder in folder.coders {
                header += [UInt8(coder.id.count) | (coder.properties.isEmpty ? 0 : 0x20)] + coder.id
                if !coder.properties.isEmpty { header += number(coder.properties.count) + coder.properties }
            }
            for input in 1..<folder.coders.count { header += number(input) + number(input - 1) }
        }
        header += [0x0C]
        for folder in folders {
            for _ in folder.coders { header += number(folder.sizes.reduce(0, +)) }
        }
        header += [0, 0x08, 0x0D]
        for folder in folders { header += number(folder.sizes.count) }
        header += [0x09]
        for folder in folders { for size in folder.sizes.dropLast() { header += number(size) } }
        header += [0, 0]
        // 先頭と folder 0 の途中に、stream を持たない directory を挟む。
        let names = (0..<11).map { "e\($0)" }
        header += [0x05] + number(names.count) + [0x0E, 2, 0b1001_0000, 0]
        header += namesProperty(nameTable(names))
        header += [0, 0]
        let packed = [UInt8](repeating: 0, count: folders.reduce(0) { $0 + $1.packed })

        let reader = try SevenZipReader(source: DataByteSource(SevenZipEditTestBytes.archive(header: header, packed: packed)),
                                        options: ReaderOptions())
        XCTAssertEqual(reader.entries.map(\.methodDescription), [
            "Copy", "Copy", "Copy", "Copy", "Copy", "LZMA2", "LZMA2+Delta:4", "LZMA2+Delta:4",
            "7zAES-256+LZMA2", "7z method 0x7F01", "Copy"])
        XCTAssertEqual(reader.entries.map(\.isEncrypted), (0..<11).map { $0 == 8 })
        XCTAssertEqual(reader.entries.map { $0.formatSpecific["encryption"] }, (0..<11).map { $0 == 8 ? "7zAES-256" : "none" })
        XCTAssertEqual(reader.entries.map(\.solidGroup), [-1, 0, 0, -1, 0, -1, 2, 2, -1, -1, -1])
        XCTAssertEqual(reader.entries.map(\.compressedSize), [nil, 6, 6, nil, 6, 10, 11, 11, 16, 13, 9])
        XCTAssertEqual(reader.entries.map(\.uncompressedSize), [0, 1, 2, 0, 3, 4, 5, 6, 7, 8, 9])
        XCTAssertEqual(reader.entries.map(\.kind), (0..<11).map { [0, 3].contains($0) ? .directory : .file })
    }

    // MARK: - Helpers

    private func open(_ names: [String], limits: ReadLimits = ReadLimits()) throws -> SevenZipReader {
        let archive = SevenZipEditTestBytes.archive(header: header(nameTable(names), count: names.count))
        return try SevenZipReader(source: DataByteSource(archive), options: ReaderOptions(limits: limits))
    }

    /// すべての file が stream を持たない kHeader。
    private func header(_ table: [UInt8], count: Int) -> [UInt8] {
        let empty = [UInt8](repeating: 0xFF, count: (count + 7) / 8)
        var header: [UInt8] = [0x01, 0x05]
        header += number(count)
        header += [0x0E]
        header += number(empty.count)
        header += empty
        header += namesProperty(table)
        header += [0, 0]
        return header
    }

    private func namesProperty(_ table: [UInt8]) -> [UInt8] {
        var property: [UInt8] = [0x11]
        property += number(table.count + 1)
        property += [0]
        property += table
        return property
    }

    private func nameTable(_ names: [String]) -> [UInt8] {
        var table: [UInt8] = []
        for name in names {
            table += bytes(name.utf16)
            table += [0, 0]
        }
        return table
    }

    private func bytes(_ units: some Sequence<UInt16>) -> [UInt8] {
        units.flatMap { [UInt8(truncatingIfNeeded: $0), UInt8(truncatingIfNeeded: $0 >> 8)] }
    }

    private func number(_ value: Int) -> [UInt8] {
        for count in 0..<8 where value < (1 << (7 + count * 7)) {
            let prefix = UInt8(truncatingIfNeeded: 0xFF << (8 - count))
            return [prefix | UInt8(value >> (count * 8))]
                + (0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }
        }
        return [0xFF] + SevenZipEditTestBytes.little(UInt64(value))
    }
}
