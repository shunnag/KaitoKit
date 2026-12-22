import Foundation

// 検証済み payload の配置と、書庫全体の名前判定前の metadata。
struct TarEntryRecord: Sendable {
    let dataOffset: UInt64
    let size: UInt64
    var sparse: TarSparseMap? = nil
}

struct TarPendingText {
    let bytes: [UInt8]
    let declaredEncoding: String.Encoding?
}

/// `ArchiveEntry.formatSpecific` と、それが metadata 予算に占める byte 数（key と値の UTF-8 の合計）。
struct TarFormatSpecific {
    /// link を除く値を決める要素のすべて。同じ key の member は一つの辞書を共有する。
    struct Key: Equatable {
        let typeFlag: UInt8
        let uid: UInt64
        let gid: UInt64
        let sparseVersion: String?
        let sparseFragmentCount: Int?
        let headerCharset: [UInt8]?
    }

    private(set) var values: [String: String]
    private(set) var byteCount: UInt64

    init(_ key: Key) {
        values = [
            "typeFlag": TarHeaderBlock.typeDescription(key.typeFlag),
            "uid": String(key.uid),
            "gid": String(key.gid)
        ]
        if let version = key.sparseVersion, let count = key.sparseFragmentCount {
            values["sparse"] = version
            values["sparseFragmentCount"] = String(count)
        }
        if let charset = key.headerCharset,
           let value = String(bytes: charset, encoding: .utf8) {
            values["hdrcharset"] = value
        }
        byteCount = values.reduce(0) { $0 + UInt64($1.key.utf8.count) + UInt64($1.value.utf8.count) }
    }

    /// entry ごとの値を加える。`key` はまだ無いもの。
    mutating func add(_ value: String, for key: String) {
        values[key] = value
        byteCount += UInt64(key.utf8.count) + UInt64(value.utf8.count)
    }
}

struct TarPendingEntry {
    let name: TarPendingText
    let link: TarPendingText?
    let kind: EntryKind
    let isIncomplete: Bool
    let size: UInt64
    let modificationDate: Date?
    let permissions: UInt16
    let formatSpecific: TarFormatSpecific
    var storedSize: UInt64? = nil
}
