import Foundation
import XCTest

/// テストが読む環境変数の名前が、すべて `TestEnvironment.variables` に載っていること。
final class TestEnvironmentRegistryTests: XCTestCase {
    private static let prefixes = "KAITO|KAITOKIT|STUFFIT|STUFFITX|RAR4|RAR_IO|M1B"

    /// helper とこの file を除く、KaitoKitTests の source。
    private func sources() throws -> [(path: String, text: String)] {
        let root = TestFixtures.repositoryRoot.appendingPathComponent("Tests/KaitoKitTests")
        let excluded = ["Support/TestEnvironment.swift", "Documentation/TestEnvironmentRegistryTests.swift"]
        let paths = try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted()
        XCTAssertTrue(Set(excluded).isSubset(of: paths))
        return try paths.filter { $0.hasSuffix(".swift") && !excluded.contains($0) }.map {
            ($0, try String(contentsOf: root.appendingPathComponent($0), encoding: .utf8))
        }
    }

    /// pattern の最後の group に当たった文字列と、その行番号。
    private func matches(of pattern: String, in text: String) throws -> [(text: String, line: Int)] {
        let source = text as NSString
        return try NSRegularExpression(pattern: pattern)
            .matches(in: text, range: NSRange(location: 0, length: source.length)).map { match in
                let range = match.range(at: match.numberOfRanges - 1)
                return (source.substring(with: range),
                        source.substring(to: range.location).components(separatedBy: "\n").count)
            }
    }

    func testTestsReadTheEnvironmentOnlyThroughTheHelper() throws {
        let direct = #"\benvironment\s*[?!]?\s*\[|\bprocessInfo\s*\.\s*environment\b|\bgetenv\s*\("#
        for (path, text) in try sources() {
            for (_, line) in try matches(of: direct, in: text) {
                XCTFail("\(path):\(line): read the environment through TestEnvironment")
            }
        }
    }

    func testEveryNameIsRegisteredAndUsed() throws {
        // helper へ直接渡す名前は接頭辞を問わない。変数や辞書を経る名前は接頭辞で見つける。
        let patterns = [
            #"\bTestEnvironment\s*\.\s*\w+\(\s*"([^"]*)""#,
            #""((?:\#(Self.prefixes))_[A-Z0-9_]+)""#,
        ]
        var used: Set<String> = []
        for (path, text) in try sources() {
            for (name, line) in try patterns.flatMap({ try matches(of: $0, in: text) }) {
                used.insert(name)
                XCTAssertNotNil(TestEnvironment.variables[name], "\(path):\(line): add \(name) to TestEnvironment.variables")
            }
        }
        XCTAssertEqual(Set(TestEnvironment.variables.keys).subtracting(used), [], "no test reads these variables")
    }
}
