import Foundation
import KaitoKit

/// `drain` が読むのをやめる条件。decoder と stream で同じ名前を使う。
enum DrainStop {
    /// 終わりの状態になるまで読む。decoder は `isFinished`、stream は `remaining == 0` を終わりとする。
    /// 終わりの状態にする最後の読み出しだけは、0 バイトを返してもよい。
    case finished
    /// `finished` と同じところまで読む。終わりの状態になる前の読み出しは、どれも 1 バイト以上を返さなければならない。
    case finishedWithoutEmptyRead
    /// 0 バイトが返るまで読む。終わりの状態は見ない（要るなら呼び出し側で確かめる）。
    case zeroRead
}

/// `drain` が decoder や stream の異常を見つけたときの error。
enum DrainError: Error {
    /// 終わりの状態にならないのに 0 バイトを返した。
    case noProgress
    /// `maxReads` 回読んでも終わらない。
    case tooManyReads
}

/// `decoder` を `stop` まで `bufferSize` バイトずつ読み、出力をつなげて返す。
///
/// 0 バイトの読み出しで終わらない decoder と、`maxReads` 回を超えて読む decoder は throw する。
func drain(_ decoder: any Decompressor, bufferSize: Int = 4096, maxReads: Int = .max,
           until stop: DrainStop = .finished) throws -> Data {
    var output = Data()
    try drainLoop(bufferSize: bufferSize, maxReads: maxReads, until: stop,
                  isFinished: { decoder.isFinished }, read: { try decoder.read(into: $0) },
                  receive: { output.append(contentsOf: $0) })
    return output
}

/// `drain` の出力を `[UInt8]` で返す。
func drainBytes(_ decoder: any Decompressor, bufferSize: Int = 4096, maxReads: Int = .max,
                until stop: DrainStop = .finished) throws -> [UInt8] {
    var output: [UInt8] = []
    try drainLoop(bufferSize: bufferSize, maxReads: maxReads, until: stop,
                  isFinished: { decoder.isFinished }, read: { try decoder.read(into: $0) },
                  receive: { output.append(contentsOf: $0) })
    return output
}

/// entry の `stream` を `stop` まで `bufferSize` バイトずつ読み、出力をつなげて返す。
func drain(_ stream: EntryStream, bufferSize: Int = 4096, maxReads: Int = .max,
           until stop: DrainStop = .zeroRead) throws -> Data {
    var output = Data()
    try drainLoop(bufferSize: bufferSize, maxReads: maxReads, until: stop,
                  isFinished: { stream.remaining == 0 }, read: { try stream.read(into: $0) },
                  receive: { output.append(contentsOf: $0) })
    return output
}

private func drainLoop(bufferSize: Int, maxReads: Int, until stop: DrainStop, isFinished: () -> Bool,
                       read: (UnsafeMutableRawBufferPointer) throws -> Int,
                       receive: (ArraySlice<UInt8>) -> Void) throws {
    precondition(bufferSize > 0)
    var buffer = [UInt8](repeating: 0, count: bufferSize)
    var reads = 0
    while stop == .zeroRead || !isFinished() {
        guard reads < maxReads else { throw DrainError.tooManyReads }
        let count = try buffer.withUnsafeMutableBytes { try read($0) }
        reads += 1
        guard count > 0 else {
            if count == 0, stop == .zeroRead || (stop == .finished && isFinished()) { return }
            throw DrainError.noProgress
        }
        receive(buffer.prefix(count))
    }
}
