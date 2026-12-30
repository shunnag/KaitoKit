# テスト

build・CI・fuzz の実行手順は [開発ガイド](../Documentation/development.md) にあります。
文書の対応表は [formats.md](../Documentation/formats.md)、導入と資源上限は [README](../README.md) と
[embedding.md](../Documentation/embedding.md) を参照してください。

`swift test` は二つの target を実行する。

- `KaitoKitTests`: 本体の試験。形式ごとのディレクトリ（Core・Codecs・Zip・SevenZip・RAR・LHA・Tar・StuffIt・
  Containers・SingleFile・Text・CLI・Documentation）に分け、共有の helper は `Support/`（主な型は次の節）、
  環境変数で有効にする計測は `Probes/` か、対象の試験の class に置く。
- `KaitoKitCompatTests`: `KaitoKitCompat` の API を `@testable` なしで使えることを確かめる別 module（`CompatFixtures.swift`）。

1 ファイルに 1 クラスで、クラス名とファイル名は同じ。`--filter` はクラス名で指定する。名前を変えたクラスは
本体の先頭に `// 旧名: …` を残す（過去の検証記録の `--filter` を読み替えるため）。

## 共有の helper（`Support/`）

| ファイル | 役割 |
|---|---|
| `TestEnvironment.swift` | テストが読む環境変数の一覧と、値の読み方。環境変数を直接読まず、名前をここに載せる（TestEnvironmentRegistryTests が確かめる） |
| `TestFixtures.swift` | `Tests/Fixtures` の場所（`#filePath` から求めるのはここだけ）、base64 の fixture の復元、一時 directory |
| `ExternalTools.swift`・`TestProcess.swift`・`KaitoCLI.swift` | 外部ツールの場所、子 process の実行、`kaito` の場所 |
| `DecompressorDraining.swift` | `Decompressor` と `EntryStream` を指定した大きさで最後まで読む（終わりの条件は `DrainStop`） |
| `HexBytes.swift`・`LittleEndianBytes.swift`・`Digests.swift` | 16 進の byte 列、little endian の読み書き、SHA-256 などの表記 |

形式ごとの書庫の組み立てと、凍結した参照用の復号器（`*ReferenceDecoder`・`*HEAD*`）も `Support/` に置く。

## クラス名の接尾辞

| 接尾辞 | 意味 |
|---|---|
| Hardening | 壊れた・敵対的な入力と上限。skip しない |
| Corpus | 実データの集まり。外部の corpus は環境変数か `inbox/` で渡し、無ければ skip（EncodingDetectorCorpusTests は checked-in） |
| Differential | 別の実装（7zz・xz・rar など）や別の読み方との比較 |
| PublicValueGolden | 公開 API の値を `Tests/Fixtures` の凍結した JSON と比べる |
| SPIImport | `@_spi(...) internal import` だけで（`@testable` なしで）使えることの確認 |
| Compatibility | 実ツールで作った checked-in の fixture との相互運用（RARPasswordCompatibilityTests など） |
| Probe・ScaleProbe | `Probes/` の計測。環境変数が無ければ skip |

## 外部ツール

`Support/ExternalTools.swift` が環境変数 → `PATH` → `/opt/homebrew/bin` → `/usr/local/bin` の順に探す。無ければ skip、
`KAITO_REQUIRE_<名前>=1` なら失敗にする（CI は 7zz・xz・brotli・zstd を揃えて 7ZZ・XZ・BROTLI・ZSTD を立てる。`1` のほか `true`・`yes`・`on` も有効）。
一部だけに道具を使う試験は `optionalPath()` で場所を求め、無ければその部分だけを省く（`KAITO_REQUIRE_<名前>=1` なら失敗）。

| ツール（Homebrew） | 場所の指定 |
|---|---|
| 7zz（sevenzip）・xz・brotli・zstd | `KAITO_7ZZ`・`KAITO_XZ`・`KAITO_BROTLI`・`KAITO_ZSTD`（ZstdDifferentialTests だけは `KAITO_REQUIRE_ZSTD=1` でも、無ければ skip する） |
| rar（cask rar）・lha（lhasa） | `KAITOKIT_RAR_EXECUTABLE`・`KAITOKIT_LHA_EXECUTABLE` |
| RAR 6.x（`-ma4` の書庫を作る） | RAR4PrefetchTests は `RAR4_TOOL`、RARIOTests は `KAITOKIT_RAR4_EXECUTABLE`（省略すると home の下の決まった場所。PATH は探さない） |
| lz4・lzip・unrar・cabextract | なし（PATH と既定の場所だけ）。CabLZXTests は python3 も自分で探す |

macOS 同梱の `/usr/bin/{bsdtar,gzip,bzip2,compress,ditto,zip,unzip,hdiutil,python3}` も fixture の生成と比較に使う。
`kaito` CLI は `KAITO_EXECUTABLE`、無ければ build の成果物を探す（`Support/KaitoCLI.swift`）。

## CI と toolchain

build は Xcode 27 / Swift 6.4 のみ。`build-and-test` は Xcode 27 で既定の全 suite と
Asia/Tokyo の LHA golden を実行し、framework と圧縮 payload の sanitizer smoke も同じ toolchain で検査する。
Xcode 27 job は自前の `[self-hosted, shunnag-arm64]`、fork PR だけは hosted の `xcode-27` を使う（[CI の運用](../Documentation/development.md#ci)）。
Swift 6.3.3 の `-O` による `TaskLocal<function?>` の誤コンパイル（2026-10-08 確認）のため、
Xcode 26 / Swift 6.3 での build は CI でサポートしない。

`build-for-macos-26` は Xcode 27 で arm64 / x86_64 の universal test を build し、
`KaitoKitTests.xctest`・`KaitoKitCompatTests.xctest` と `kaito`、両 arch の `otool` で調べた
非 system の依存 framework / dylib、Xcode 27 の xctest を tar で運ぶ。
同じ install name の `Testing.framework` は universal な platform copy を使い、
必要な arch のない weak dependency は同梱しない。strong dependency は両 arch を必須にする。
`macos-26-runtime` は hosted の `macos-26` / `macos-26-intel` に展開し、ビルド元の checkout path を symlink で復元して、
コンパイルせず同梱 runner と `DYLD_FRAMEWORK_PATH` / `DYLD_LIBRARY_PATH` で二つの bundle と LHA golden を実行する。
fixture、README / CHANGELOG / 検証記録、生成器は checkout から読み、作業 file は `.build` に置く。
Xcode 26 の system xctest は XCTestCore の interop symbol が不足し、Xcode 27 の test bundle を load できない。
制限 umask の子 process も現在の xctest を再利用し、SIP で消える `DYLD_*` は別名で渡して shell 内で復元する。
両実行 job は同じ必須 oracle を使い、macOS 26 の製品コードは OS Swift runtime 上で動かす。
実際の test failure、bundle ごとの実行件数0、LHA golden の二つの marker の欠如は失敗にする。
PR（同一 repo・fork）は arm64 の全 suite を実行し、Intel の 2 shard は main push・schedule・workflow_dispatch で実行する（tag push は起動しない）。
Intel の利用者は少数のため、Intel 固有の退行は merge 後の検出を許容する。
`macos-26-runtime-coverage` は matrix に含めた OS の全件実行を必須にし、PR では Intel の artifact を要求しない。
PR の検査済み tree と一致する main push でも bundle を新たに build し、Intel の 2 shard と Intel の全件 coverage 検査を実行する。

## 環境変数（CI と過去の記録が使う名前なので変えない）

KaitoKitTests が読む名前の一覧は `Support/TestEnvironment.swift` の `variables` にある。値に 1 と書いた変数は、`1` のときだけ有効になる。
計測の変数は[Probes](#probes計測)の節にまとめる。

| 変数 | 値 | 用途（無いときの扱い） |
|---|---|---|
| `KAITO_REQUIRE_LHA_GOLDEN` | 1 | TZ が Asia/Tokyo でない LHAPublicValueGoldenTests を skip でなく失敗にする（CI の Tokyo の step） |
| `KAITOKIT_LHA_CORPUS` | dir | LHAExternalCorpus・LHAMethodCorpus・LHASFX・LHAMacBinary の外部 corpus（skip） |
| `KAITOKIT_RAR4_CORPUS`・`_PPMD_SOLID_ARCHIVE`・`_FILTER_ARCHIVE` | dir・file | RAR4Reader・RAR4SFX・RAR4CorpusDifferential の外部書庫（skip） |
| `KAITOKIT_RAR15_FIXTURES` | dir | RAR15DecoderTests の RAR 1.54 実書庫と UNRAR 展開結果の比較（無ければ skip） |
| `KAITOKIT_RAR13_FIXTURES` | dir | RAR13ReaderTests の RAR 1.402 実書庫と UNRAR 展開結果の比較（無ければ skip） |
| `KAITOKIT_CAB_CORPUS`・`KAITOKIT_AR_ORACLE`・`KAITOKIT_CPIO_ORACLE`・`KAITOKIT_CPIO_DETECTION_BASELINE`・`KAITOKIT_BOOK_LHA` | dir・file | CabLZX・ArReader・CpioReader・LHAIntegration の外部 oracle（skip） |
| `STUFFITX_CORPUS`・`STUFFIT_SLICE6_CORPUS` | dir | StuffItXCorpus・StuffItXCrypto の外部 corpus（skip）。`STUFFITX_VERIFY_STREAMS=1`・`STUFFITX_INVENTORY`（.build 下の出力名）は補助 |
| `STUFFITX_JPEG_CORPUS`・`_BENCHMARK`・`_MUTATE` | 1 | StuffItXJPEGTests の外部 corpus・release の計測・敵対的入力（skip）。`_FILTER`（正規表現）・`_REPORT`（出力名）・`_SEED`・`_ROUNDS`（整数）はその設定 |
| `KAITO_RAR5_V1_ARCHIVE`・`_SHA256` | file・16 進 | RAR5CompressionVersionOneProbeTests が読む圧縮 version 1 の書庫と、先頭の entry の SHA-256（skip） |
| `KAITO_KE2_XZ_BOMB` | file | ZipParallelSafetyTests が使う、2 GiB に展開される XZ entry を持つ ZIP（skip） |
| `KAITO_7Z_IO_ARCHIVE` | file | SevenZipLZMA2IOTests が生成物の代わりに使う 7z。隣に `payload.bin` を置く（その場で生成） |
| `KAITO_ZIP_AES_FIXTURE_DIR` | dir | ZipAESKeyLookAheadTests が 2,000 entry の書庫を置いて使い回す場所（その場で生成） |
| `RAR_IO_BASELINE`・`_FIXTURES`・`_RECORD`・`_EXPECT` | 1・dir・file | RARIOTests の読み取り回数と量の比較。上限を確かめず値だけを出す・生成した書庫の置き場所・結果を書く JSON・比べる JSON |
| `STUFFITX_LARGE_WINDOWS` | 1 | StuffItXDeflateTests の 32 MiB の距離の検証（skip） |
| `KAITOKIT_WRITE_ZIP_GOLDEN[_INPUTS]`・`KAITOKIT_WRITE_TAR_GOLDEN[_INPUTS]`・`KAITOKIT_WRITE_7Z_PUBLIC_GOLDEN` | 1 | PublicValueGolden の golden と入力を書き直す（意図した変更のときだけ）。ZIP と tar の入力の SHA-256 は process で一度だけ照合し、`_INPUTS` を立てた実行では毎回照合する |
| `KAITOKIT_DUMP_ZIP_GOLDEN`・`KAITOKIT_DUMP_TAR_GOLDEN` | path | 実際の値をファイルへ書き出す（差の調査用） |
| `KAITOKIT_7Z_SCALE_CHILD`・`_RECORDING`・`KAITOKIT_DECODE_RESERVATION_PROBE_CHILD`・`KAITOKIT_NAME_COLD_START_CHILD`・`KAITOKIT_COMPAT_RESTRICTIVE_UMASK_*`・`KAITO_CHILD_DYLD_*` | — | テストが子 process へ渡す内部の値。手で設定しない |

外部ツールの場所と `KAITO_REQUIRE_*`・`KAITO_EXECUTABLE` は前節のとおり。

## fixture

- `Tests/Fixtures/<形式>/`: checked-in の入力（多くは `.b64`）。作り方は各ディレクトリの README と生成器、第三者の出自は `Tests/Fixtures/NOTICE`。
- `Scripts/fixtures/`: テストが実行時に呼ぶ生成器（make-cp932-zip.py・make-zstd.py・make-cab-lzx.py・make-stuffit-english-dictionary.py）。
- 多くの書庫は `HandZipEntry`・`HandTarEntry`・`HandLHAEntry` からその場で作る（`Support/` の *TestSupport）。
- `inbox/`（.gitignore の対象）: 配布しない外部の corpus と oracle。読むテストは無ければ skip する。

## Probes（計測）

release で `-Xswiftc -enable-testing` を付けて実行し、`KAITOKIT-PROBE`・`7Z-LAYOUT` の行を読む。変数が無ければ skip する。
値の記載が無い変数は `1`。表で「・`_DIR`」「・`_TAR_DIR`」と添えた変数は、`kaito` の新旧比較などに使う同じ入力の書庫を書き出す directory。

| 変数 | `--filter` | 測るもの |
|---|---|---|
| `KAITOKIT_ZIP_SCALE_PROBE`（500,000 entry の ZIP）・`_OPEN_ONLY` | ZipScaleProbe | open と生 record の位置を引く時間 |
| `KAITOKIT_7Z_SCALE_DIR`（dir） | SevenZipEditLayoutScaleProbeTests | 編集用の配置を記録する open |
| `KAITOKIT_TAR_SPLICE_PROBE`（manifest）・`_LARGE` | TarEditScaleProbeTests | 圧縮 tar の編集 |
| `KAITOKIT_DECODE_RESERVATION_PROBE` | DecodeReservationProbeTests | 一つの予算を分け合う並列 decoder の時間・CPU 時間・memory（下記） |
| `KAITOKIT_EXTRACTION_SCALE_PROBE`・`_TAR_DIR` | ExtractionScaleProbeTests | 展開の段階ごとの時間 |
| `KAITOKIT_SEQUENTIAL_HEADER_PROBE` | SequentialHeaderWindowReadTests | cpio・ar・ARJ の open |
| `KAITOKIT_XAR_PROBE`・`_DIR` | XarReopenSharingTests | xar の open と reopen |
| `KAITOKIT_ISO_UDF_SCALE_PROBE` | ISOUDFReopenSharingTests | ISO 9660・UDF の open と reopen |
| `KAITOKIT_DMG_SCALE_PROBE`（HFS+ の image） | DMGReopenSharingTests | DMG の open と reopen |
| `KAITOKIT_WIM_CAB_SCALE_PROBE`・`_DIR` | WIMCabReopenSharingTests | WIM・CAB の open と reopen |
| `KAITOKIT_RPM_CFB_MAC_REOPEN_PROBE` | RpmCFBMacWrapperReopenSharingTests | RPM・CFB・Mac の wrapper の open と reopen |
| `KAITOKIT_WIM_RESOURCE_PROBE`・`_DIR` | WIMParallelResourceTests | WIM の resource の復号 |
| `KAITOKIT_WIM_READERS_PROBE` | WIMParallelResourceTests | 一つの書庫を多数の reader で読む時間（下記） |
| `KAITOKIT_CAB_DECODE_PROBE`・`_DIR` | CabFolderDecoderDifferentialTests | CAB の folder の復号 |
| `KAITOKIT_APPLE_ARCHIVE_PROBE`・`_DIR` | POSIXCksumTests | cksum と Apple Archive の header の走査 |
| `KAITOKIT_BYTE_RUN_PROBE` | ByteRunDecompressorTests | 10,000 個の不連続な区間の読み取り |
| `KAITOKIT_XZ_FRAMING_PROBE` | XZLayoutRecorderReplayTests | XZ の枠の走査 |
| `KAITOKIT_STUFFIT_CODEC_PROBE`・`_DIR` | StuffItCodecReferenceDifferentialTests | StuffIt・StuffIt X の復号器 |
| `KAITOKIT_RAR3_KDF_PROBE`・`KAITOKIT_RAR20_PROBE_DIR` | RAR13CryptoRandomAccessTests | RAR3 の鍵導出・RAR 2.x の計測用の書庫の書き出し |
| `KAITOKIT_NAME_COLD_START_PROBE` | NameEncodingTraitsTableTests | 新しい process での最初の名前判定 |
| `KAITO_CRYPTO_BENCH` | CryptoPerformanceTests | StuffIt X の暗号 |
| `KAITO_RAR3_GLOBAL_BENCH` | RAR29R1Tests | RAR3 の global data の処理 |
| `KAITO_7Z_CPU_PROBE` | SevenZipParallelDecodeTests | 7z の並列復号の CPU 時間 |
| `M1B_DEFLATE64_BENCHMARK` | Deflate64DifferentialTests | Deflate64 の 64 MiB の復号 |

`KAITOKIT_DECODE_RESERVATION_PROBE` の設定（複数はコンマ区切り）:

- `_KINDS`: 形式。省略するとすべて。書庫は外部ツールで作り、道具の無い形式は省く。
- `_MODES`: `lone`（一つの reader）・`pair`（二つ同時）・`parked`（一つ目が 1 MiB で待つ間に二つ目が読む）・`partial`（予算を変える）。省略するとすべて。
- `_CAPACITIES`: `partial` の予算（MiB）。
- `_ROUNDS`: 標本の数。既定 7。0 なら memory だけを測る。

`KAITOKIT_WIM_READERS_PROBE` の設定は `_ARCHIVES`（書庫の名前）・`_READERS`（reader の数）・`_ROUNDS`（標本の数）・
`_MILLISECONDS`（標本の長さ）・`_CONSUMERS`（省略なら Dispatch、`threads` なら thread、ほかの値なら両方で読む）。

```sh
KAITOKIT_ZIP_SCALE_PROBE=<zip500k.zip> swift test -c release -Xswiftc -enable-testing --filter ZipScaleProbe
KAITOKIT_7Z_SCALE_DIR=<scale> swift test -c release -Xswiftc -enable-testing --filter SevenZipEditLayoutScaleProbeTests
KAITOKIT_TAR_SPLICE_PROBE=<manifest.json> swift test -c release -Xswiftc -enable-testing --filter TarEditScaleProbeTests
```

manifest は [tar-splice](Measurement/tar-splice/README.md) で作る。`KAITOKIT_TAR_SPLICE_PROBE_LARGE=1` は 4 GiB + 1 MiB への追記
（一時領域に 12 GiB）。記録: `Documentation/verification/2026-09-25-zip-raw-layout.md`・`2026-09-26-sevenzip-edit-layout.md`・
`2026-09-25-tar-splice-verification.md`・`2026-12-30-refactoring.md`。

## テスト以外の道具の置き場所

- `Scripts/`: CI かテストが実行するもの（build-framework.sh・fuzz/・fixtures/）。
- `Scripts/generate/`: 出力を Sources/ に commit する生成器（make-exemplars.py・stuffitx-jpeg-tables.py）。
  `StuffItXEnglishDictionary.swift` を作る make-stuffit-english-dictionary.py は、テストが `--check` で呼ぶので `Scripts/fixtures/` に置く。
- `Tests/Fixtures/<形式>/`: 一度だけ走らせる fixture の生成器（出力の隣）。
- `Tests/Measurement/`: CI では実行しない測定と検証の道具。[name-encoding](Measurement/name-encoding/README.md)・
  [stuffitx-jpeg](Measurement/stuffitx-jpeg/README.md)・[crc16](Measurement/crc16/README.md)・[tar-splice](Measurement/tar-splice/README.md)・[reader-structure](Measurement/reader-structure/README.md)。
