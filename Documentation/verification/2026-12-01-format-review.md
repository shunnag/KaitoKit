# 2026-12-01 新形式の review と修正（0.24.0）

外部の AI agent が CI の review を経ずに main へ入れた PR #98（`8940e2b..4aa6ffc`、Apple Archive・LZFSE・
Electron ASAR・SquashFS 4.0・framed Snappy・LZOP の読み取り、18 file・3,615 行）を、複数 agent の静的 review
（83 指摘、それぞれ独立の検証者が確認）にかけ、出荷するものを直し、出自を示せないものを外した記録。
修正は branch `fix/format-review-2026-12`。

## 判断

| 形式 | 判断 | 理由 |
|---|---|---|
| LZOP（`.lzo` / `.tzo`）と LZO1X 復号器 | 削除 | 復号器が参照元に GPL-2.0 の Linux kernel `lzo1x_decompress_safe` を挙げ、識別子と式も minilzo / kernel の命名をなぞっていた。[design.md §10](../design.md) の clean-room 規則に反する。書き直す場合は、削除した実装を見ていない者が公開文書から行う |
| SquashFS 4.0 | 削除（2026-12-01 の利用者の判断） | 出自の記録が無く、LZO 復号に依存し、試験は自作 image だけだった。ロジックは残していない |
| Apple Archive | 修正して出荷 | 2026-09-20 の裁定 7（libAppleArchive を §6 の許可リストに加える）を利用者が 2026-12-01 に承認 |
| LZFSE・ASAR・framed Snappy | 修正して出荷 | 修正で読んだ資料は公開仕様と MIT / BSD の資料（design.md §10）。PR #98 の作者の入力は記録が無く確かめられないため、残る不確かさは 2026-12-01 の利用者の判断で受け入れた |

削除した 2 形式は公開 enum から case ごと除いた（`ArchiveFormat.lzop` / `.squashfs` は一度も release していない）。
署名を検出しないことを `FormatDetectorTests.testWithdrawnFormatSignaturesAreUnsupported`、raw value が無いことを
`ArchiveFormatPublicValueTests` が固定する。

削除したコード（`LZOPDecompressor.swift` 481 行、`SquashFSReader.swift` 875 行と両者の試験）は、main の公開履歴
（commit `b15f773`、merge `4aa6ffc`）に残っている。どの tag・release にも含まれていない。この branch では履歴の
書き換え（main の force push）をしておらず、書き換えるかどうかは利用者の判断に委ねる。

## 直した指摘

### framed Snappy

- **copy の計算量**（指摘 25）。raw Snappy の copy が出力配列の slice を自身へ append し、copy ごとに出力全体を
  複製していた。展開後の長さで一度確保した出力へ、重ならない copy は一括、重なる copy（offset < length）は前から
  1 byte ずつ書く。64 byte の literal の後に 64 byte の copy を 1,023 個並べた 64 KiB の block を 512 回（32 MiB）
  復号すると、debug build で旧実装 0.321 s、新実装 0.0079 s（同じ test 内で旧実装の写しと比較）。
- **chunk 数の上限**（指摘 17 / 26）。stream 全体の chunk 数を `maxMetadataRecordCount`（1 件の record 集合の上限、
  既定 65,536）で数えていたため、4 GiB を超える stream や小さな chunk の連続を拒否していた。上限を外し、出力は
  entry の上限と展開予算で抑える。旧実装では 70,000 chunk の stream が `limitExceeded("Snappy chunk count")`。
- **framing の規則**。先頭は stream identifier、途中の identifier は内容を照合して読み飛ばす、0x02〜0x7F は
  `unsupportedMethod`、0x80〜0xFD と 0xFE は読み飛ばす、data chunk は展開後 65,536 byte まで、CRC は展開後の
  data に対する masked CRC-32C。圧縮 chunk の上限は仕様に無い 76,498 byte をやめ、仕様から導ける
  4 + 5 + 6 × 65,536 byte（要素はどれも 1 byte 以上を出力し、1 出力 byte あたり最も長いのは長さを 4 byte で
  書いた 1 byte の literal の 6 byte）にした。varint は
  5 byte・2^32 − 1 まで。
- **独立した oracle**（指摘 35 / 73）。snzip 1.0.5（`-t framing2`）で書いた 4 本の stream（3 chunk の text、非圧縮
  chunk の random、空、USTAR）を収録。CRC-32C は RFC 3720 の既知値（`123456789` → 0xE3069283、32 byte の 0 →
  0x8A9136AA、32 byte の 0xFF → 0x62A8AB43）と、そこから手で求めた masked 値 0xC78AB0E5 で固定。生成器は
  chunk ごとの CRC を自前の CRC-32C でも照合する。

### Electron ASAR

- **symlink の意味**（指摘 15 / 21）。@electron/asar の `link` は archive root からの相対 path
  （`src/filesystem.ts` の `path.relative(src, path.resolve(parentPath, symlink))`、Electron の `archive.cc` も root
  から辿る）。reader は値をそのまま `linkPath`（link の directory からの相対）にしていたため、root 以外の link が
  すべて別の場所を指していた。共通の先頭を除き残りの親の数だけ `..` を付けて変換する。asar 4.3.4 の
  `asar extract` が作る link と同じ値になることを fixture で確かめた（`node_modules/.bin/foo` →
  `../foo/bin/foo.js` など 4 本）。root を指す空の値は `.` / `..` の列にする（`asar extract` 自身はこの書庫の
  展開に失敗する）。絶対 path・`..`・NUL を含む値は書庫ごと `malformed`。`\` は区切りとして扱わない。
- **深い入れ子**。JSONSerialization は入れ子 1 段に約 1 KiB の stack を使い、512 KiB の thread では約 480 段で
  SIGBUS になる（`swiftc -O` の probe で 400 段は成功、480 段以上は exit 138）。旧実装は 10 万段の header を
  512 KiB の thread で開くと試験 process ごと落ちた（signal 10）。解析前に入れ子を数え、Electron が使う Chromium
  `base::JSONReader` の既定の上限 200 段で `limitExceeded` にし、directory の走査を反復にした。
- **その他**。size / offset は 0 以上の整数だけ（小数・真偽値・負数・数字でない文字列は `malformed`）。header の
  上限照合を検出から reader へ移し、`maxTotalMetadataSize` を超える header は `unsupportedFormat` でなく
  `limitExceeded`。header 自体の 64 MiB の上限は、JSONSerialization の一時的な object の木が保持 metadata の
  上限に数えられないことを理由として残した。
- **独立した oracle**（指摘 36 / 78）。@electron/asar 4.3.4（npm、MIT）の `asar pack` で書いた 2 本を収録し、
  `asar extract` の結果（file の SHA-256、link の値）を manifest に記録した。

### LZFSE

- **終端の後の入力**（指摘 31）。Apple Compression は `bvx$` の後の入力も消費済みとして END を返すため、
  「stream + stream」「stream + 任意の byte + `bvx$`」「stream + `bvx$`」を、256 KiB の入力 chunk の前後どちらでも
  1 本目だけ復号して成功扱いにしていた（6 件中 5 件が再現）。END の後で block header だけを辿って終端を求め、
  入力の終わりと照合する。block の長さは LZFSE 参照実装（BSD-3-Clause）の `lzfse_internal.h` の定義による。
  Apple の encoder が書く `bvx-` / `bvxn` / `bvx2` / `bvx$` で確認した。`bvx1` は現行の encoder が書かないため
  実物では未検証。

### Apple Archive

- **CKS**（指摘 13）。AADefs.h の `AA_HASH_FUNCTION_CRC32` は POSIX 1003.2 の cksum で、little-endian で格納される
  （`aa archive -include-field cks` の値が `/usr/bin/cksum` と一致: 20 byte の file で 1979448255 = 0x75FBFBBF、
  格納 byte `bf fb fb 75`）。旧実装は zlib の CRC-32 として照合し、正しい書庫の空でない file をすべて
  `checksumMismatch` にしていた。`POSIXCksum` で読取の終わりに照合し、空 file の CKS（0xFFFFFFFF）も照合する。
- **DAT の無い file**（指摘 14 / 79）。`AA_FLAG_ARCHIVE_DEDUPLICATE_DAT` で書くと hard link・clone・同一内容の
  cluster（HLC / CLC / SLC）の 1 件だけが DAT を持つ（AppleArchive.framework の encoder で確認）。旧実装は残りを
  0 byte の file として成功扱いにしていた。同じ cluster の DAT を共有し、共有先が無く SIZ が 0 より大きい file
  （`aa manifest`）は一覧に出して読取を `unsupportedMethod` にする。この entry は本文を出せないので大きさを nil
  にして出力の上限に数えず、SIZ は `formatSpecific["declaredSize"]` に出す。存在しない `HLK` field の処理を外した。
  GyoshukuKit が読む `hardLinkCluster` と `hasExtendedAttributes` の印は変えていない。
- **上限**（指摘 11 / 12）。header 数を `maxEntryCount + maxMetadataRecordCount` で数える（旧実装は 65,537 個目の
  header で拒否）。展開後の長さを `options.outputLimit` で `expansionLimit` とも照合する（旧実装の照合は
  `maxTotalUncompressedSize` の繰り返しで、4 MiB の XAT を持つ 1 byte の file の書庫を倍率 4 で止められなかった）。
- **検出**（指摘 18 / 37 / 38）。`AA01` / `YAA1` は header 長と最初の field key の形も確かめる（`AA01,AA02` の text を
  拒否）。並列圧縮 stream は 5 方式とも先頭 block だけを展開して header か調べ、stream 全体の索引を作らない。
  `pbzx` は KaitoKit の XZ decoder を `maxDictionarySize` で使い、`pbzz` は zlib 形式、`pbzb`（LZBitmap）は
  streaming 非対応のため 4 MiB 以下の block を一括で展開する。archive でない payload を同じ API で圧縮した stream は
  Apple Archive にしない。
- **framework の設定**（指摘 19 / 22）。block size の上限を AAByteStream.h の 128 MiB にし、超えれば
  `unsupportedMethod`、0 は `malformed`、`maxDictionarySize`（16 MiB 未満なら 16 MiB、`PbzxHeader` と同じ）を超えれば
  `limitExceeded`。`pbze` / `pbz4` / `pbzz` / `pbzb` はこれらの block size でも Apple Archive と検出して reader の
  error にし、`pbzx` は単一 stream の pbzx として扱う。展開 stream に `ReaderOptions` の復号並列数を渡し、
  `reopen(options:)` では新しい options の並列数で開き直す。並列復号の
  メモリ予算への計上は未実装（framework は block buffer を自分で確保する）。framework から呼ばれる入力 adapter の
  状態は Mutex で守る。
- **試験**（指摘 20 / 40）。`AppleArchiveHardeningTests` は `/usr/bin/aa`・`/usr/bin/cksum`・AppleArchive.framework で
  試験中に書庫を作り、CKS、重複除去、hard link と xattr、manifest、header 数、展開倍率、5 方式の検出 probe、
  archive でない payload、`..` / 絶対 path / root の外を指す symlink（Extractor が拒否）、途中で切れた書庫・
  大きすぎる header 長と blob 長・PAT の NUL・壊した圧縮 stream を確かめる。

### 公開 enum と検出の説明

- 公開 enum に残る 4 case の raw value（`aar` / `lzfse` / `asar` / `snappy`）と `allCases` の並び、CLI の `detect` 名、
  `list` の method 名、Compat の `formatName()` を固定した（指摘 41 / 82）。
- `FormatDetector` の検出順の説明、`.pbzx` / `.lzfse` の case の説明、`.lzvn` の名前表を実際の挙動に合わせた（指摘 42）。

## 直さなかった指摘

- 指摘 10（Apple Archive の復元できない field の一覧を公開する）: GyoshukuKit / KaitoFinder が既存の `.aar` の
  編集を無効にするため、KaitoKit に新しい印は加えない。
- 指摘 19 の並列復号メモリ予算への計上: framework の内部 buffer を予算に結び付ける API が無いため、並列数だけを
  渡した。

## 失敗する試験を先に書いた記録

修正前の実装に新しい試験を当てた結果（抜粋）。

| 形式 | 修正前の結果 |
|---|---|
| framed Snappy | `testStreamWithMoreChunksThanTheMetadataRecordLimitDecodes`: `Read limit exceeded: Snappy chunk count`。短い入力で先頭に identifier が無いと `truncated` |
| ASAR | 10 万段の header で試験 process が signal 10 で終了。link の値 3 本が `asar extract` と不一致、展開後の link を辿れない。絶対 path・`..` の link 7 種を受理。小数の size / offset を受理 |
| LZFSE | 終端の後の入力 6 種のうち 5 種を受理 |
| Apple Archive | CKS 付きの正しい書庫で 14 件の `checksumMismatch`。重複除去した書庫の DAT の無い file を 0 byte で返す。40 file の書庫を `maxMetadataRecordCount = 8` で拒否。manifest の file を空として返す。`AA01,AA02` の text を Apple Archive と検出。XAT が大半の書庫を展開倍率で止められない |

## fixture と道具

| fixture | 道具 | 生成 |
|---|---|---|
| `Tests/Fixtures/snappy/*.sz.b64` | snzip 1.0.5（kubo/snzip、BSD-2-Clause、Homebrew） | `generate.py`（`snzip -c -t framing2`、`snzip -d -c -t framing2` で照合） |
| `Tests/Fixtures/asar/*.asar.b64` | @electron/asar 4.3.4（MIT、npm を scratch の prefix に導入）、node 26.13.1 | `generate.py <asar の CLI>`（`asar pack`、`asar extract` で照合） |

SHA-256 と生成条件は各 directory の `manifest.json` と `Tests/Fixtures/NOTICE` に記録した。snzip と node は
試験 host（Mac mini、Homebrew）に導入し、@electron/asar は一時 directory に入れて生成後に削除した。

## 2 回目の review（2026-12-01）

修正 branch を別の review にかけ、blocker は無く、次を直した。

| 指摘 | 修正 | 修正前の結果 |
|---|---|---|
| R2-7 ASAR の入れ子の数え方が UTF-8 前提 | JSONSerialization は BOM の無い UTF-16 / UTF-32 も受け付けるため、UTF-16LE の header では入れ子を数え損ねた。NUL を含まない妥当な UTF-8 の header だけを通し、検出の 64 byte も NUL を含めば ASAR としない | 2,000 段の UTF-16LE header を 512 KiB の thread で開くと試験 process が signal 10 で終了 |
| R2-11 / R2-12 出自の記述 | design.md §10 を、元の作者の入力が確かめられないこと・修正で読んだ資料・書き直した部分・利用者の判断で受け入れた残りの不確かさ、に分けて書き直した。削除したコードが main の履歴に残ることを上に記した | — |
| R2-0 `reopened(options:)` | 新しい options の復号並列数と辞書上限で展開 stream を開き直す | — |
| R2-1 `aa manifest` の SIZ | 本文を出せない entry の SIZ を `uncompressedSize` に出さず（nil）、`maxEntrySize`・合計・展開倍率に数えない | SIZ の合計が倍率 4 を超える manifest の open が `total uncompressed size` で失敗、`maxEntrySize = 8` でも失敗 |
| R2-2 / R2-3 / R2-10 block size | block size を `maxDictionarySize` とも照合し、0 や 128 MiB 超の `pbze` / `pbz4` / `pbzz` / `pbzb` も検出して reader の error にする | 公開 API では 0 / 256 MiB の block size が `unsupportedFormat`、辞書上限を下げても 64 MiB の block を開いた |
| R2-4 cluster の保持量 | cluster は種類ごとに header の最初の 1 個だけを固定長の key で持つ | — |
| R2-5 / R2-6 cluster の選び方と空 file | SIZ と大きさの合う cluster の DAT を選ぶ。DAT も中身も無い空 file も CKS / SH2 を空の入力で照合する。一覧の印と読取の error の文を揃えた | HLC と SLC を持つ DAT の無い file が `unsupportedMethod`、CKS の壊れた空 file を成功扱い |
| R2-8 LZFSE の終端の再走査 | block header を 64 KiB の窓から読み、block ごとの読取を無くした | — |
| R2-9 Snappy の圧縮 chunk の上限 | 1 出力 byte あたり最長 6 byte として 4 + 5 + 6 × 65,536 byte に直した | — |
| R2-13 / R2-14 | DocC の概要に 4 形式、CHANGELOG に pbzx の判定の変化と `ArchiveEntry.crc32` の扱いを書いた | — |

## macOS 26 の CI で落ちた 7z 先行復号の予算の試験（2026-12-01）

PR #99 の `macOS 26 runtime (macos-26)` job で `ParallelDecodeMemoryBudgetTests.testSevenZipPrefetchedStreamOwnsBatchUntilReleased`
が 2 回とも `XCTAssertEqual failed: ("0") is not equal to ("2")` で失敗した（この branch は `SevenZipFolderPrefetcher`・
`LeafDecodePool`・この試験を変えていない）。先行復号の葉は予約を closure の capture で持っていたため、予算が戻るのは
Dispatch の worker が closure を手放した時点だった。葉が結果を渡して消費側を起こした後、worker が closure を手放す前に
消費側が stream を受け取り・読み・解放すると、解放の直後には予算がまだ 0 のままになる。main の 2 回の run では worker が
先に終わって通り、この branch の run では消費側が先に進んだ（試験の 0.58 s は失敗の記録に掛かる時間で、手元の失敗も
0.41〜0.48 s）。手元で worker の終了を 20 ms 遅らせると同じ assertion で失敗した。

葉は復号中だけ予約を持ち、結果を batch の状態へ渡したら lock の内で手放すようにした（`ReservationHold`）。
`LeafDecodePool.testingAfterWorkerJob` で worker を body の後に止める試験
`testPrefetchedBatchBudgetDoesNotWaitForTheWorkerToReleaseItsClosure` を加え、修正前の prefetcher では同じ assertion で
失敗し、修正後は通ることを確かめた。`ParallelIndependentDecompressor` は「最後の worker が終わるまで予約を持つ」設計で、
worker を止めると `testIndependentDecodersReserveUntilUnreadOutputIsReleased` も同じ形で失敗しうるが、CI では一度も
失敗していないので今回は変えていない。

## 試験結果

手元（macOS 27.3、Xcode 27）で `swift build` と次の対象を実行し、失敗 0。全 suite は試験 host で別に実行する。

```console
$ swift test --filter 'AppleArchive|Asar|Snappy|LZFSE|FormatDetector|CLISmoke|Compat|DocumentationConsistency|ArchiveFormat|SingleFile|Pbzx|CompressedNaming|ReleaseReview'
Executed 200 tests, with 0 failures (0 unexpected)   # KaitoKitTests（2 回目の review の修正後）
Executed 35 tests, with 0 failures (0 unexpected)    # KaitoKitCompatTests
```

変異試験は `Scripts/fuzz/make-compressed-seeds.sh` の新しい seed 5 個（Snappy・ASAR・LZFSE・Apple Archive の
lzfse / lzma）から `mutate.py --count 300 --require-payload-ranges` で作った変異を debug build の `kaito sha` に通し、
終了コード 1 が 259 件、0 が 41 件、crash・hang は 0 件だった（2 回目の review の修正後も同じ。ASan の smoke は CI の
`compressed-payload-mutants`）。
