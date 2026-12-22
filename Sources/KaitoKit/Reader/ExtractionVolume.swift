import Darwin
import Foundation
import Synchronization

/// Capacity information for the volume containing an open file or directory.
public enum ExtractionVolume {
    /// Available bytes for an unprivileged writer at the time of the call.
    public static func availableBytes(on descriptor: Int32) throws -> UInt64 {
        var information = statvfs()
        guard fstatvfs(descriptor, &information) == 0 else { throw KaitoError.io(errno) }
        return try Checked.mul(UInt64(information.f_bavail), UInt64(information.f_frsize))
    }

    /// 直近に調べた volume の上限。mount 中は変わらないので、同じ device が同じ場所にある間は使い回す。
    private static let knownLimits = Mutex(BoundedFIFOCache<Volume, UInt64?>())

    private struct Volume: Equatable {
        let device: Int32
        let type: Int32
        let mountPoint: [UInt8]
    }

    /// Maximum size of a single file, if the mounted filesystem reports it.
    public static func maximumFileSize(on descriptor: Int32) throws -> UInt64? {
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0 else { throw KaitoError.io(errno) }
        let kind = withUnsafeBytes(of: &volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if ["msdos", "fat", "fat32"].contains(kind) { return UInt64(UInt32.max) }
        let key = Volume(device: volume.f_fsid.val.0, type: volume.f_fsid.val.1,
                         mountPoint: withUnsafeBytes(of: &volume.f_mntonname) { [UInt8]($0.prefix { $0 != 0 }) })
        if let known = knownLimits.withLock({ $0.value(for: key) }) { return known }
        let mount = withUnsafeBytes(of: &volume.f_mntonname) { bytes in
            URL(fileURLWithFileSystemRepresentation: bytes.bindMemory(to: CChar.self).baseAddress!,
                isDirectory: true, relativeTo: nil)
        }
        // 問い合わせの失敗は覚えず、次の呼出しでまた調べる。
        guard let values = try? mount.resourceValues(forKeys: [.volumeMaximumFileSizeKey]) else { return nil }
        let limit = values.volumeMaximumFileSize.flatMap { $0 > 0 ? UInt64($0) : nil }
        knownLimits.withLock { $0.insert(limit, for: key) }
        return limit
    }
}
