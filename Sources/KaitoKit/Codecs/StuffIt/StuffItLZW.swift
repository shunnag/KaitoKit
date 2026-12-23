// Clean-room format inputs: 指定レポート Ch.04 の method 2 と共通 bit 規則に基づく。
// XADMaster / The Unarchiver / stuffit-go 等の実装ソースは参照していない。
import Foundation

final class StuffItLZW: Decompressor {
    private static let dictionaryCapacity = 16_384
    /// 辞書の一語。prefix の句の後ろに last を足した句で、先頭の byte と長さも持つ。長さが先に分かるので、prefix を
    /// 一度だけ逆に辿りながら、句を出力先の末尾側から直接書ける。
    private struct Phrase {
        var prefix: UInt16
        var length: UInt16
        var first: UInt8
        var last: UInt8
    }
    private let input: StuffItPackedInput
    private let phrases: UnsafeMutablePointer<Phrase>
    // 呼出側の buffer の残りに収まらない句だけを展開し、続く read で残りを渡す。pending は未出力の末尾の長さ。
    private let spill: UnsafeMutablePointer<UInt8>
    private var spillCount = 0
    private var pending = 0
    private var width = 9
    private var next = 257
    private var previous = -1
    private var codeCount = 0
    private var remaining: UInt64
    var isFinished: Bool { remaining == 0 }

    init(input: StuffItPackedInput, size: UInt64, limits: ReadLimits) throws {
        // 語ごとに Int 一つと 2 byte と数える宣言上の見積り。実際の確保量はこれより小さいが、受理する上限を変えない。
        try Checked.size(16_384 * UInt64(MemoryLayout<Int>.stride + 2), limit: limits.maxDictionarySize)
        self.input = input; remaining = size
        phrases = .allocate(capacity: Self.dictionaryCapacity); spill = .allocate(capacity: Self.dictionaryCapacity)
        phrases.initialize(repeating: Phrase(prefix: 0, length: 0, first: 0, last: 0), count: Self.dictionaryCapacity)
        for i in 0..<256 { phrases[i] = Phrase(prefix: 0, length: 1, first: UInt8(i), last: UInt8(i)) }
    }
    deinit { phrases.deallocate(); spill.deallocate() }

    /// 次の句の符号を返す。直前の句に次の句の先頭 byte を足した語を、返す前に辞書へ加える。
    @inline(__always) private func token() throws -> Int {
        var code: Int
        while true {
            code = try input.bits(width, lsb: true)
            codeCount = (codeCount + 1) & 7
            if code != 256 { break }
            if codeCount != 0 {
                for _ in codeCount..<8 { _ = try input.bits(width, lsb: true) }
            }
            width = 9; next = 257; previous = -1; codeCount = 0
        }
        if previous == -1 {
            guard code < 256 else { throw KaitoError.malformed("StuffIt LZW first code") }
            previous = code
            return code
        }
        guard code <= next, code < Self.dictionaryCapacity else { throw KaitoError.malformed("StuffIt LZW dictionary code") }
        if next < Self.dictionaryCapacity {
            // 語は必ず先に加えた語だけを延ばす。辿る鎖は語の番号とともに短くなり、句は展開領域に収まる。
            guard previous < next else { throw KaitoError.malformed("StuffIt LZW prefix cycle") }
            let prefix = phrases[previous]
            guard Int(prefix.length) < Self.dictionaryCapacity - 1 else { throw KaitoError.malformed("StuffIt LZW prefix chain") }
            // code == next は、直前の句とその先頭 byte から成る、いま加える語そのものを指す。
            let last = code == next ? prefix.first : phrases[code].first
            phrases[next] = Phrase(prefix: UInt16(previous), length: prefix.length + 1, first: prefix.first, last: last)
            next += 1
            if width < 14 && next == (1 << width) { width += 1 }
        }
        previous = code
        return code
    }
    /// `code` の句を destination[0..<length] へ末尾から書く。
    @inline(__always) private func expand(_ code: Int, to destination: UnsafeMutablePointer<UInt8>, length: Int) {
        var code = code, index = length
        while index > 0 {
            index -= 1
            let phrase = phrases[code]
            destination[index] = phrase.last
            code = Int(phrase.prefix)
        }
    }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let count = Int(min(UInt64(buffer.count), remaining))
        guard count > 0, let base = buffer.baseAddress else { return 0 }
        let destination = base.assumingMemoryBound(to: UInt8.self)
        var written = 0
        while written < count {
            if pending == 0 {
                let code = try token(), length = Int(phrases[code].length)
                // count - written は remaining を超えないので、収まる句は宣言長の検査も満たす。
                if length <= count - written {
                    expand(code, to: destination + written, length: length)
                    written += length; remaining -= UInt64(length)
                    continue
                }
                expand(code, to: spill, length: length)
                spillCount = length; pending = length
                guard UInt64(length) <= remaining else { throw KaitoError.malformed("StuffIt LZW output length") }
            }
            let n = min(pending, count - written)
            (destination + written).update(from: spill + (spillCount - pending), count: n)
            pending -= n; written += n; remaining -= UInt64(n)
        }
        return written
    }
}
