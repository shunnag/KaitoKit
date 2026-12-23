// 標準 RC4。StuffIt 5 と StuffIt X の暗号層、StuffIt X の RC4-stored が共有する。
import Foundation

// 順列は fork ごとに固定領域へ作り、keystream の先頭から使用する。
final class StuffItRC4 {
    private let permutation: UnsafeMutablePointer<UInt8>
    private var i = 0
    private var j = 0
    init(key: [UInt8]) throws {
        guard !key.isEmpty else { throw KaitoError.malformed("StuffIt RC4 empty key") }
        permutation = .allocate(capacity: 256)
        for i in 0..<256 { permutation[i] = UInt8(i) }
        var j = 0
        for i in 0..<256 {
            j = (j + Int(permutation[i]) + Int(key[i % key.count])) & 255
            let temporary = permutation[i]; permutation[i] = permutation[j]; permutation[j] = temporary
        }
    }
    deinit { permutation.deallocate() }
    @inline(__always) func transform(_ byte: UInt8) -> UInt8 {
        i = (i + 1) & 255; j = (j + Int(permutation[i])) & 255
        let temporary = permutation[i]; permutation[i] = permutation[j]; permutation[j] = temporary
        return byte ^ permutation[(Int(permutation[i]) + Int(permutation[j])) & 255]
    }
}
