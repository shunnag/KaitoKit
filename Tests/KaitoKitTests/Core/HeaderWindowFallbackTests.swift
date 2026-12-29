import Foundation
import XCTest
@testable import KaitoKit

/// 窓の先読みが読めない byte に当たっても、求められた byte が読めれば結果を変えないこと。
final class HeaderWindowFallbackTests: RAR4BuilderTestCase {
    private typealias Fault = ReadFaultByteSource.Fault

    // MARK: - 窓

    private func fixedWindow(_ base: ReadFaultByteSource, maximumReadSize: Int = Int.max) -> HeaderWindowByteSource {
        HeaderWindowByteSource(base: base, planner: HeaderReadPlanner(.fixed(16 << 10)), maximumReadSize: maximumReadSize)
    }

    private func assertReads(_ window: HeaderWindowByteSource, _ base: ReadFaultByteSource, _ range: Range<Int>,
                             attempts: [Range<Int>], line: UInt = #line) throws {
        XCTAssertEqual(try readByteRange(source: window, offset: UInt64(range.lowerBound), count: range.count), base.bytes(range), line: line)
        XCTAssertEqual(base.takeAttempts(), attempts, line: line)
    }

    private func assertFails(_ window: HeaderWindowByteSource, _ base: ReadFaultByteSource, _ range: Range<Int>,
                             attempts: [Range<Int>], line: UInt = #line) {
        XCTAssertThrowsError(try readByteRange(source: window, offset: UInt64(range.lowerBound), count: range.count), line: line) {
            XCTAssertEqual($0 as? Fault, attempts.last.map { Fault(offset: $0.lowerBound, count: $0.count) }, line: line)
        }
        XCTAssertEqual(base.takeAttempts(), attempts, line: line)
    }

    /// 失敗した窓の終わりまでは求められた分だけを読み、同じ範囲を先読みし直さない。抜けたら窓に戻る。
    func testFailedSpeculationServesTheRequestAndIsNotRepeated() throws {
        let base = ReadFaultByteSource(count: 64 << 10, fault: 10_000)
        let window = fixedWindow(base)
        try assertReads(window, base, 0..<100, attempts: [0..<16_384, 0..<100])
        try assertReads(window, base, 40..<100, attempts: [])
        try assertReads(window, base, 200..<250, attempts: [200..<250])
        try assertReads(window, base, 9_990..<10_000, attempts: [9_990..<10_000])
        assertFails(window, base, 9_995..<10_005, attempts: [10_000..<10_005])
        try assertReads(window, base, 10_001..<10_061, attempts: [10_001..<10_061])
        try assertReads(window, base, 16_383..<16_400, attempts: [16_383..<16_400])
        try assertReads(window, base, 16_400..<16_500, attempts: [16_400..<32_784])
        try assertReads(window, base, 30_000..<30_100, attempts: [])
    }

    /// 求められた byte が読めないときの誤りは、その byte だけを読んだときの誤りである。
    func testFaultInTheRequestReportsTheErrorOfTheExactRead() throws {
        let base = ReadFaultByteSource(count: 64 << 10, fault: 50)
        let window = fixedWindow(base)
        assertFails(window, base, 0..<100, attempts: [0..<16_384, 0..<100])
        assertFails(window, base, 0..<100, attempts: [0..<100])
        try assertReads(window, base, 0..<50, attempts: [0..<50])
        base.fail(at: nil)
        try assertReads(window, base, 0..<100, attempts: [50..<100])
    }

    /// 短く返してから失敗する source では、読めた分が求めを覆えば窓に残し、読み直さない。
    func testReadablePrefixThatCoversTheRequestStaysInTheWindow() throws {
        let base = ReadFaultByteSource(count: 64 << 10, fault: 10_000, returnsReadablePrefix: true)
        let window = fixedWindow(base)
        try assertReads(window, base, 0..<100, attempts: [0..<16_384, 10_000..<16_384])
        try assertReads(window, base, 9_000..<10_000, attempts: [])
        assertFails(window, base, 9_990..<10_010, attempts: [10_000..<10_010])
        try assertReads(window, base, 10_001..<10_011, attempts: [10_001..<10_011])

        let short = ReadFaultByteSource(count: 64 << 10, fault: 50, returnsReadablePrefix: true)
        assertFails(fixedWindow(short), short, 0..<100, attempts: [0..<16_384, 50..<16_384, 0..<100, 50..<100])
    }

    func testExactReadsRespectTheMaximumReadSize() throws {
        let base = ReadFaultByteSource(count: 64 << 10, fault: 950)
        let window = fixedWindow(base, maximumReadSize: 1_000)
        try assertReads(window, base, 0..<100, attempts: [0..<1_000, 0..<100])
        try assertReads(window, base, 960..<3_460, attempts: [960..<1_960, 1_960..<2_960, 2_960..<3_460])
        try assertReads(window, base, 3_460..<3_470, attempts: [3_460..<4_460])
    }

    /// 失敗の間も header の間隔は planner に溜まり、抜けた後の窓の大きさは失敗が無いときと同じになる。
    func testPlannerKeepsItsStateAcrossAFailedSpeculation() throws {
        let base = ReadFaultByteSource(count: 4 << 20, fault: 8_000)
        let window = HeaderWindowByteSource(base: base, planner: HeaderReadPlanner(.adaptive))
        try assertReads(window, base, 0..<10, attempts: [0..<16_384, 0..<10])
        window.noteBlock(offset: 0, nextOffset: 4_096)
        try assertReads(window, base, 4_096..<4_106, attempts: [4_096..<4_106])
        try assertReads(window, base, 16_384..<16_394, attempts: [16_384..<16_384 + (256 << 10)])
    }

    // MARK: - 形式

    private struct Member {
        /// open が求める header の byte。
        let header: Range<Int>
        let data: Range<Int>
    }

    private struct Fixture {
        let name: String
        let bytes: Data
        let members: [Member]
        /// 形式の側が header の先頭から一度に求める byte 数。header より長ければ本文の先頭にも掛かる。
        var requestSize = 0
        /// 窓とは別に、open が必ず読む先頭の byte 数。
        var prefixSize = 0
        let open: (any ByteSource, ReaderOptions) throws -> any FormatReader

        /// `index` 番目の member の本文のうち、open の間に誰も求めない範囲。
        func unrequestedData(_ index: Int) -> Range<Int> {
            let member = members[index]
            let start = max(member.data.lowerBound, member.header.lowerBound + requestSize, prefixSize)
            return min(start, member.data.upperBound)..<member.data.upperBound
        }
    }

    private static let payloadSize = 40_000

    private func fixtures() throws -> [Fixture] {
        let names = (0..<3).map { "entry-\($0).bin" }
        let payloads = (0..<3).map { index in Data(repeating: UInt8(0x30 + index), count: Self.payloadSize) }
        var fixtures: [Fixture] = []

        for (name, variant, headerSize) in [("newc", .newc, 110), ("crc", .crc, 110), ("odc", .odc, 76)] as [(String, CpioArchiveBuilder.Variant, Int)] {
            var builder = CpioArchiveBuilder()
            let members = zip(names, payloads).map { name, payload in
                let start = builder.record(name, payload: Array(payload), variant: variant)
                let header = start..<start + headerSize + name.utf8.count + 1
                let data = variant == .odc ? header.upperBound : (header.upperBound + 3) / 4 * 4
                return Member(header: header, data: data..<data + payload.count)
            }
            builder.trailer(variant)
            fixtures.append(Fixture(name: name, bytes: builder.data, members: members, requestSize: 110) {
                try CpioReader(source: $0, options: $1)
            })
        }

        var ar = ArArchiveBuilder()
        let arMembers = zip(names, payloads).map { name, payload in
            let start = ar.extended(name, payload: Array(payload))
            let data = start + 60 + name.utf8.count
            return Member(header: start..<data, data: data..<data + payload.count)
        }
        fixtures.append(Fixture(name: "ar", bytes: ar.data, members: arMembers) { try ArReader(source: $0, options: $1) })

        for level: UInt8 in 0...3 {
            var bytes = Data()
            let members = try zip(names, payloads).map { name, payload in
                let start = bytes.count
                bytes.append(try LHATestSupport.makeMember(HandLHAEntry(name: name, contents: payload, headerLevel: level)))
                return Member(header: start..<bytes.count - payload.count, data: bytes.count - payload.count..<bytes.count)
            }
            fixtures.append(Fixture(name: "lha level \(level)", bytes: bytes + [0], members: members) {
                try LHAReader(source: $0, options: $1)
            })
        }

        let files = zip(names, payloads).map { FileFixture(name: Array($0.utf8), contents: $1) }
        var offset = RAR4Reader.signature.count + makeMainHeader().count
        let rar4Members = files.map { file in
            let data = offset + makeFileHeader(file).count
            defer { offset = data + file.contents.count }
            return Member(header: offset..<data, data: data..<data + file.contents.count)
        }
        fixtures.append(Fixture(name: "rar4", bytes: makeArchive(files: files), members: rar4Members) {
            try RAR4Reader(source: $0, options: $1)
        })

        // RAR5 と tar は ByteReader を通すので、header ごとに 16 KiB と 4 KiB を窓に求める。
        let rar5 = RAR5TestSupport.archive(blocks: zip(names, payloads).map { RAR5TestSupport.storedFile(name: $0, contents: $1) })
        let rar5Members = try RAR5TestSupport.blockLayouts(in: Array(rar5)).filter { !$0.data.isEmpty }.map {
            Member(header: $0.offset..<$0.body.upperBound, data: $0.data)
        }
        fixtures.append(Fixture(name: "rar5", bytes: rar5, members: rar5Members, requestSize: 16 << 10, prefixSize: 512) {
            try RAR5Reader(source: $0, options: $1)
        })

        let tar = try TarTestSupport.makeTar(entries: zip(names, payloads).map { HandTarEntry(name: $0, contents: $1) })
        let stride = 512 + (Self.payloadSize + 511) / 512 * 512
        let tarMembers = payloads.indices.map { index in
            let data = index * stride + 512
            return Member(header: data - 512..<data, data: data..<data + Self.payloadSize)
        }
        fixtures.append(Fixture(name: "tar", bytes: tar, members: tarMembers, requestSize: 4 << 10) {
            try TarReader(source: $0, options: $1)
        })
        return fixtures
    }

    private func forEachFixture(_ body: (Fixture, ReadFaultByteSource, ReaderOptions, [ArchiveEntry], String) throws -> Void) throws {
        for fixture in try fixtures() {
            for latency in [InputLatency.low, .high] {
                let source = ReadFaultByteSource(Array(fixture.bytes))
                var options = ReaderOptions()
                options.inputLatency = latency
                let entries = try fixture.open(source, options).entries
                XCTAssertEqual(entries.count, fixture.members.count, fixture.name)
                try body(fixture, source, options, entries, "\(fixture.name) latency=\(latency)")
            }
        }
    }

    /// 本文の読めない byte は open を失敗させず、その entry を読み出したときにだけ現れる。
    func testPayloadFaultsAppearOnlyWhenTheEntryIsRead() throws {
        try forEachFixture { fixture, source, options, entries, label in
            for index in fixture.members.indices {
                let free = fixture.unrequestedData(index)
                XCTAssertGreaterThan(free.count, 20_000, label)
                var failedOpens: [Int] = []
                for fault in [free.lowerBound, free.lowerBound + 1, free.lowerBound + free.count / 2, free.upperBound - 1] {
                    source.fail(at: fault)
                    guard let reader = try? fixture.open(source, options) else {
                        failedOpens.append(fault)
                        continue
                    }
                    XCTAssertEqual(reader.entries, entries, "\(label) fault=\(fault)")
                    for (position, entry) in reader.entries.enumerated() {
                        let result = Result { try reader.stream(for: entry, limits: ReadLimits()).readAll() }
                        if position == index {
                            XCTAssertThrowsError(try result.get(), "\(label) fault=\(fault)") { XCTAssertTrue($0 is Fault, "\(label) \($0)") }
                        } else {
                            XCTAssertEqual(try result.get(), Data(fixture.bytes[fixture.members[position].data]), "\(label) fault=\(fault)")
                        }
                    }
                }
                XCTAssertEqual(failedOpens, [], "\(label) member=\(index) data=\(fixture.members[index].data)")
            }
        }
    }

    /// header の読めない byte は open を失敗させる。誤りは窓全体ではなく、header の読み出しのものになる。
    func testHeaderFaultsReportTheHeaderRead() throws {
        try forEachFixture { fixture, source, options, _, label in
            for member in fixture.members.dropFirst() {
                let maximum = max(member.header.count, fixture.requestSize)
                var unexpected: [String] = []
                for fault in member.header {
                    source.fail(at: fault)
                    do {
                        _ = try fixture.open(source, options)
                        unexpected.append("\(fault) opened")
                    } catch let error as Fault {
                        if !(error.offset..<error.offset + error.count).contains(fault) || error.count > maximum
                            || error.offset < member.header.lowerBound {
                            unexpected.append("\(fault) \(error)")
                        }
                    }
                }
                XCTAssertEqual(unexpected.prefix(3), [], "\(label) header=\(member.header)")
            }
        }
    }
}
