import Foundation

/// テストが起動した子プロセスの終了状態と出力。
struct TestProcessResult {
    let terminationReason: Process.TerminationReason
    let terminationStatus: Int32
    let standardOutput: Data
    let standardError: Data

    var succeeded: Bool { terminationReason == .exit && terminationStatus == 0 }

    var diagnostics: String {
        let output = String(decoding: standardOutput, as: UTF8.self)
        let error = String(decoding: standardError, as: UTF8.self)
        return [output, error].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

/// テストから子プロセスを起動して終わりまで待つ。失敗は `ZipTestSupportError` で報告する。
enum TestProcess {
    @discardableResult
    static func run(
        _ executable: String,
        arguments: [String],
        currentDirectory: URL? = nil,
        standardInput: Data? = nil
    ) throws -> TestProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        return try capture(process, standardInput: standardInput)
    }

    /// 子が一杯の pipe で止まらないように、出力は file へ書かせてから読む。
    static func capture(
        _ process: Process,
        standardInput: Data? = nil
    ) throws -> TestProcessResult {
        let capture = try TestFixtures.makeTemporaryDirectory(label: "command-output")
        defer { try? FileManager.default.removeItem(at: capture) }
        let outputURL = capture.appendingPathComponent("stdout")
        let errorURL = capture.appendingPathComponent("stderr")
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil),
              FileManager.default.createFile(atPath: errorURL.path, contents: nil) else {
            throw ZipTestSupportError.fixture("could not create command capture files")
        }
        let outputHandle = try FileHandle(forWritingTo: outputURL)
        let errorHandle = try FileHandle(forWritingTo: errorURL)
        defer {
            try? outputHandle.close()
            try? errorHandle.close()
        }

        var inputHandle: FileHandle?
        defer { try? inputHandle?.close() }
        if let standardInput {
            let inputURL = capture.appendingPathComponent("stdin")
            try standardInput.write(to: inputURL)
            let handle = try FileHandle(forReadingFrom: inputURL)
            inputHandle = handle
            process.standardInput = handle
        } else {
            process.standardInput = FileHandle.nullDevice
        }
        process.standardOutput = outputHandle
        process.standardError = errorHandle
        try process.run()
        process.waitUntilExit()
        try inputHandle?.close()
        try outputHandle.synchronize()
        try errorHandle.synchronize()

        return TestProcessResult(
            terminationReason: process.terminationReason,
            terminationStatus: process.terminationStatus,
            standardOutput: try Data(contentsOf: outputURL),
            standardError: try Data(contentsOf: errorURL)
        )
    }

    @discardableResult
    static func checkedRun(
        _ executable: String,
        arguments: [String],
        currentDirectory: URL? = nil,
        standardInput: Data? = nil
    ) throws -> TestProcessResult {
        let result = try run(
            executable,
            arguments: arguments,
            currentDirectory: currentDirectory,
            standardInput: standardInput
        )
        guard result.succeeded else {
            throw ZipTestSupportError.commandFailed(
                "\(executable) exited with \(result.terminationStatus): \(result.diagnostics)"
            )
        }
        return result
    }
}
