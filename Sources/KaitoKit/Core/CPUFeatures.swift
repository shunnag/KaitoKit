private import CBzip2

/// codec が使う CPU 機能。CBzip2 の判定を process で一度だけ評価して保持する。
/// 判定の失敗と対象外の arch は false になり、呼び出し側は portable な実装へ戻る。
enum CPUFeatures {
    /// carry-less multiply: arm64 の PMULL、x86_64 の PCLMULQDQ。
    static let hasPMULL = kk_cpu_has_pmull() != 0

    /// IEEE CRC-32 の命令: arm64 の CRC32 拡張。x86_64 の SSE4.2 は CRC-32C なので false。
    static let hasCRC32 = kk_cpu_has_crc32() != 0

    #if arch(arm64) || arch(x86_64)
    /// CRC-32C の命令: arm64 の CRC32 拡張、x86_64 の SSE4.2。
    static let hasCRC32C = kk_crc32c_supported() != 0
    #endif
}
