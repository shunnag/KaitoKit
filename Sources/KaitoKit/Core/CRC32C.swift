private import CBzip2

/// 反転 CRC-32C（Castagnoli の多項式 0x82F63B78、初期値と最終 XOR は全 bit 1）。framed Snappy の chunk が使う。
/// CRC 命令と carry-less multiply の folding（CBzip2 の CRC32C.h）。命令が無ければ byte 単位の表。
enum CRC32C {
    private static let table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt32(i)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0x82F6_3B78 : (crc >> 1)
            }
            table[i] = crc
        }
        return table
    }()

    static func checksum(_ bytes: UnsafeBufferPointer<UInt8>) -> UInt32 {
        #if arch(arm64) || arch(x86_64)
        if CPUFeatures.hasCRC32C {
            return kk_crc32c(bytes.baseAddress, bytes.count, CPUFeatures.hasPMULL ? 1 : 0)
        }
        #endif
        var crc: UInt32 = 0xFFFF_FFFF
        let table = table
        for byte in bytes {
            crc = (crc >> 8) ^ table[Int((crc ^ UInt32(byte)) & 0xFF)]
        }
        return ~crc
    }
}
