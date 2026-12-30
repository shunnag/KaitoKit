import Foundation

/// テストが読む環境変数。名前はすべて `variables` に載せ、読むのはこの型だけにする
/// （TestEnvironmentRegistryTests が確かめる）。名前は CI と過去の記録が使うので変えない。
enum TestEnvironment {
    /// 名前と、設定したときの働き。無ければ、計測と外部の書庫を使うテストは skip し、設定は既定値になる。
    static let variables: [String: String] = [
        // 外部ツール
        "KAITO_EXECUTABLE": "kaito CLI の場所",
        "KAITO_7ZZ": "7zz の場所",
        "KAITO_XZ": "xz の場所",
        "KAITO_BROTLI": "brotli の場所",
        "KAITO_ZSTD": "zstd の場所",
        "KAITOKIT_RAR_EXECUTABLE": "rar の場所",
        "KAITOKIT_LHA_EXECUTABLE": "lha（lhasa）の場所",
        "RAR4_TOOL": "RAR4PrefetchTests が -ma4 の書庫を作る RAR 6.x の場所",
        "KAITOKIT_RAR4_EXECUTABLE": "RARIOTests が -ma4 の書庫を作る RAR 6.x の場所",
        "KAITO_REQUIRE_7ZZ": "7zz が無いとき skip せず失敗にする",
        "KAITO_REQUIRE_XZ": "xz が無いとき skip せず失敗にする",
        "KAITO_REQUIRE_BROTLI": "brotli が無いとき skip せず失敗にする",
        "KAITO_REQUIRE_ZSTD": "zstd が無いとき skip せず失敗にする",
        "KAITO_REQUIRE_LHA_GOLDEN": "TZ が Asia/Tokyo でない LHAPublicValueGoldenTests を skip せず失敗にする",

        // 配布しない書庫と oracle
        "KAITOKIT_LHA_CORPUS": "LHA の外部 corpus の directory",
        "KAITOKIT_BOOK_LHA": "LHAIntegrationTests が lhasa と比べる LHA 書庫",
        "KAITOKIT_RAR4_CORPUS": "RAR4 の外部 corpus の directory",
        "KAITOKIT_RAR4_PPMD_SOLID_ARCHIVE": "PPMd を使う solid な RAR4 書庫。無ければ corpus の中のもの",
        "KAITOKIT_RAR4_FILTER_ARCHIVE": "filter を使う RAR4 書庫。無ければ corpus の中のもの",
        "KAITOKIT_RAR13_FIXTURES": "RAR 1.402 の書庫と UNRAR の展開結果の directory",
        "KAITOKIT_RAR15_FIXTURES": "RAR 1.54 の書庫と UNRAR の展開結果の directory",
        "KAITO_RAR5_V1_ARCHIVE": "圧縮の版が 1 の RAR5 書庫",
        "KAITO_RAR5_V1_SHA256": "KAITO_RAR5_V1_ARCHIVE の先頭の entry の SHA-256",
        "KAITOKIT_CAB_CORPUS": "cabextract と比べる CAB の directory",
        "KAITOKIT_AR_ORACLE": "ar の外部 fixture の directory",
        "KAITOKIT_CPIO_ORACLE": "cpio の外部 fixture の directory",
        "KAITOKIT_CPIO_DETECTION_BASELINE": "cpio の復旧の有無で変わってはならない形式判定の JSON",
        "KAITO_KE2_XZ_BOMB": "2 GiB に展開される XZ entry を持つ ZIP",
        "KAITO_7Z_IO_ARCHIVE": "SevenZipLZMA2IOTests が生成物の代わりに使う 7z。隣に payload.bin を置く",
        "KAITO_ZIP_AES_FIXTURE_DIR": "ZipAESKeyLookAheadTests が使い回す 2,000 entry の書庫の directory",
        "STUFFIT_SLICE6_CORPUS": "暗号化した StuffIt X の外部 corpus の directory",
        "STUFFITX_CORPUS": "StuffIt X の外部 corpus の directory",
        "STUFFITX_VERIFY_STREAMS": "1 なら STUFFITX_CORPUS の stream も復号する",
        "STUFFITX_INVENTORY": "STUFFITX_CORPUS の一覧を書く、.build の下の file 名",
        "STUFFITX_LARGE_WINDOWS": "1 なら 32 MiB までの距離を検証する",
        "STUFFITX_JPEG_CORPUS": "1 なら inbox/ の StuffIt X JPEG の corpus を検証する",
        "STUFFITX_JPEG_FILTER": "STUFFITX_JPEG_CORPUS で調べる stream 名の正規表現",
        "STUFFITX_JPEG_REPORT": "STUFFITX_JPEG_CORPUS の結果を書く file 名の一部",
        "STUFFITX_JPEG_MUTATE": "1 なら壊した JPEG の stream を復号する",
        "STUFFITX_JPEG_SEED": "STUFFITX_JPEG_MUTATE の乱数の種",
        "STUFFITX_JPEG_ROUNDS": "STUFFITX_JPEG_MUTATE の回数",

        // RARIOTests の、版をまたぐ記録
        "RAR_IO_BASELINE": "1 なら読み出しの量と回数の上限を確かめず、値だけを出す",
        "RAR_IO_FIXTURES": "生成した書庫を置いて使い回す directory",
        "RAR_IO_RECORD": "全条件の結果を書く JSON",
        "RAR_IO_EXPECT": "全条件の結果と比べる JSON",

        // golden の書き直しと書き出し
        "KAITOKIT_WRITE_ZIP_GOLDEN": "1 なら ZIP の公開値の golden を書き直す",
        "KAITOKIT_WRITE_ZIP_GOLDEN_INPUTS": "1 なら ZIP の golden の入力を作り直す",
        "KAITOKIT_DUMP_ZIP_GOLDEN": "ZIP の公開値の golden を書き出す file",
        "KAITOKIT_WRITE_TAR_GOLDEN": "1 なら tar の公開値の golden を書き直す",
        "KAITOKIT_WRITE_TAR_GOLDEN_INPUTS": "1 なら tar の golden の入力を作り直す",
        "KAITOKIT_DUMP_TAR_GOLDEN": "tar の公開値の golden を書き出す file",
        "KAITOKIT_WRITE_7Z_PUBLIC_GOLDEN": "1 なら 7z の公開値の golden を書く",

        // 計測
        "KAITO_CRYPTO_BENCH": "1 なら StuffIt X の暗号の速さを測る",
        "KAITO_RAR3_GLOBAL_BENCH": "1 なら RAR3 の global data の処理を測る",
        "KAITO_7Z_CPU_PROBE": "1 なら 7z の並列復号の CPU 時間を測る",
        "M1B_DEFLATE64_BENCHMARK": "1 なら Deflate64 の 64 MiB の復号を測る",
        "STUFFITX_JPEG_BENCHMARK": "1 なら inbox/ の StuffIt X JPEG の復号を測る",
        "KAITOKIT_APPLE_ARCHIVE_PROBE": "1 なら cksum と Apple Archive の header の走査を測る",
        "KAITOKIT_APPLE_ARCHIVE_PROBE_DIR": "Apple Archive の計測用の書庫を書く directory",
        "KAITOKIT_BYTE_RUN_PROBE": "1 なら 10,000 個の run の読み出しを測る",
        "KAITOKIT_CAB_DECODE_PROBE": "1 なら CAB の folder の復号を測る",
        "KAITOKIT_CAB_DECODE_PROBE_DIR": "CAB の復号の計測用の書庫を書く directory",
        "KAITOKIT_DECODE_RESERVATION_PROBE": "1 なら一つの予算を分け合う並列 decoder を測る",
        "KAITOKIT_DECODE_RESERVATION_PROBE_CAPACITIES": "KAITOKIT_DECODE_RESERVATION_PROBE の partial で使う予算の MiB 数（コンマ区切り）",
        "KAITOKIT_DECODE_RESERVATION_PROBE_KINDS": "KAITOKIT_DECODE_RESERVATION_PROBE で測る形式（コンマ区切り）",
        "KAITOKIT_DECODE_RESERVATION_PROBE_MODES": "KAITOKIT_DECODE_RESERVATION_PROBE の測り方（コンマ区切り）",
        "KAITOKIT_DECODE_RESERVATION_PROBE_ROUNDS": "KAITOKIT_DECODE_RESERVATION_PROBE の標本の数",
        "KAITOKIT_DMG_SCALE_PROBE": "open と reopen を測る HFS+ の disk image",
        "KAITOKIT_EXTRACTION_SCALE_PROBE": "1 なら展開の段階ごとの時間を測る",
        "KAITOKIT_EXTRACTION_SCALE_PROBE_TAR_DIR": "展開の計測用の tar を書く directory",
        "KAITOKIT_ISO_UDF_SCALE_PROBE": "1 なら ISO と UDF の open と reopen を測る",
        "KAITOKIT_NAME_COLD_START_PROBE": "1 なら新しい process での最初の名前の判定を測る",
        "KAITOKIT_RAR3_KDF_PROBE": "1 なら RAR3 の鍵導出を測る",
        "KAITOKIT_RAR20_PROBE_DIR": "RAR 2.x の計測用の書庫を書く directory",
        "KAITOKIT_RPM_CFB_MAC_REOPEN_PROBE": "1 なら RPM・CFB・Mac の wrapper の open と reopen を測る",
        "KAITOKIT_SEQUENTIAL_HEADER_PROBE": "1 なら header を順に読む形式の open を測る",
        "KAITOKIT_STUFFIT_CODEC_PROBE": "1 なら StuffIt の復号器を測る",
        "KAITOKIT_STUFFIT_CODEC_PROBE_DIR": "StuffIt の計測用の書庫を書く directory",
        "KAITOKIT_TAR_SPLICE_PROBE": "圧縮 tar の編集を測る manifest",
        "KAITOKIT_TAR_SPLICE_PROBE_LARGE": "1 なら 4 GiB + 1 MiB の圧縮 tar への追記を測る",
        "KAITOKIT_WIM_CAB_SCALE_PROBE": "1 なら WIM と CAB の open と reopen を測る",
        "KAITOKIT_WIM_CAB_SCALE_PROBE_DIR": "WIM と CAB の計測用の書庫を書く directory",
        "KAITOKIT_WIM_READERS_PROBE": "1 なら一つの書庫を多数の reader で読む時間を測る",
        "KAITOKIT_WIM_READERS_PROBE_ARCHIVES": "KAITOKIT_WIM_READERS_PROBE で測る書庫の名前（コンマ区切り）",
        "KAITOKIT_WIM_READERS_PROBE_CONSUMERS": "KAITOKIT_WIM_READERS_PROBE の読み手。無ければ dispatch、threads なら thread、それ以外なら両方",
        "KAITOKIT_WIM_READERS_PROBE_MILLISECONDS": "KAITOKIT_WIM_READERS_PROBE の一つの標本の長さ",
        "KAITOKIT_WIM_READERS_PROBE_READERS": "KAITOKIT_WIM_READERS_PROBE の reader の数（コンマ区切り）",
        "KAITOKIT_WIM_READERS_PROBE_ROUNDS": "KAITOKIT_WIM_READERS_PROBE の標本の数",
        "KAITOKIT_WIM_RESOURCE_PROBE": "1 なら WIM の resource の復号を測る",
        "KAITOKIT_WIM_RESOURCE_PROBE_DIR": "WIM の resource の計測用の書庫を書く directory",
        "KAITOKIT_XAR_PROBE": "1 なら xar の open と reopen を測る",
        "KAITOKIT_XAR_PROBE_DIR": "xar の計測用の書庫を書く directory",
        "KAITOKIT_XZ_FRAMING_PROBE": "1 なら XZ の枠の走査を測る",
        "KAITOKIT_ZIP_SCALE_PROBE": "open と生の record の位置を引く時間を測る 500,000 entry の ZIP",
        "KAITOKIT_ZIP_SCALE_PROBE_OPEN_ONLY": "1 なら KAITOKIT_ZIP_SCALE_PROBE で lazy の open だけを測る",
        "KAITOKIT_7Z_SCALE_DIR": "編集用の配置を記録する open を測る 7z の directory",

        // テストが自分の子 process へ渡す値。手で設定しない
        "KAITOKIT_7Z_SCALE_CHILD": "KAITOKIT_7Z_SCALE_DIR の子 process が開く書庫",
        "KAITOKIT_DECODE_RESERVATION_PROBE_CHILD": "KAITOKIT_DECODE_RESERVATION_PROBE の子 process が memory を測る条件",
        "KAITOKIT_7Z_SCALE_RECORDING": "1 なら KAITOKIT_7Z_SCALE_DIR の子 process が編集用の配置を記録する",
        "KAITOKIT_NAME_COLD_START_CHILD": "KAITOKIT_NAME_COLD_START_PROBE の子 process が測る処理",
    ]

    /// 値が `1` のときだけ true。
    static func flag(_ name: String) -> Bool { value(name) == "1" }

    /// 値が `1`・`true`・`yes`・`on`（大文字と小文字は区別しない）なら true。CI の `KAITO_REQUIRE_*` が使う。
    static func lenientFlag(_ name: String) -> Bool {
        ["1", "true", "yes", "on"].contains(value(name)?.lowercased())
    }

    /// file か directory の場所。空文字列は未設定と同じに扱う。
    static func path(_ name: String) -> String? {
        value(name).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 設定された値そのもの。空文字列も値として返すので、場所に使えば空の設定は skip にならず失敗として現れる。
    static func value(_ name: String) -> String? {
        precondition(variables[name] != nil, "\(name) is not in TestEnvironment.variables")
        return current[name]
    }

    /// コマンドを探す `PATH`。
    static var searchPath: String? { current["PATH"] }

    /// この process の環境に `additions` を重ねた、子 process に渡す環境。
    static func childEnvironment(adding additions: [String: String]) -> [String: String] {
        current.merging(additions) { _, added in added }
    }

    private static var current: [String: String] { ProcessInfo.processInfo.environment }
}
