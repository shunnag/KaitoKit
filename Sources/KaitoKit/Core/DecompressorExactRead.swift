/// 宣言長どおりの出力を求める側の読み方。`EntryStream` を通さず decoder を直接読む filter と folder の復号が使う。
extension Decompressor {
    /// `buffer` を満たすまで読む。途中で 0 byte になるか、残りより多い byte 数が返れば `.truncated`。
    func readExactly(into buffer: UnsafeMutableRawBufferPointer) throws {
        var written = 0
        while written < buffer.count {
            let count = try read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[written...]))
            guard count > 0, count <= buffer.count - written else { throw KaitoError.truncated }
            written += count
        }
    }

    /// 宣言長まで読んだ後に、出力がそこで終わることを確かめる。終端を次の読み出しで初めて知らせる decoder のために
    /// 1 byte だけ余分に読み、byte が出るか、まだ終わっていなければ `error` を投げる。読み出し自体の error はそのまま通す。
    func requireEnd(orThrow error: @autoclosure () -> KaitoError) throws {
        if isFinished { return }
        var extra: UInt8 = 0
        let count = try withUnsafeMutableBytes(of: &extra) { try read(into: $0) }
        guard count == 0, isFinished else { throw error() }
    }
}
