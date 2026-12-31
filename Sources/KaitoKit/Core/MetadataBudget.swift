import Foundation

/// 形式 metadata の読み取り量を合算し、上限で止める。ISO・UDF・WIM・CFB・CAB の header 走査が使う。
/// ISO / UDF は二つの木の走査と捨てた候補にも同じ予算を使うので参照型にする。
final class MetadataBudget {
    let limits: ReadLimits
    private let totalLimit: UInt64
    private(set) var total: UInt64 = 0

    /// 合算の上限は `maxTotalMetadataSize`。
    convenience init(_ limits: ReadLimits) {
        self.init(limits, totalLimit: limits.maxTotalMetadataSize)
    }

    /// 合算の上限を別に指定する。
    init(_ limits: ReadLimits, totalLimit: UInt64) {
        self.limits = limits
        self.totalLimit = totalLimit
    }

    func charge(_ bytes: UInt64) throws {
        total = try Checked.add(total, bytes)
        try Checked.size(total, limit: totalLimit)
    }

    /// `count × stride` の配列を一つの割り当てとして `maxMetadataSize` で検査してから合算に足す。
    func array(count: Int, stride: Int) throws {
        let size = try Checked.mul(UInt64(count), UInt64(stride))
        try Checked.size(size, limit: limits.maxMetadataSize)
        try charge(size)
    }

    /// 公開する entry 一つ分の見積りを足す。固定分の 256 byte、元の名前、復号後の名前、path component の
    /// `String` と UTF-8、`formatSpecific` の key と値の和（cpio と xar の式）。
    func chargeEntry(
        rawNameByteCount: Int, name: String, pathComponents: [String], formatSpecific: [String: String]
    ) throws {
        var cost = try Checked.add(256, UInt64(rawNameByteCount))
        cost = try Checked.add(cost, UInt64(name.utf8.count))
        cost = try Checked.add(cost, Checked.mul(UInt64(pathComponents.count), UInt64(MemoryLayout<String>.stride)))
        for component in pathComponents { cost = try Checked.add(cost, UInt64(component.utf8.count)) }
        for (key, value) in formatSpecific {
            cost = try Checked.add(cost, Checked.add(UInt64(key.utf8.count), UInt64(value.utf8.count)))
        }
        try charge(cost)
    }
}
