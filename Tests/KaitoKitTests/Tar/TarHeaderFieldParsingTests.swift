import Foundation
@testable import KaitoKit
import XCTest

/// tar header の field ごとの解釈、誤りの優先順位、PAX の有無による差、formatSpecific と metadata 予算の境界を固定する。
/// header は byte 単位で組む。数値 field は、同じ規則を別の書き方で述べた参照とも乱数で突き合わせる。
final class TarHeaderFieldParsingTests: XCTestCase {
    // MARK: - 数値 field

    func testUnsignedFieldBoundaries() {
        let invalidSize = KaitoError.malformed("invalid octal tar size field")
        let negativeSize = KaitoError.malformed("negative tar size field")
        let size: [(String, [UInt8], Result<UInt64, KaitoError>)] = [
            ("NUL だけ", padded("", to: 12), .success(0)),
            ("space だけ", padded("", to: 12, with: 0x20), .success(0)),
            ("NUL 終端の最大値", join(ascii("77777777777"), [0]), .success(0o77777777777)),
            ("終端なし", ascii("777777777777"), .success(0o777777777777)),
            ("先頭の space、終端なし", ascii("          17"), .success(0o17)),
            ("NUL と space の混ざった末尾", join(padded("17 ", to: 6), padded(" ", to: 6)), .success(0o17)),
            ("space だけの末尾", padded("17", to: 12, with: 0x20), .success(0o17)),
            ("末尾 padding の後の桁", padded("1 7", to: 12), .failure(invalidSize)),
            ("NUL の後の桁", join([0], padded("17", to: 11)), .failure(invalidSize)),
            ("8 進でない桁", padded("18", to: 12), .failure(invalidSize)),
            ("負号", padded("-1", to: 12), .failure(invalidSize)),
            ("base-256 の 0", join([0x80], zeros(11)), .success(0)),
            ("base-256 の 1", join([0x80], zeros(10), [1]), .success(1)),
            ("base-256 の最大値", join([0x80, 0, 0, 0], ones(8)), .success(.max)),
            ("base-256 の 2^64", join([0x80, 0, 0, 1], zeros(8)), .failure(Self.overflow)),
            ("base-256 の全 bit", join([0xBF], ones(11)), .failure(Self.overflow)),
            ("base-256 の負数", join([0xC0], zeros(11)), .failure(negativeSize)),
            ("base-256 の -1", ones(12), .failure(negativeSize)),
        ]
        for (label, field, expected) in size {
            XCTAssertEqual(outcome { try block { $0.put(field, at: Offset.size) }.size() }, expected, label)
        }
        let mode: [(String, [UInt8], Result<UInt64, KaitoError>)] = [
            ("NUL 終端", join(ascii("7777777"), [0]), .success(0o7777777)),
            ("終端なし", ascii("77777777"), .success(0o77777777)),
            ("base-256", join([0x80], ones(7)), .success(0x00FF_FFFF_FFFF_FFFF)),
            ("base-256 の最上位", join([0xBF], ones(7)), .success(0x3FFF_FFFF_FFFF_FFFF)),
            ("負数", ones(8), .failure(.malformed("negative tar mode field"))),
            ("途中の space", ascii("0000 644"), .failure(.malformed("invalid octal tar mode field"))),
        ]
        for (label, field, expected) in mode {
            XCTAssertEqual(outcome { try block { $0.put(field, at: Offset.mode) }.mode() }, expected, label)
        }
    }

    func testModificationTimeFieldBoundaries() {
        let cases: [(String, [UInt8], Result<Double, KaitoError>)] = [
            ("NUL だけ", padded("", to: 12), .success(0)),
            ("space だけ", padded("", to: 12, with: 0x20), .success(0)),
            ("NUL 終端の最大値", join(ascii("77777777777"), [0]), .success(8_589_934_591)),
            ("終端なし", ascii("777777777777"), .success(68_719_476_735)),
            ("負号", padded("-77", to: 12), .success(-63)),
            ("space の後の負号、終端なし", ascii("         -10"), .success(-8)),
            ("負の 0", padded("-0", to: 12), .success(-0.0)),
            ("末尾の負号", ascii("           -"), .failure(.malformed("empty tar mtime field"))),
            ("桁のない負号", padded("-", to: 12), .failure(.malformed("invalid tar mtime"))),
            ("space だけが続く負号", padded("-", to: 12, with: 0x20), .failure(.malformed("invalid tar mtime"))),
            ("二つの負号", padded("--1", to: 12), .failure(.malformed("invalid octal tar mtime field"))),
            ("負号と 8", padded("-8", to: 12), .failure(.malformed("invalid octal tar mtime field"))),
            ("桁の後の負号", padded("1-", to: 12), .failure(.malformed("invalid octal tar mtime field"))),
            ("base-256 の最大値", join([0x80, 0, 0, 0], ones(8)), .success(Double(UInt64.max))),
            ("base-256 の 2^64", join([0x80, 0, 0, 1], zeros(8)), .failure(Self.overflow)),
            ("base-256 の -1", ones(12), .success(-1)),
            ("base-256 の最小値", join(ones(4), [0x80], zeros(7)), .success(Double(Int64.min))),
            ("符号拡張と合わない値", join(ones(4), [0x7F], ones(7)), .failure(.malformed("invalid tar mtime sign"))),
            ("符号拡張の途切れ", join([0xFF, 0xFF, 0xFF, 0xFE], ones(8)), .failure(.malformed("tar mtime is out of range"))),
            ("範囲外の負数", join([0xC0], zeros(11)), .failure(.malformed("tar mtime is out of range"))),
        ]
        for (label, field, expected) in cases {
            // -0.0 も区別するため bit で比べる。
            XCTAssertEqual(outcome { try block { $0.put(field, at: Offset.mtime) }.modificationTime().bitPattern },
                           expected.map(\.bitPattern), label)
        }
    }

    func testRandomNumericFieldsMatchTheReferenceRules() {
        var random = XorShift(state: 0x9E37_79B9_7F4A_7C15)
        for round in 0..<20_000 {
            let wide = randomField(width: 12, using: &random), narrow = randomField(width: 8, using: &random)
            let header = block {
                $0.put(wide, at: Offset.size); $0.put(narrow, at: Offset.mode); $0.put(wide, at: Offset.mtime)
            }
            guard outcome({ try header.size() }) == Reference.unsigned(wide, "size"),
                  outcome({ try header.mode() }) == Reference.unsigned(narrow, "mode"),
                  outcome({ try header.modificationTime().bitPattern }) == Reference.time(wide) else {
                return XCTFail("round \(round): size/mtime \(wide) mode \(narrow)")
            }
        }
    }

    func testOwnerFieldsReachFormatSpecific() throws {
        let cases: [([UInt8], Result<String, KaitoError>)] = [
            (join(ascii("0000765"), [0]), .success("501")),
            (ascii("77777777"), .success("16777215")),
            (padded("", to: 8), .success("0")),
            (join([0x80], ones(7)), .success("72057594037927935")),
            (ones(8), .failure(.malformed("negative tar OWNER field"))),
            (padded("9", to: 8), .failure(.malformed("invalid octal tar OWNER field"))),
        ]
        for (key, offset) in [("uid", Offset.uid), ("gid", Offset.gid)] {
            for (field, expected) in cases {
                let archive = tar(member { $0.put(field, at: offset) })
                XCTAssertEqual(outcome { try open(archive).first?.formatSpecific[key] ?? "missing" },
                               expected.mapError { error in
                                   guard case .malformed(let text) = error else { return error }
                                   return .malformed(text.replacingOccurrences(of: "OWNER", with: key))
                               }, "\(key) \(field)")
            }
        }
    }

    // MARK: - 名前・link・checksum

    func testNamePrefixAndLinkFieldBoundaries() {
        let name = [UInt8](repeating: 0x6E, count: 100), prefix = [UInt8](repeating: 0x70, count: 155)
        let posix = ascii("ustar\0" + "00"), file = UInt8(ascii: "0")
        let paths: [(String, [UInt8], [UInt8], [UInt8], UInt8, [UInt8])] = [
            ("終端のない name と prefix", name, prefix, posix, file, join(prefix, ascii("/"), name)),
            ("NUL の後ろは無視", ascii("a\0b"), ascii("p\0q"), posix, file, ascii("p/a")),
            ("空の name", [], ascii("p"), posix, file, ascii("p/")),
            ("空の prefix", name, [], posix, file, name),
            ("NUL で始まる prefix", ascii("a"), ascii("\0q"), posix, file, ascii("a")),
            ("old GNU の magic", ascii("a"), prefix, ascii("ustar  \0"), file, ascii("a")),
            ("別の version", ascii("a"), prefix, ascii("ustar\0" + "0\0"), file, ascii("a")),
            ("magic の終端が NUL でない", ascii("a"), prefix, ascii("ustar 00"), file, ascii("a")),
            ("v7", ascii("a"), prefix, zeros(8), 0, ascii("a")),
            ("S 型", ascii("a"), prefix, posix, UInt8(ascii: "S"), ascii("a")),
        ]
        for (label, name, prefix, magic, type, expected) in paths {
            let header = block {
                $0.bytes.replaceSubrange(0..<100, with: zeros(100))
                $0.put(name, at: Offset.name); $0.put(prefix, at: Offset.prefix)
                $0.put(magic, at: Offset.magic); $0.bytes[Offset.type] = type
            }
            XCTAssertEqual(header.path, expected, label)
        }
        for (field, expected) in [(name, name), ([], []), (ascii("t\0u"), ascii("t")), (ascii("\0u"), [])] {
            XCTAssertEqual(block { $0.put(field, at: Offset.link) }.linkName, expected)
        }
    }

    func testChecksumFieldForms() throws {
        let invalid = KaitoError.malformed("invalid tar header checksum")
        let header = RawHeader(name: ascii("caf\u{E9}\u{FF}\u{80}"))
        let unsigned = header.sum, signed = header.signedSum
        XCTAssertNotEqual(unsigned, UInt64(signed))
        func octal(_ value: UInt64, _ width: Int, _ tail: [UInt8] = []) -> [UInt8] {
            let digits = ascii(String(value, radix: 8))
            return join([UInt8](repeating: 0x30, count: width - digits.count), digits, tail)
        }
        let base256 = join([0x80, 0, 0, 0], withUnsafeBytes(of: UInt32(unsigned).bigEndian) { Array($0) })
        let cases: [(String, [UInt8], KaitoError?)] = [
            ("6 桁と NUL space", octal(unsigned, 6, [0, 0x20]), nil),
            ("終端なし", octal(unsigned, 8), nil),
            ("base-256", base256, nil),
            ("符号付きの和", octal(UInt64(signed), 6, [0, 0x20]), nil),
            ("1 の差", octal(unsigned + 1, 6, [0, 0x20]), invalid),
            ("空", zeros(8), invalid),
            ("8 進でない桁", padded("8", to: 8), .malformed("invalid octal tar checksum field")),
            ("負数", ones(8), .malformed("negative tar checksum field")),
        ]
        for (label, field, error) in cases {
            var bytes = header.bytes
            bytes.replaceSubrange(148..<156, with: field)
            XCTAssertEqual(outcome { try TarHeaderBlock(bytes: bytes).validateChecksum(); return true },
                           error.map { .failure($0) } ?? .success(true), label)
            XCTAssertEqual(TarHeaderBlock.isPlausibleMemberHeader(bytes), error == nil, label)
        }
        XCTAssertFalse(TarHeaderBlock.isPlausibleMemberHeader(Array(header.sealed().dropLast())))
        XCTAssertFalse(TarHeaderBlock.isPlausibleMemberHeader(RawHeader(name: []).sealed()))
    }

    // MARK: - 誤りの優先順位

    func testFirstMalformedFieldInParseOrderWins() throws {
        let faults: [(Int, [UInt8], KaitoError)] = [
            (Offset.checksum, padded("8", to: 8), .malformed("invalid octal tar checksum field")),
            (Offset.size, ones(12), .malformed("negative tar size field")),
            (Offset.name, zeros(100), .malformed("tar entry has an empty or NUL-containing name")),
            (Offset.mode, padded("8", to: 8), .malformed("invalid octal tar mode field")),
            (Offset.uid, ones(8), .malformed("negative tar uid field")),
            (Offset.gid, padded("1 1", to: 8), .malformed("invalid octal tar gid field")),
            (Offset.mtime, padded("-", to: 12), .malformed("invalid tar mtime")),
        ]
        func archive(_ active: [(Int, [UInt8], KaitoError)]) -> Data {
            var header = RawHeader(name: ascii("second"))
            for (offset, field, _) in active where offset != Offset.checksum { header.put(field, at: offset) }
            var bytes = header.sealed()
            if let checksum = active.first(where: { $0.0 == Offset.checksum }) {
                bytes.replaceSubrange(148..<156, with: checksum.1)
            }
            return tar(member(), Data(bytes))
        }
        for index in faults.indices {
            for active in [Array(faults[index...]), [faults[index]]] {
                XCTAssertEqual(outcome { try open(archive(active)).count }, .failure(faults[index].2), "fault \(index)")
            }
        }
        XCTAssertEqual(try open(archive([])).map(\.name), ["file", "second"])
    }

    func testOldGNUSparseFieldsFailBeforeMemberFields() throws {
        // descriptor は numbytes を先に読む。最後の mode は sparse map の後で読む。
        let faults: [(Int, [UInt8], KaitoError)] = [
            (Offset.magic, ascii("ustar\0" + "00"), .malformed("invalid old GNU sparse header")),
            (483, padded("9", to: 12), .malformed("invalid octal tar GNU sparse realsize field")),
            (398, ones(12), .malformed("negative tar GNU sparse numbytes field")),
            (386, padded("9", to: 12), .malformed("invalid octal tar GNU sparse offset field")),
            (Offset.mode, padded("9", to: 8), .malformed("invalid octal tar mode field")),
        ]
        func archive(_ active: ArraySlice<(Int, [UInt8], KaitoError)>) -> Data {
            tar(member(body: Data([0x41])) {
                $0.bytes[Offset.type] = UInt8(ascii: "S")
                $0.put(ascii("ustar  \0"), at: Offset.magic)
                $0.put(padded("2", to: 12), at: 386)
                $0.put(padded("1", to: 12), at: 398)
                $0.put(padded("3", to: 12), at: 483)
                for (offset, field, _) in active { $0.put(field, at: offset) }
            })
        }
        for index in faults.indices {
            XCTAssertEqual(outcome { try open(archive(faults[index...])).count }, .failure(faults[index].2), "fault \(index)")
        }
        let entry = try XCTUnwrap(open(archive([])).first)
        XCTAssertEqual(entry.uncompressedSize, 3)
        XCTAssertEqual(entry.compressedSize, 1)
        XCTAssertEqual(entry.formatSpecific, ["typeFlag": "S", "uid": "0", "gid": "0",
                                              "sparse": "GNU.sparse old", "sparseFragmentCount": "1"])
    }

    // MARK: - PAX の有無

    func testPAXRecordsWithoutEffectMatchAnArchiveWithoutPAX() throws {
        let members = [
            member(name: "dir/a", body: Data("body".utf8)) { $0.put(padded("765", to: 8), at: Offset.uid) },
            member(name: "link") { $0.bytes[Offset.type] = UInt8(ascii: "2"); $0.put(ascii("dir/a"), at: Offset.link) },
            member(name: "dir") { $0.bytes[Offset.type] = UInt8(ascii: "5") },
        ]
        let plain = try open(tar(members))
        XCTAssertEqual(plain.map(\.formatSpecific), [
            ["typeFlag": "0", "uid": "501", "gid": "0"],
            ["typeFlag": "2", "uid": "0", "gid": "0", "linkPath": "dir/a"],
            ["typeFlag": "5", "uid": "0", "gid": "0"],
        ])
        // reader が使わない key だけの header は、一件も無い書庫と同じ結果になる。
        let unused = [("comment", ascii("c")), ("atime", ascii("1.5")), ("SCHILY.xattr.user.k", ascii("v"))]
        XCTAssertEqual(try open(tar([pax("g", unused)] + members)), plain)
        XCTAssertEqual(try open(tar(members.flatMap { [pax("x", unused), $0] })), plain)
        // header と同じ値を持つ記録も、値の出所を変えるだけ。
        let same: [[(String, [UInt8])]] = [
            [("uid", ascii("501")), ("gid", ascii("0")), ("size", ascii("4")), ("mtime", ascii("0"))],
            [("uid", ascii("0")), ("linkpath", ascii("dir/a"))], [("gid", ascii("0"))],
        ]
        XCTAssertEqual(try open(tar(zip(same, members).flatMap { [pax("x", $0), $1] })), plain)
        // 空の値は記録の取り消し。
        XCTAssertEqual(try open(tar(members.flatMap { [pax("x", [("uid", []), ("mtime", [])]), $0] })), plain)
    }

    func testGlobalAndLocalPAXApplyWithoutReadingReplacedFields() throws {
        let global = pax("g", [("uid", ascii("1000")), ("mtime", ascii("5")), ("hdrcharset", ascii("BINARY"))])
        let entries = try open(tar(
            member(name: "before") { $0.put(padded("7", to: 8), at: Offset.uid) },
            global,
            // 置き換わる field は壊れていても読まない。
            member(name: "first") { $0.put(ones(8), at: Offset.uid); $0.put(padded("9", to: 12), at: Offset.mtime) },
            pax("x", [("uid", []), ("gid", ascii("77"))]),
            member(name: "second") { $0.put(padded("52", to: 8), at: Offset.uid); $0.put(ones(8), at: Offset.gid) },
            member(name: "third")
        ))
        XCTAssertEqual(entries.map(\.formatSpecific), [
            ["typeFlag": "0", "uid": "7", "gid": "0"],
            ["typeFlag": "0", "uid": "1000", "gid": "0", "hdrcharset": "BINARY"],
            ["typeFlag": "0", "uid": "42", "gid": "77", "hdrcharset": "BINARY"],
            ["typeFlag": "0", "uid": "1000", "gid": "0", "hdrcharset": "BINARY"],
        ])
        XCTAssertEqual(entries.map(\.modificationDate), [0, 5, 5, 5].map { Date(timeIntervalSince1970: $0) })
        // size だけは pax の値があっても header の field を先に読む。
        XCTAssertEqual(outcome {
            try open(tar(member(), pax("x", [("size", ascii("0"))]), member { $0.put(ones(12), at: Offset.size) })).count
        }, .failure(.malformed("negative tar size field")))
    }

    func testRecordLimitBelowZeroIsRejectedEvenWithoutPAX() throws {
        let archive = tar(member(name: "a"), member(name: "b"))
        for (limit, expected) in [(-1, Result<Int, KaitoError>.failure(.limitExceeded("pax metadata record count"))),
                                  (0, .success(2))] {
            var options = ReaderOptions()
            options.limits.maxMetadataRecordCount = limit
            XCTAssertEqual(outcome { try open(archive, options).count }, expected, "limit \(limit)")
        }
    }

    // MARK: - formatSpecific と metadata 予算

    func testFormatSpecificStaysPerMemberAcrossRepeatedOwners() throws {
        // 同じ所有者の並び、link を持つ member、8 種類を超える所有者の循環を混ぜる。
        var parts: [Data] = [], expected: [[String: String]] = []
        func append(_ type: UInt8, uid: Int, gid: Int, link: String = "", body: Data = Data(),
                    description: String? = nil, extra: [String: String] = [:]) {
            let index = expected.count
            parts.append(member(name: "m\(index)", body: body) {
                $0.bytes[Offset.type] = type
                $0.put(padded(String(uid, radix: 8), to: 8), at: Offset.uid)
                $0.put(padded(String(gid, radix: 8), to: 8), at: Offset.gid)
                $0.put(ascii(link), at: Offset.link)
            })
            var specific = ["typeFlag": description ?? String(UnicodeScalar(type)), "uid": String(uid), "gid": String(gid)]
            if !link.isEmpty { specific["linkPath"] = link }
            expected.append(specific.merging(extra) { $1 })
        }
        let file = UInt8(ascii: "0")
        for round in 0..<3 {
            for owner in 0..<11 {
                let first = expected.count
                append(file, uid: owner, gid: owner / 3)
                append(UInt8(ascii: "1"), uid: owner, gid: owner / 3, link: "m\(first)",
                       extra: ["hardLinkTargetIndex": String(first)])
                append(UInt8(ascii: "1"), uid: owner, gid: owner / 3, link: "missing\(round)")
                append(file, uid: owner, gid: owner / 3, link: "file-with-link")
                append(file, uid: owner, gid: owner / 3)
                append(file, uid: owner / 3, gid: owner)
            }
        }
        for (type, description) in [(UInt8(0), "NUL"), (1, "0x01"), (0x37, "7"), (0x7F, "0x7f"), (0xFF, "0xff")] {
            append(type, uid: 1, gid: 0, description: description)
        }
        for (charset, extra) in [(ascii("BINARY"), ["hdrcharset": "BINARY"]), (ascii("binary"), ["hdrcharset": "binary"]),
                                 ([0xFF], [:]), ([0xFE], [:])] as [([UInt8], [String: String])] {
            parts.append(pax("x", [("hdrcharset", charset)]))
            append(file, uid: 1, gid: 0, extra: extra)
            append(file, uid: 1, gid: 0)
        }
        for (map, count) in [("0,1", 1), ("0,1,2,1", 2), ("0,1", 1)] {
            parts.append(pax("x", [("GNU.sparse.size", ascii("4")), ("GNU.sparse.map", ascii(map))]))
            append(file, uid: 1, gid: 0, body: Data(repeating: 0x41, count: count),
                   extra: ["sparse": "GNU.sparse 0.1", "sparseFragmentCount": String(count)])
            append(file, uid: 1, gid: 0)
        }
        let entries = try open(tar(parts))
        XCTAssertEqual(entries.count, expected.count)
        for (entry, specific) in zip(entries, expected) {
            XCTAssertEqual(entry.formatSpecific, specific, entry.name)
        }
    }

    func testSparseVersionsWithTheSameShapeKeepTheirOwnFormatSpecific() throws {
        // 所有者・型・fragment の数がすべて同じで、sparse の版だけが違う member を並べる。
        let map = ascii("1\n0\n1\n")
        let versions: [String: ([(String, [UInt8])], Data)] = [
            "GNU.sparse 0.0": ([("GNU.sparse.size", ascii("4")), ("GNU.sparse.numblocks", ascii("1")),
                                ("GNU.sparse.offset", ascii("0")), ("GNU.sparse.numbytes", ascii("1"))], Data([0x41])),
            "GNU.sparse 0.1": ([("GNU.sparse.size", ascii("4")), ("GNU.sparse.map", ascii("0,1"))], Data([0x41])),
            "GNU.sparse 1.0": ([("GNU.sparse.major", ascii("1")), ("GNU.sparse.minor", ascii("0")),
                                ("GNU.sparse.realsize", ascii("4"))], Data(map + zeros(512 - map.count) + [0x41])),
        ]
        let order = ["GNU.sparse 0.0", "GNU.sparse 0.1", "GNU.sparse 1.0", "GNU.sparse 0.1", "GNU.sparse 0.0"]
        let entries = try open(tar(order.flatMap { version -> [Data] in
            let (records, body) = versions[version]!
            return [pax("x", records), member(body: body)]
        }))
        XCTAssertEqual(entries.map(\.formatSpecific), order.map {
            ["typeFlag": "0", "uid": "0", "gid": "0", "sparse": $0, "sparseFragmentCount": "1"]
        })
        XCTAssertEqual(entries.map(\.uncompressedSize), order.map { _ in 4 })
    }

    func testTotalMetadataBoundaryCountsEveryFormatSpecificByte() throws {
        let archive = tar([
            member(name: "dir/plain") { $0.put(ascii("7777777"), at: Offset.uid) },
            member(name: "dir/plain2") { $0.put(ascii("7777777"), at: Offset.uid) },
            member(name: "alias") { $0.bytes[Offset.type] = UInt8(ascii: "1"); $0.put(ascii("dir/plain"), at: Offset.link) },
            member(name: "symbolic") { $0.bytes[Offset.type] = UInt8(ascii: "2"); $0.put(ascii("a/b/c"), at: Offset.link) },
            pax("x", [("hdrcharset", ascii("BINARY")), ("path", ascii("charset/name"))]), member(),
            pax("x", [("GNU.sparse.size", ascii("4")), ("GNU.sparse.map", ascii("0,1"))]),
            member(name: "sparse", body: Data([0x41])),
            member(name: "last"),
        ])
        let entries = try open(archive)
        XCTAssertEqual(entries.compactMap { $0.formatSpecific["hardLinkTargetIndex"] }, ["0"])
        func bytes(_ values: [String: String]) -> UInt64 {
            values.reduce(0) { $0 + UInt64($1.key.utf8.count + $1.value.utf8.count) }
        }
        var pending: UInt64 = 0, published: [UInt64] = []
        for entry in entries {
            let shared = entry.formatSpecific.filter { $0.key != "linkPath" && $0.key != "hardLinkTargetIndex" }
            let name = UInt64(entry.rawName.bytes.count)
            pending += 256 + name + UInt64(entry.formatSpecific["linkPath"]?.utf8.count ?? 0) + bytes(shared)
            published.append(256 + name + UInt64(entry.name.utf8.count) + bytes(entry.formatSpecific)
                + entry.pathComponents.reduce(0) { $0 + UInt64($1.utf8.count + MemoryLayout<String>.stride) })
        }
        func attempt(_ limit: UInt64) -> Result<[ArchiveEntry], KaitoError> {
            outcome { try open(archive, ReaderOptions(limits: ReadLimits(maxTotalMetadataSize: limit))) }
        }
        // 予算は「保留分の合計、公開分を一件ずつ」の順に積む。各段の一つ手前で止まり、文言は累計を示す。
        var total: UInt64 = 0
        for cost in [pending] + published {
            total += cost
            XCTAssertEqual(attempt(total - 1),
                           .failure(.limitExceeded("size \(total) exceeds limit \(total - 1)")))
        }
        XCTAssertEqual(attempt(total), .success(entries))
    }

    // MARK: - 組み立て

    private enum Offset {
        static let name = 0, mode = 100, uid = 108, gid = 116, size = 124, mtime = 136, checksum = 148
        static let type = 156, link = 157, magic = 257, prefix = 345
    }

    private static let overflow = KaitoError.malformed("unsigned integer multiplication overflow")

    private struct RawHeader {
        var bytes = [UInt8](repeating: 0, count: 512)

        init(name: [UInt8] = Array("file".utf8)) {
            put(name, at: Offset.name)
            bytes[Offset.type] = UInt8(ascii: "0")
            put(Array("ustar".utf8) + [0, 0x30, 0x30], at: Offset.magic)
        }

        mutating func put(_ field: [UInt8], at offset: Int) {
            bytes.replaceSubrange(offset..<(offset + field.count), with: field)
        }

        /// checksum field を space とみなした和。
        private var blanked: [UInt8] {
            var result = bytes
            result.replaceSubrange(148..<156, with: repeatElement(0x20, count: 8))
            return result
        }
        var sum: UInt64 { blanked.reduce(0) { $0 + UInt64($1) } }
        var signedSum: Int64 { blanked.reduce(0) { $0 + Int64(Int8(bitPattern: $1)) } }

        func sealed() -> [UInt8] {
            let digits = Array(String(sum, radix: 8).utf8)
            var result = bytes
            result.replaceSubrange(148..<156, with: [UInt8](repeating: 0x30, count: 6 - digits.count) + digits + [0, 0x20])
            return result
        }
    }

    private func ascii(_ text: String) -> [UInt8] { text.unicodeScalars.map { UInt8($0.value) } }
    private func zeros(_ count: Int) -> [UInt8] { [UInt8](repeating: 0, count: count) }
    private func ones(_ count: Int) -> [UInt8] { [UInt8](repeating: 0xFF, count: count) }
    private func join(_ parts: [UInt8]...) -> [UInt8] { Array(parts.joined()) }
    private func padded(_ text: String, to width: Int, with byte: UInt8 = 0) -> [UInt8] {
        ascii(text) + [UInt8](repeating: byte, count: width - text.utf8.count)
    }

    private func block(_ change: (inout RawHeader) -> Void) -> TarHeaderBlock {
        var header = RawHeader()
        change(&header)
        return TarHeaderBlock(bytes: header.bytes)
    }

    /// header（size と checksum を埋める）と、512 byte に揃えた本文。`change` は size より後に効く。
    private func member(name: String = "file", body: Data = Data(), _ change: (inout RawHeader) -> Void = { _ in }) -> Data {
        var header = RawHeader(name: ascii(name))
        header.put(padded(String(body.count, radix: 8), to: 12), at: Offset.size)
        change(&header)
        return Data(header.sealed()) + body + Data(count: (512 - body.count % 512) % 512)
    }

    private func pax(_ type: String, _ records: [(String, [UInt8])]) -> Data {
        var payload = Data()
        for (key, value) in records {
            let body = join([0x20], ascii(key), [0x3D], value, [0x0A])
            var length = body.count
            while String(length).utf8.count + body.count != length { length = String(length).utf8.count + body.count }
            payload.append(contentsOf: ascii(String(length)) + body)
        }
        return member(name: "PaxHeader", body: payload) { $0.bytes[Offset.type] = ascii(type)[0] }
    }

    private func tar(_ parts: Data...) -> Data { tar(parts) }
    private func tar(_ parts: [Data]) -> Data { parts.reduce(Data(), +) + Data(count: 1_024) }

    private func open(_ archive: Data, _ options: ReaderOptions = ReaderOptions()) throws -> [ArchiveEntry] {
        try ArchiveReader.open(data: archive, options: options).entries
    }

    private func outcome<Value>(_ body: () throws -> Value) -> Result<Value, KaitoError> {
        do { return .success(try body()) } catch let error as KaitoError { return .failure(error) }
        catch { return .failure(.malformed("unexpected error \(error)")) }
    }

    // MARK: - 数値 field の参照

    private struct XorShift {
        var state: UInt64
        mutating func next(_ limit: Int) -> Int {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return Int(state % UInt64(limit))
        }
    }

    private func randomField(width: Int, using random: inout XorShift) -> [UInt8] {
        var field: [UInt8]
        if random.next(3) == 0 {
            // base-256。符号拡張に当たる 0 / FF の並びを先頭に置く。
            field = [[0x80, 0x80, 0x81, 0xBF, 0xC0, 0xFF, 0xFF][random.next(7)]]
            let fill: UInt8 = field[0] >= 0xC0 ? 0xFF : 0, run = random.next(width)
            while field.count < width {
                field.append(field.count <= run ? fill : UInt8(random.next(256)))
            }
        } else {
            field = [UInt8](repeating: 0x20, count: random.next(4))
            if random.next(4) == 0 { field.append(UInt8(ascii: "-")) }
            let digits = random.next(width + 1)
            while field.count < width {
                field.append(field.count < digits ? UInt8(0x30 + random.next(8)) : [0, 0x20][random.next(2)])
            }
        }
        if random.next(4) == 0 {
            field[random.next(width)] = [0, 0x20, 0x2D, 0x2F, 0x37, 0x38, 0x7F, 0x80, 0xFF][random.next(9)]
        }
        return field
    }

    private enum Reference {
        /// octal は「space*、桁*、（NUL か space）*」。base-256 は先頭 byte の下位 6 bit から続く整数。
        static func unsigned(_ field: [UInt8], _ name: String) -> Result<UInt64, KaitoError> {
            guard let first = field.first else { return .failure(.malformed("empty tar \(name) field")) }
            if first >= 0xC0 { return .failure(.malformed("negative tar \(name) field")) }
            if first >= 0x80 {
                let significant = ([first - 0x80] + field.dropFirst()).drop { $0 == 0 }
                return significant.count > 8 ? .failure(overflow) : .success(bigEndian(significant))
            }
            let text = field.drop { $0 == 0x20 }
            let digits = text.prefix { (0x30...0x37).contains($0) }
            guard text.dropFirst(digits.count).allSatisfy({ $0 == 0 || $0 == 0x20 }) else {
                return .failure(.malformed("invalid octal tar \(name) field"))
            }
            return .success(digits.reduce(0) { $0 << 3 | UInt64($1 - 0x30) })
        }

        static func time(_ field: [UInt8]) -> Result<UInt64, KaitoError> {
            if field[0] >= 0xC0 {
                guard field.dropLast(8).allSatisfy({ $0 == 0xFF }) else {
                    return .failure(.malformed("tar mtime is out of range"))
                }
                let value = Int64(bitPattern: bigEndian(field.suffix(8)))
                guard value < 0 else { return .failure(.malformed("invalid tar mtime sign")) }
                return .success(Double(value).bitPattern)
            }
            let text = field.drop { $0 == 0x20 }
            guard text.first == UInt8(ascii: "-") else { return unsigned(field, "mtime").map { Double($0).bitPattern } }
            let magnitude = Array(text.dropFirst())
            return unsigned(magnitude, "mtime").flatMap { value in
                magnitude.contains { (0x30...0x37).contains($0) }
                    ? .success((-Double(value)).bitPattern) : .failure(.malformed("invalid tar mtime"))
            }
        }

        private static func bigEndian(_ bytes: some Sequence<UInt8>) -> UInt64 {
            bytes.reduce(0) { $0 << 8 | UInt64($1) }
        }
    }
}
