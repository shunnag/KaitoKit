import Foundation
import KaitoKit
import XCTest

/// checked-in fixture（Tests/Fixtures）とリポジトリの root の場所を一か所で決める。
///
/// `#filePath` からディレクトリの深さを数えるのはこのファイルだけにする。テストのファイルを
/// どのディレクトリへ動かしても、fixture の場所の求め方は変わらない。
enum TestFixtures {
    /// リポジトリの root（Package.swift のあるディレクトリ）。
    static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // Tests/KaitoKitTests/Support
        .deletingLastPathComponent() // Tests/KaitoKitTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // リポジトリの root

    /// checked-in fixture の root（Tests/Fixtures）。
    static let root = repositoryRoot.appendingPathComponent("Tests/Fixtures", isDirectory: true)

    /// Tests/Fixtures からの相対 path をそのまま URL にする。
    static func url(_ relativePath: String) -> URL {
        root.appendingPathComponent(relativePath)
    }

    /// `<relativePath>.b64` を読み、base64 を解いたバイト列を返す。改行など base64 以外の文字は無視する。
    static func base64(_ relativePath: String) throws -> Data {
        try base64(contentsOf: url(relativePath + ".b64"))
    }

    /// manifest や directory の一覧から得た、拡張子まで含む場所の `.b64` を読む。解き方は `base64(_:)` と同じ。
    static func base64(contentsOf url: URL) throws -> Data {
        try XCTUnwrap(
            Data(base64Encoded: Data(contentsOf: url), options: .ignoreUnknownCharacters),
            "invalid base64 fixture: \(url.path)"
        )
    }

    /// `<relativePath>.gz.b64` を読み、base64 と gzip を解いた中身を返す。
    static func gzipBase64(_ relativePath: String) throws -> Data {
        let gzip = try ArchiveReader.open(data: base64(relativePath + ".gz"))
        return try gzip.read(gzip.entries[0])
    }

    /// Tests/Fixtures からの相対 path の UTF-8 テキスト。
    static func text(_ relativePath: String) throws -> String {
        try String(contentsOf: url(relativePath), encoding: .utf8)
    }

    /// `KaitoKitTests-<label>-<UUID>` という一時ディレクトリを新しく作って返す。消すのは呼び出し側。
    static func makeTemporaryDirectory(label: String = "test") throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "KaitoKitTests-\(label)-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}
