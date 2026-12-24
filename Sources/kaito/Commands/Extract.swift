import Foundation
import KaitoKit

private struct ExtractArguments {
    let archive: String
    let output: String
    let password: String?
    let decodeThreads: Int?
    let inputLatency: InputLatency
}

private func parseExtract(_ arguments: [String]) throws -> ExtractArguments {
    var archive: String?
    var output: String?
    var password = PasswordArgument()
    var threads = DecodeThreadsArgument()
    var latency = InputLatencyArgument()
    var cursor = ArgumentCursor(arguments)

    while let argument = cursor.next() {
        switch argument {
        case "-o":
            output = try cursor.value(unlessSet: output)
        case "-p":
            try password.parse(from: &cursor)
        case "--password-stdin":
            try password.parseStdin()
        case "--input-latency":
            try latency.parse(from: &cursor)
        case "--threads":
            try threads.parse(from: &cursor)
        default:
            guard !argument.hasPrefix("-"), archive == nil else {
                throw CLIError.usage(usage)
            }
            archive = argument
        }
    }

    guard let archive, let output else { throw CLIError.usage(usage) }
    return ExtractArguments(archive: archive, output: output, password: try password.read(), decodeThreads: threads.value, inputLatency: latency.value)
}

func runExtract(_ arguments: [String]) throws {
    let parsed = try parseExtract(arguments)
    let reader = try openArchive(parsed.archive, password: parsed.password, decodeThreads: parsed.decodeThreads, inputLatency: parsed.inputLatency)
    let directory = URL(fileURLWithPath: parsed.output, isDirectory: true)
    var failures = 0
    // 一部の entry が失敗しても残りを展開し、最後の directory の mode / mtime の復元まで進む。
    for index in reader.extractionOrder() {
        let entry = reader.entries[index]
        do {
            _ = try reader.extract(entry, to: directory)
        } catch {
            failures += 1
            reportEntryFailure(error, entry: entry)
        }
    }
    if failures > 0 { throw EntryFailures(count: failures) }
}
