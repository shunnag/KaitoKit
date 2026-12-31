# KaitoKit 設計書(2026-09-06 初版)

採用時の導入は [README](../README.md)、完全な対応表は [formats.md](formats.md)、
展開・並列処理・上限の利用ガイドは [embedding.md](embedding.md) を参照してください。

## 1. 要件(ユーザー指示 + 現状調査から)

- 名称: KaitoKit.framework(解凍Kit)。github.com/shunnag/KaitoKit に新規リポジトリ。shunnag 配下に同名なし。無関係の小規模リポジトリが 2 件(Kaito1108/KaitoKit、KietUTE2812/KaitoKit)存在するが枠組みではない。
- XADMaster のコードは流用しない(クリーンルーム)。XADMaster 利用ソフトが**低い移行コスト**で移れる API 形状。
- macOS 26 以上（x86_64 + arm64 のユニバーサル）。0.27.0 からライブラリは iOS 26 以上にも対応する。CLI は macOS 専用。
- 安全と性能のバランス。XADMaster フォークで得た経験(MODERNIZATION.md #1〜#66、ファジング、Scripts/bench)を活かす。
- 実装言語はオープン(Rust/Go/純 Swift)。多角的に検討して決める。

### CI と toolchain（2026-10-08）

ビルドには Xcode 27 / Swift 6.4 以上を使う。macOS 26 以上の Apple Silicon / Intel でテストし、
iOS 26 向けにはライブラリ 3 製品をシミュレータ用にビルドする。
`DataByteSource` のメモリマップ領域への先読みヒントは macOS でのみ有効にする。
Swift 6.3.3 の `-O` は Optional な関数型の `TaskLocal.withValue` を誤コンパイルする。
GyoshukuKit の独立 probe で valueType metadata が nil になり、EXC_BAD_ACCESS を確認した。
CI の Xcode 26 / Swift 6.3 でのコンパイル差の検査は廃止する。
cooViewer は自身の CI で `Scripts/build-framework.sh` を Xcode 26 でも使うため、
旧 module 配置の分岐を残し、製品 source に Swift 6.4 専用の構文は加えない。

`build-and-test`、`framework`、`compressed-payload-mutants` は Xcode 27 で実行する。
これらと `build-for-macos-26` は自前の `[self-hosted, shunnag-arm64]`、fork PR だけは hosted の `xcode-27` を使う（[CI の運用](development.md#ci)）。
並行する `build-for-macos-26` も Xcode 27 で二つの test bundle と `kaito` を universal build し、
両 arch の `otool` で調べた非 system の依存 framework / dylib、Xcode 27 の xctest を tar で運ぶ。
`Testing.framework` は universal な platform copy を優先し、strong dependency は両 arch を検査する。
`macos-26-runtime` は hosted の `macos-26` / `macos-26-intel` に展開し、ビルド元の checkout path を symlink で復元して、
`#filePath` の fixture・生成器・文書の path と `.build` の CLI 配置を保つ。
Swift の build / test は行わず、同梱 runner と framework / dylib で全 suite と Asia/Tokyo の LHA golden を実行する。
Xcode 26 の system xctest は XCTestCore の interop symbol が不足し、Xcode 27 の test bundle を load できない。
製品コードは macOS 26 の OS Swift runtime 上で動かし、OS と arch の差を検査する。
必須 oracle は両実行 job でそろえ、実際の test failure と実行件数0、golden marker の欠如は失敗にする。
PR（同一 repo・fork）は arm64 の全 suite だけを検査し、Intel の 2 shard は main push・schedule・workflow_dispatch で実行する（tag push は起動しない）。
Intel の利用者は少数のため、Intel 固有の退行は merge 後に検出する運用とする。
`macos-26-runtime-coverage` はその run の matrix に含めた OS の全 class が1回ずつ実行されたことを必須にする。
PR の検査済み tree と一致する main push は PR と重複する検査だけを省き、`build-for-macos-26` と Intel の全 shard・coverage 検査は維持する。

## 2. cooViewer が実際に使っている XADMaster の面(移行の最小面)

- 生成: `XADArchive(file:)`, `XADArchive(data:)`(mmap した Data を渡す)。クラス既定 `defaultZipLazyLocalHeaders` / `setDefaultZipLazyLocalHeaders(_:)`(cooViewer 設定「ZIP 書庫をより速く開く」)。
- 列挙: `numberOfEntries()`, `name(ofEntry:)`(文字コード自動判定込みの表示名), `entryIsDirectory(_:)`, `entryHasSize(_:)`, `uncompressedSize(ofEntry:)`(64bit), `entryIsEncrypted(_:)`, `isEncrypted()`.
- 展開: `contents(ofEntry:)` → Data(フォーク API `remainingFileContentsWithSizeHint` で事前確保)。
- 暗号: `setPassword(_:)`。
- 並列: `solidGroup(ofEntry:)`(フォーク追加 #59)で solid グループ判定 → perEntry / byGroup / serial の展開粒度。
- XADArchiveDelegate は未使用(文字コード・パスワード・進捗のコールバックは自前)。
- 使い方の特徴: actor で直列化、展開プール(独立に再オープンした複数 archive)、ネスト書庫(zip 内 zip/PDF/EPUB)を Data から開く、zip 爆弾対策で 64bit サイズを事前に見る、ローカル固定ボリュームのみ mmap。

一般の XADMaster 利用者が使う面(移行ガイドの対象): `XADArchive` の上記 + `extractEntry:to:`、`attributesOfEntry:`(日付・POSIX 権限・フラグ)、`entryIsLink/entryIsResourceFork`、`nameEncoding`、`XADArchiveDelegate`(`archiveNeedsPassword:`、`archive:nameEncodingForData:guess:confidence:`、進捗)、`XADSimpleUnarchiver`、下層 `XADArchiveParser`/`CSHandle`。

## 3. XADMaster フォークの経験から引き継ぐ設計ルール

安全(#1〜#48、ファジング):
- 攻撃者制御の長さ・カウント・シフト量・オフセットは**読んだ場所で**上限と符号を検証する(VLA なし、`Int` の符号付き演算に頼らない、`<<` の前に範囲確認、64bit で計算してから 32bit へ落とさない)。
- ハフマン/ラン長テーブルの充填は必ずテーブル長で打ち切る。
- ループの前進保証(RAR29 LZ 記号、RAR5 ブロック、XZ ブロック、CFBF FAT、ISO CE 連鎖)。
  RAR29 は table / match 境界のみの検査では、履歴が無い symbol 258 が no-op となる経路を
  捕捉できない。そのため記号ループの各 iteration で `bits.overrun` を検査し、入力を
  使い切った malformed archive を `.truncated` で終了させる。
- 宣言サイズ由来の確保は上限つきにし、符号化(圧縮)ヘッダが宣言する復号サイズを信用しない(実バイトの裏付けがあるカウントだけを厳密に扱う)。
- `ReadLimits.maxTotalUncompressedSize` (既定 64 GiB) は reader が公開する全 entry の宣言サイズを
  open 時に合算し、サイズ不明 entry は実際に生成した最大 byte 数を entry ごとに一度だけ加算する。
  decoder へ渡す read buffer は残り合算枠までに縮め、ちょうど上限に達したときだけ内部 1 byte
  probe で正常終端か超過かを確定する。超過が判明した reader の合算枠は以後 terminal とする。
  `reopen()` は独立した合算枠を持つ。この上限が無い場合、構造上は非重複でも既定の他上限内で
  およそ 10 TiB の総出力を宣言できる。
- `ReadLimits.maxMetadataRecordCount` は書庫全体の累積値ではなく、1 つの metadata record set の
  上限である。LHA は member ごとの extension chain、RAR5 は header ごとの extra area に
  個別に適用し、書庫全体は `maxEntryCount` / `maxTotalMetadataSize` で制限する。
- ZIP の local header から payload 終端までの範囲は entry 間で重複させない。eager local-header
  検証では open 時に全範囲を拒否する。lazy 検証でも、要求 entry までを local offset 順に prefix
  検証するため、alias された同一 start と、前の entry の payload が次の local start を越える形を
  読み順にかかわらず最初の該当 read で拒否する。
- folder / solid decoder の辞書、確率表、PPMd arena は完了検証後に解放する。再読は immutable な
  factory から decoder を再構築する。単一 substream folder の coordinator は reader に保持せず、
  multi-substream folder は完了までは各 coordinator が decoder を一つ保持し得るため、部分読みした
  複数 folder の合計状態には別の aggregate cap を設けていない。
- 検出: ASan/UBSan+ミュータント(`Scripts/fuzz/mutate.py` 方式)、実書庫 SHA-256 相互検証(libFuzzer は Apple toolchain の Swift で使えない)。

性能(#10〜#11、#51〜#66、Scripts/bench):
- CRC32 は system zlib `crc32()`(M4 Max ~47 GB/s)。自前テーブルや 3 ストリーム HW 実装は不要。
- AES は CommonCrypto/CryptoKit、派生鍵はプロセス内キャッシュ(7z 暗号化 645→21 ms)。
- 展開結果は宣言サイズで**事前確保した不変バッファ**へ直接(Swift 側の NSMutableData→Data 橋渡しコピーを消す)。
- I/O バッファは大きく(通常 256 KB、既知長 stored の直接読みは 4 MB)。ビットリーダは 64bit リザーバ(RAR5 が記号ごとにオフセット照会)。
- LZSS 窓コピーは非ラップ時 memcpy の高速経路。
- ZIP は中央ディレクトリを一括メモリで解析、ローカルヘッダは初回展開まで遅延(2000 件 open 11〜14 ms)。
- LZMA2 solid の後方シークはチャンク索引で再デコードを局所化。
- solid グループ id を公開し、利用側が並列粒度を決められるようにする(非 solid 7z 5.2 倍、ブロック solid 5.3 倍)。
- 計測の作法: 交互実行ペア、同一ハーネス、SHA 相互検証、マイクロベンチは実データ。

文字コード(#49、#64、bench sjis2000):
- 厳密に有効な UTF-8 なら判定器を通さず UTF-8(短い日本語名の誤判定回避)。
- CP932(Shift_JIS)・EUC-JP・UTF-8 の判定を本体で持つ(UniversalDetector 相当)。未宣言の legacy 名を書庫全体で集約し、構造検査と必要な場合だけ一度の Foundation `NSString.stringEncoding(for:encodingOptions:)` で共通 encoding を選ぶ。その encoding で変換できない名前だけ単名判定へ戻し、実コーパスで比較する。
- 名前ごとの日本語 plausibility 採点は先頭 256 scalar に制限し、同じ byte 列の両義名は一度だけ
  decode / 採点して全 occurrence の頻度を投票へ反映する。format 固有の batch 上限を渡さない ZIP / public
  API 経路では、Foundation 判定へ渡す archive sample を頻度を保った順序非依存の代表最大 512 件・
  256 KiB とする。中央 directory 全体の byte 数に比例する
  構造走査を除き、一つの長大名や大量の重複名が高価な名前処理を無制限に反復させない。
- 表示名とは別に生バイト列を保持し、判定を後から差し替えられるようにする(XADString 相当)。

ZIP 互換境界:
- EOCD 後 1 MiB までの bounded trailing data、marker の無い ZIP64 EOCD、local extra の 1〜3 byte zero padding、
  central extra の解析不能な末尾、範囲外日時、bit 11 付きの invalid UTF-8 名は、unzip / 7zz /
  XADMaster と同程度に entry 単位で縮退して読む。サイズ、offset、record envelope、ZIP64 値のような
  構造 field と、local extra の nonzero junk は引き続き厳密に検証する。
- trailing data 内の EOCD-shaped sequence は、中央 directory まで整合する候補だけを採用する。候補の
  試行は 8,192 件、読取時の再試行による ZIP64 探索・中央 directory parse と、上限／未対応エラー後の
  整合性検査の累積 work は `2 * maxMetadataSize` に制限する。初回候補の通常解析だけを課金免除とし、
  通常の `ReadLimits` で制限する。整合性検査は初回も課金し、予算内に確認できなければ元の policy
  エラーで停止する。予算は二つの探索窓と包含候補の再試行で共有し、兄弟巻探索は初回から課金する。

streaming 検証契約:
- CRC / HMAC と decoder 終端は `EntryStream` の最後の `read` で確定するため、それ以前の chunk は全
  entry の検証が未完了である。`ArchiveReader.read(_:)` / `EntryStream.readAll()` / `extract` / compat /
  CLI は最後まで drain し、検証成功後だけ
  完成結果を返す。WinZip AE 仕様が示す検証順序とは異なる、bounded-memory streaming の明示的な
  trade-off とする。
- RAR5 の filter 済み出力は呼出側の buffer 長に依存せず、filter の途中で `read(into:)` が
  戻っても次回に再開する。再開状態 `emitted == filter.start + filterEmitCount` を正常経路とし、
  4,096 / 100,000 / 65,537 byte の buffer と solid random access で同一出力を検証する。
- archive に permissions が無い場合、または `preserveMetadata == false` の場合、新規 file は
  `0666 & ~umask`、明示・暗黙 directory は `0777 & ~umask` を使う。
- 呼出側が所有する展開 root / 中間 directory に owner access が足りない場合は、固定済み descriptor
  に限って処理中だけ owner `0700` を加え、成功・失敗のどちらでも元の mode を復元する。これは
  `umask 0777` で新規作成された mode `000` directory と、先に復元済みの restrictive directory を
  後続 entry が通過できるようにするための明示的な抽出契約である。

## 3.1 ソースの配置(2026-09-28)

`Sources/KaitoKit/` は責務ごとの directory に分け、file 名は中の主な型の名前に合わせる。SwiftPM は配置を見ない。

| directory | 規則 |
|---|---|
| `Core/` | 形式を知らない基盤。`ByteSource` とその view、`Checked` 算術、`ReadLimits`、`KaitoError`、bit reader、固定幅 field(`ByteFields`)、日時(`Timestamps`)、metadata 予算、path の分割、ASCII 数字、CRC・XXH・Blake2・CommonCrypto の境界、AES-CBC の random access 復号(`AESCBCRandomAccess`)、C library wrapper の入力補充(`ChunkedSourceInput`)、cancel 確認の間隔、header の窓(`HeaderWindowByteSource`、3.3)、並列復号の実行枠と予算(`LeafDecodePool`・`ParallelDecodeMemoryBudget`、「並列 decoder の予約と葉の実行枠」)、16 進表記(`HexEncoding`)、少数の値を覚える `BoundedFIFOCache`、CPU 命令の判定(`CPUFeatures`) |
| `Model/` | 公開の値型と `@_spi` の snapshot(`ArchiveEntry`、`ArchiveFormat`、`RawEntryRecord`、`ZipRawRecordLayout`、`TarEditingSnapshot`、`SevenZipEditingSnapshot`、`LHARawLayout`) |
| `Reader/` | façade と巻の組み立て。`ArchiveReader`(entry 操作と再オープン)、`FormatReaderFactory`(検出・reader 生成・圧縮 container staging)、`OpenedArchiveInput`(byte・名前ヒント・実巻 identity)、`EntryStream`、`Extractor` と dirfd API、`ReaderOptions`、巻 set、`TarSplice/`(圧縮 tar の splice 検証) |
| `Text/` | 名前の文字コード判定。`EncodingDetector`、`JapaneseNameEncodingResolver`、`NameEncodingScorer` とその extension file `NameEncodingScorer+LetterRules` / `NameEncodingScorer+NameOrthography`。`PathComponentSplitter` は ZIP と 7z の名前を component に分ける。`LanguageExemplars.swift` は `Scripts/generate/` が生成する表 |
| `Formats/<形式>/` | container の reader。`Reader` / `Structures` / `Parser` / `Publisher` / `Coordinator` / `Crypto` の語を形式をまたいで同じ意味で使う。`FormatDetector` は順序、`<形式>SignatureScanner` は署名走査。`MacEnvelope/`(MacBinary・AppleSingle・BinHex の封筒)、`AppleDouble/`、`HFSPlus/`、`Cab/` の `CabFrameWalker`(CFDATA 列の読み取り)と `CabFrameCodec`(方式ごとの展開)もここ。`RAR/RARSolidCoordinator` は RAR4・RAR5 共通の generic な solid coordinator、`RAR/RAR4SolidDecoding` は RAR4 の unpack version ごとの solid decoder を同じ手順で扱う型、`SingleFile/CompressedNaming` は圧縮単一 file の接尾辞の表 |
| `Codecs/<方式>/` | `Decompressor` に適合する復号器と、その bit reader・表。hot path。命名・comment・定数以外は触らない(2026-09-29: C library の wrapper は chunk ごとの入力補充を `Core/ChunkedSourceInput` に任せる。復号 loop は不変)。`LZWindowCopy.swift` は LHA・RAR が共有する窓コピー、`OkumuraLZSSSeeds.swift` は LArc・LZHUF・StuffIt LZAH が共有する初期化値、`ByteRunDecompressor` は ISO 9660・UDF・HFS+・CFB の不連続な byte 範囲をつなぐ読み取り、`SevenZipFilters/` は 7z 専用の filter、`PPMd/VariantH/`（PPMd7 = var.H、7z・RAR の range decoder を含む）と `PPMd/VariantI/` は二つの PPMd 変種 |
| `KaitoKitCompat/` | XADMaster 形の façade `KaitoArchive` と、複写器・hard link 展開の型 |
| `kaito/` | CLI。`Commands/` に command ごとの file、`ArgumentCursor` が引数を読む |

`Codecs/` は `Formats/` の型に依存しない。`Formats/` は `Core/`・`Codecs/`・`Text/` を使う。`Reader/` だけが形式をまたいで
分岐する。試験は `Tests/README.md` に配置と環境変数をまとめ、共有の helper は `Tests/KaitoKitTests/Support/`、
環境変数で有効にする計測は `Probes/`、計測の道具は `Tests/Measurement/` に置く。

### 3.2 解析・公開・再オープンの境界（2026-09-30）

LHA と tar も RAR の Parser / Publisher と同じ役割に合わせる。
`LHAHeaderParser` は header level 0–3・拡張・payload 境界を検証し、`LHAEntryPublisher` は
書庫全体の名前判定後に公開値を作る。pending を一件ずつ解放し、匿名 member の物理位置と公開 index は別々に保つ。
`TarParser` は pax / GNU / sparse と本文境界を読み、`TarEntryPublisher` が名前・link・metadata 上限と
過去の hard link 参照を検証する。編集 snapshot の header 復元は `TarEditingLayoutRestorer` が担当する。
`TarReader` は保持済みの record から stream を開く。

`reopen()` は entries・record・layout の不変値を共有し、再解析しない。対象は ZIP、7z、tar、LHA、ARJ、RAR4、RAR5、CAB、CHM、
WIM、xar、cpio、ar、ISO 9660、UDF、ASAR、Apple Archive、RPM、CFB、MacBinary / AppleSingle / BinHex、中身が HFS+ の DMG。
StuffIt、StuffIt X、RAR 1.3、単一 file の圧縮、中身が ISO 9660 / UDF の DMG は source から開き直す。
復号の途中の状態と stream は共有しない。共有する形式ごとの違いは次のとおり。

- 圧縮された Apple Archive を除き、`reopen()` は source を読まない。最初の open の後に source が切り詰められたり読めなくなったりした
  場合、エラーは `reopen()` ではなく、その範囲を読んだ時に出る。既定の `.persistent` は file の大きさや更新時刻を照合しないので、
  内容だけの書き換えは、構造や checksum の検査に掛からなければ検出されない。`.bounded` は、手放した handle を開き直す時に
  これらを照合し、違えば `io(ESTALE)` にする。
- RPM の payload と BinHex の fork は、開いた時に展開・復号した byte 列を共有する。開いた後に source が変わっても読み直さない。
- DMG は chunk の cache を空から始める。WIM は開き直しで渡した `decodeThreads` を使う。
- 圧縮された Apple Archive は復号 stream を開き直し、長さが違えば
  `malformed("Apple Archive stream length changed on reopen")` にする。

`FormatReaderFactory` は初回 open の形式選択と staging だけを担当する。`ArchiveReader` が独立して持つ
password・出力合算枠・展開先の inode 記録は共有しない。圧縮 tar / cpio の展開済み source は
`stagedContainerSource` として再利用し、編集 snapshot は外側の元 archive と内側の image の区別を維持する。
URL で開いた名前ヒント・実巻 URL・固定した親 directory は `OpenedArchiveInput` で一緒に渡し、
`.001` の名前処理・RAR の巻探索・SFX の rebase と raw 配置 SPI の条件は変更しない。

同じ安全な相対 path の照合を tar と RAR5 が `ArchivePath.normalizedExtractionPath` で使う。
LHA の DOS drive / root を取り除く表示名の規則とは別物なので統合しない。
LHA level 0 / 1 の DOS 日時も parse 単位の `DOSTimestampDecoder` を使い、不正な値は従来どおり nil にする。
復号 hot loop・定数表・公開 API は変更しない。検証と計測は
[reader 責務整理の記録](verification/2026-09-30-reader-responsibilities.md) にまとめる。

### 3.3 header の窓（2026-12-30）

書庫の中に散らばる header を順に読む parser は、`HeaderWindowByteSource` を通して source を読む。窓に入っている header には
新しい読み出しを発行しない。LHA、ARJ、RAR4、RAR5、cpio、ar、CAB の file 表（CFFILE）と、入力の遅延が `.high` の tar が使う。
窓は open の間だけ持ち、entry の本文は通さない。

- 遅延が `.high` でない時は 16 KiB 固定。CAB は遅延に依らずこの大きさ。
- 遅延が `.high` の時、最初の窓は source が 1 MiB 以下なら全体、それより大きければ 16 KiB（tar は 4 KiB）。以後は直近 4 個の
  header の間隔の中央値（tar は 8 個を見た後の最大値）が 64 KiB 以下（RAR4 は 256 KiB 以下）の時だけ、
  間隔の 64 倍を 256 KiB〜1 MiB に収めた大きさに広げる。
- RAR4 以外は、base への一回の要求を `maxMetadataSize` 以下に抑える（tar の下限は 4 KiB）。投機的な窓もこの大きさを超えない。

窓は parser が求めていない byte も読むので、その失敗は報告しない。読めた分が求めを覆えばそれを窓にし、覆わなければ求められた byte
だけを読み直して、その結果かエラーを返す。失敗した範囲の終わりまでは先読みをせず、同じ範囲を header ごとに読み直さない。
取消しはそのまま伝える。parser 自身が大きく求める読み取り（RAR5 の 16 KiB、tar の 4 KiB、ARJ の先頭の探索）の失敗は、そのまま失敗になる。

本文が 16 KiB より大きい member では、header だけを読むより多くの byte を読む。隣の header が窓に入らない書庫では、読み出しの回数が
減らないまま一回が大きくなり、遅くなる場合がある。計測は[読み取りと復号の見直しの記録](verification/2026-12-30-refactoring.md)に置く。

## 4. 性能の目標値(Scripts/bench results-2026-08-27、M4 Max、XADMaster final)

| ケース | XADMaster |
|---|---|
| open zip 2000 件(ASCII / SJIS) | 11.8 / 14.3 ms |
| extract book-deflate.cbz(200 件 1.2 GB) | 682 ms |
| extract book-stored.cbz | 26.5 ms |
| extract book-rar4 / rar5 (JPEG 200 件) | 34 / 36 ms |
| extract book-tiff-rar4 / rar5 | 351 / 352 ms |
| extract book-tiff.7z(LZMA2) | 423 ms |
| extract book-solid.7z | 7.3 s |
| extract book-enc.7z | 21 ms |

目標: 同一コーパスで XADMaster final の 1.3 倍以内(open と deflate/stored は同等)、SHA-256 一致。

## 5. 形式の優先順位(cooViewer と日本語コミック用途)

1. ZIP/CBZ(stored, shrink, reduce, implode, deflate, bzip2, deflate64, LZMA, ZipCrypto, WinZip AES, ZIP64, CP932 名)
2. RAR/CBR(RAR 2.9/3.x, RAR 5.x, solid, 分割、暗号化)
3. 7z/CB7(LZMA, LZMA2, PPMd, BCJ/BCJ2, Delta, Swap2/Swap4, Deflate, BZip2, AES-256, solid/ブロック)
4. LHA/LZH(lh0, lh4〜lh7, lh1, lz4/lz5/lzs, ヘッダ level 0/1/2, SJIS 名, 0x46 コードページ)
5. tar 系(ustar/pax/GNU)+ gz/bz2/xz/zstd(xz の LZMA2 だけの chain は自前の LZMA2 decoder、filter 付き chain は Compression framework)
6. ISO 9660（PVD / Joliet / Rock Ridge、multi-extent、stored）
7. 後段候補: CAB(Quantum), StuffIt/SIT(要検討), ARJ, ACE

## 6. 実装方式の比較(調査 2026-09-06)

事実(実機で確認):
- Swift toolchain(Xcode 26.6 / Swift 6.3.3、Xcode-beta 6.4): `import zlib`(1.2.12、crc32 あり)と `import Compression` は Swift から直接使える。bzip2 は SDK に bzlib.h と libbz2.tbd があるが modulemap がないので systemLibrary ターゲットで包む。
- Apple Compression の COMPRESSION_LZMA は **xz コンテナのみ**復号(.lzma / raw LZMA2 は 0 バイト)。zstd・deflate64・raw LZMA なし。
- libarchive 3.7.4 は macOS 26 に同梱で SDK に .tbd はあるがヘッダなし(App Store 審査で private 扱いの報告)。rar/7z の暗号化復号は非対応(既知)。
- `swiftc -target x86_64-apple-macos26` でクロスビルドし Rosetta 実行可。`swift build --arch arm64 --arch x86_64` でユニバーサル化できる。
- `-sanitize=fuzzer` は Apple toolchain の Swift で非対応(libFuzzer なし)。ASan は使える → ミュータント駆動(`Scripts/fuzz/mutate.py` 方式)+ ASan/UBSan、実書庫 SHA 相互検証で代替。
- Rust/Go toolchain は未導入(導入は要ユーザー確認)。

| 案 | 内容 | 長所 | 短所 |
|---|---|---|---|
| (a) 純 Swift + システムライブラリ | 構造解析・LZMA/LZMA2・PPMd・RAR3/RAR5・LZH・Deflate64 を Swift で実装。deflate=zlib、bzip2=libbz2、xz=Compression、AES/SHA/PBKDF2=CommonCrypto/CryptoKit | 単一ツールチェーン、SwiftPM でそのまま配布(Washi と同じ運用)、ユニバーサル化が容易、メモリ安全(境界検査・型)、ライセンスが単純(MIT、クリーンルーム)、XADMaster 利用者(Swift/ObjC)に自然 | 復号器を書く量が多い(LZMA、PPMd、RAR、LZH)、Swift のビット単位処理は C より遅くなり得る(unsafe を局所化して対処)、Swift の算術トラップは DoS になるので検証済み演算の規律が要る |
| (b) Rust コア + Swift API | zip/sevenz-rust2/delharc/lzma-rs/ruzstd 等 + cbindgen/UniFFI | メモリ安全と C 並みの速度、既存クレートで zip/7z/lha/tar/xz/zstd を即カバー | **RAR は完全実装が C++ unrar(UnRAR ライセンス、非 OSI)しかなく、純 Rust の unrar-rs は成熟度未検証**、Rust 導入と 2 言語保守、FFI 境界でのストリーム/シーク/進捗/キャンセル設計、xcframework 配布、Codex/開発者の Swift 中心の体制と合わない |
| (c) システム libarchive | dlopen/tbd リンク | 実装ゼロで多形式 | ヘッダ未提供・App Store 審査リスク、rar/7z の暗号化非対応、ランダムアクセスとエントリ生バイト名の扱いが弱い、Apple のビルド構成不明 |
| (d) 既存 C ライブラリ同梱 | LZMA SDK(公開ドメイン)、unrar(UnRAR ライセンス)、lhasa(ISC)、libdeflate(MIT) | 成熟・高速 | XADMaster と同じ C の危険性(今回の 48 件の教訓)、ライセンス混在、"新しい安全な設計" という目的に反する |

2026-12-01 の利用者の判断（[形式候補の調査](verification/2026-09-20-format-candidates.md) の裁定 7）: Apple Archive（AAR / YAA）に限り、
閉じた C ライブラリである libAppleArchive（AppleArchive.framework）による header の解釈と並列圧縮 stream の展開を
システムライブラリとして使ってよい。framework に渡す前の上限照合と、field の意味づけ（DAT の共有、CKS の照合）は
KaitoKit 側で行う。

判断: **(a) 純 Swift + システムライブラリ**を採用し、コーデック層を差し替え可能な設計にする(将来、性能上どうしても必要なコーデックだけ Rust/C を差し込める)。RAR はクリーンルームとし、RAR5 は RARLab technote、RAR4 は bitplane/rar-research の非公式ノートと libarchive `archive_read_support_format_rar.c` の挙動だけを形式固有の参照資料にする。RAR3 standard filter は E8 / E8E9 / Itanium / Delta / RGB / Audio、RAR5 filter は Delta / E8 / E8E9 / ARM をネイティブ実装し、custom VM は実行しない。

## 7. API 設計方針

3 層:
1. `KaitoKit`(モダン API、Swift 6・Sendable): `ArchiveReader`(URL / Data / ByteSource から open、形式自動判定、書庫単位の `nameEncoding`)、`ArchiveEntry`(index、生バイト名+判定済み表示名、パス成分、サイズ(64bit)、圧縮サイズ、種別(file/dir/link/resource fork)、暗号化、日付、POSIX/DOS 属性、solidGroup、format 固有情報)、`read(entry) -> Data`(既知なら宣言サイズで事前確保、サイズ不明なら上限内で段階的に拡張)、`stream(entry)`(逐次読み)、`extract(entry, to:)`、`PasswordProvider`(同期/非同期)、`Progress`/キャンセル、`EncodingPolicy`(自動判定・固定・候補提示)。インスタンスは非スレッド安全(XADMaster と同じ契約)、`reopen()` で同じ ByteSource を共有した並列用の複製を安価に作る。
2. `KaitoKitCompat`(XADMaster 互換 API): 実体は `KaitoArchive` で、`public typealias XADArchive = KaitoArchive` を提供し `XADArchive` と同じ Swift シグネチャ(`init?(file:)`, `init?(data:)`, `numberOfEntries()`, `name(ofEntry:)`, `contents(ofEntry:)`, `uncompressedSize(ofEntry:)`, `entryIsDirectory(_:)`, `entryHasSize(_:)`, `entryIsEncrypted(_:)`, `isEncrypted()`, `setPassword(_:)`, `solidGroup(ofEntry:)`, `extractEntry(_:to:)`, `attributesOfEntry(_:)`, `XADArchiveDelegate` 相当のプロトコル)。`import XADMaster` → `import KaitoKitCompat` で主要用途はそのまま動くことを目標にする(ObjC 公開を加える場合は `@objc(KKArchive)` のように `KK` 接頭辞で XADMaster と衝突させない)。
3. 内部: `ByteSource`(file/mmap/Data、256 KB バッファ)、`BitReader`(64bit リザーバ、LE/BE)、`Checked` 演算、`Codec` プロトコル(ストリーム復号、window、フィルタ)、`FormatParser` レジストリ(シグネチャ判定)。

## 8. 検証・計測

- 差分テスト: 同一書庫を KaitoKit と format ごとの black-box executable で展開し SHA-256 を比較する。RAR は RAR 7.23 `rar p -inul`、7z は 7zz、LHA / tar は lhasa / bsdtar を使う。XADMaster は既存性能基準だけに用い、source は参照しない。
- 7zz / xz oracle は環境変数 (`KAITO_7ZZ` / `KAITO_XZ`) を最優先し、次に `PATH`、最後に既知の
  Homebrew path から解決する。CI の差分 job は必要 tool を導入し、`KAITO_REQUIRE_7ZZ=1` /
  `KAITO_REQUIRE_XZ=1` の必須 oracle mode では skip を failure にする。
- RAR / LHA の外部 corpus は `KAITOKIT_RAR4_CORPUS` / `KAITOKIT_LHA_CORPUS`、個別の RAR4
  archive は `KAITOKIT_RAR4_PPMD_SOLID_ARCHIVE` / `KAITOKIT_RAR4_FILTER_ARCHIVE` で指定する。
  oracle executable は `KAITOKIT_RAR_EXECUTABLE` / `KAITOKIT_LHA_EXECUTABLE` を優先し、ホスト固有の
  scratch path をテストの前提にしない。
- フィクスチャ生成: 7zz、RAR 7.23 の RAR5、RAR 3.00 の RAR4/PPMd-H、lha(作成には LHa for UNIX が必要、lhasa は展開のみ)、bsdtar、zip(Info-ZIP)+ makesjiszip.py。生成済み binary は review 可能な base64 として固定する。RAR5 LZ seed はプロジェクト所有の決定的 payload bytes から RAR 7.23 で生成する。`Tests/Fixtures/rar4` の libarchive 由来フィクスチャは BSD-2-Clause、`Tests/Fixtures/lha` の小さな lh4 / lh6 / lh7 フィクスチャは ISC で、出自とライセンスは `Tests/Fixtures/NOTICE` に記録する。
- 堅牢性: ASan/UBSan ビルド + ミュータント(`Scripts/fuzz/mutate.py`)+ malformed / unusual archive、巨大宣言サイズ・循環参照の回帰テスト。`make-compressed-seeds.sh` は ZIP の
  Deflate / Deflate64 / BZip2 / LZMA / AES、7z の LZMA2 / PPMd / BCJ2 / AES に加え、RAR4 LZ / PPMd-H、
  RAR5 LZ、LHA lh4 / lh6 / lh7 の compressed seed を用意する。ZIP / 7z / RAR4 / RAR5 / LHA の
  locator が認識した packed-data region を payload-aware mutant が直接変更し、
  `--require-payload-ranges` で未認識 seed を受け入れない。過去の whole-container 変異の実行数は、
  この packed-payload 対応の実行数とは扱わない。
- 性能: Scripts/bench の方法論(交互実行、同一ハーネス、SHA 相互検証)を kaito CLI に移植し、XADMaster final と比較。目標は原則 1.3 倍以内、RAR decoder は指定基準の 1.5 倍以内。

## 9. マイルストーン(beads 子 issue)

- M0 リポジトリ・パッケージ骨格・コア基盤(ByteSource/BitReader/Checked/Entry/文字コード判定/エラー/CLI/テスト基盤/CI/ベンチ・ファズ台)
- M1 ZIP(中央ディレクトリ駆動、ZIP64、遅延ローカルヘッダ、stored/deflate/deflate64/bzip2/LZMA、ZipCrypto/WinZip AES、CP932 名、拡張フィールド)
- M2 LZMA/LZMA2 + 7z(全コーダ、BCJ/BCJ2/Delta、AES-256、solid、group id、辞書リセット索引)
- M3 RAR4 + RAR5(実装範囲と意図的な非対応は §11)
- M4 LHA(lh0/lh1/lh4〜7/lhx/lz4/lz5/lzs、ヘッダ 0/1/2/3、SJIS、0x46、bounded SFX)
- M5 tar/gz/bz2/xz、形式判定の網羅、KaitoKitCompat 完成、移行ガイド
- M6 cooViewer で ArchiveSource を KaitoKit に差し替える PoC(設定フラグ)、差分/ベンチ報告

## 10. 出自(プロベナンス)と参照の規則

CAB Quantum の `QuantumDecoder.swift` は exav の MIT 版
[`qtm.rs`](https://github.com/sylvinus/exav/blob/66d44c17306cc1da66a9c292e6fdc94d17baca0a/crates/exav-unpack/src/formats/cab_parse/qtm.rs)
の Swift 移植。モジュール冒頭は機能仕様からの実装、cabextract は出力照合に使用したと記す。
元の機能仕様の名称・著者・本文は示されていない。
同じ版の [NOTICE §1f](https://github.com/sylvinus/exav/blob/66d44c17306cc1da66a9c292e6fdc94d17baca0a/NOTICE) が `cab_parse/` 全体に記した
rust-cab の著作権表示と [exav の MIT 許諾](https://github.com/sylvinus/exav/blob/66d44c17306cc1da66a9c292e6fdc94d17baca0a/LICENSE) をルートの `NOTICE` に収録した。

**StuffIt 対応の出自一覧（2026-09-13、bd `cooViewer-gu28`）。** StuffIt の実装入力は
利用者所有の形式再構築レポート（`inbox/stuffit/`、SHA256SUMS）の**散文と形式定数**を基本とする。
slice 7 の JPEG だけは、利用者が明示的に許可した独立実装 `stuffitx_jpeg*.py` 6 ファイルを
関数単位で Swift へ移植した。第三者実装のソースは参照していない。各章が依拠する元資料は次のとおりで、
KaitoKit のどの部分に効くかを併記する。

| 元資料 | 性質 | レポートの章 | KaitoKit での帰結 |
|---|---|---|---|
| Unicode CLDR の 19 言語の主・補助文字集合（2026-09-14 取得） | Unicode License v3 | — | `Scripts/generate/make-exemplars.py` で `LanguageExemplars.swift` の閉区間表と二分探索を生成。ライセンス全文はルートの `NOTICE`。判定器で使用。言語ごとの閉区間を一度取得し、二分探索から所属ビットマスクを作る。BMP・1 byte 表は不変キャッシュ、非BMPは名前内で候補間共有し、単名は言語別の和の最大、書庫は全sampleで同じ言語の和の最大を使う。ほぼ全文字を含むko/thのmainだけを識別証拠とせず、区分類・公知の短い頻出リスト・文字体系の規則を併用する |
| XADMaster（MacPaw 本家と shunnag fork） | LGPL 2.1 | Ch.1–11（容器・classic / SITX codec・wrapper・前処理） | 散文からの実装。形式定数 3 表（`method13.json`、`arsenic-randomization.json`、`classic-key-substitution.json`）は XADMaster から転記した数値で、`THIRD_PARTY_DATA.md` に転記元を記録。`StuffItTables.swift` / `StuffItCrypto.swift` に埋め込み |
| XADMaster 内蔵の English 辞書（原資産は Aladdin） | LGPL 経由の展開物 | Ch.10 | 利用者決定（2026-09-13）により `StuffItXEnglishDictionary.swift` に圧縮して組み込み。`Tests/Fixtures/NOTICE` に出自 |
| StuffIt Deluxe 16.0.5 の `sitx` プラグイン（Smith Micro） | proprietary。レポートは静的解析と隔離呼び出しによる**測定値**のみを含み、コード・逆アセンブルは含まない | Ch.13（暗号 KDF）、Ch.37（Deflate window 10–25）、Ch.38（x86 の tail 規則）、Ch.42（Iron の native 固定上限）、Ch.25–34（JPEG、数値表）、Ch.47–55 | Deflate window、x86、Iron の native profile（slice 3–4）。SITX 暗号（slice 6）と JPEG（slice 7）はこの経路 |
| stuffit-go（ObsoleteMadness） | LGPL 2.1 | Ch.12（classic method 6） | `StuffItMethod6.swift` は散文から実装。`samples/*.sit` は black-box オラクル入力にのみ使用し、fixture に収録しない |
| 利用者の独立 Python JPEG 実装 | Python 標準ライブラリのみ。利用者の明示許可による移植元 | Ch.25–34、`tools/stuffitx_jpeg*.py` 6 本 | `StuffItXJPEG{Envelope,Models,Baseline,Mode1,Tables,Decoder}.swift`。数値表は vendor バイナリの測定値で、vendor コードの転記ではない |
| The Unarchiver wiki、Russotto の Arsenic 解説、vendor FAQ | 公開 Web 資料 | 照合・訂正のための引用 | 直接の入力なし |
| RFC 1740、MacBinary I/II/III、RFC 1951、NIST SP 800-38A、RFC 1321 | 公開仕様 | Ch.6、Ch.7 §5、Ch.13 | wrapper、Deflate の基準、CFB、MD5 圧縮関数（slice 6） |
| ssokolow/stuffit-test-files | CC0 | Ch.3・11 の fixture 検証 | `Tests/Fixtures/stuffit/` の 26 本と差分コーパス |
| Apple CommonCrypto / CryptoKit | システム framework | — | SIT5 の MD5、slice 6 の AES / DES / Blowfish ブロック暗号化 |

> **StuffIt provenance map (2026-09-13, bd cooViewer-gu28).** StuffIt support is implemented solely
> from the user-owned format reconstruction under inbox/stuffit. Slice 7 also ports the six
> independently written Python JPEG modules with the user’s explicit authorization; no third-party
> implementation source was consulted. The reconstruction itself draws on XADMaster (LGPL 2.1:
> chapters 1–11, plus three constant tables and the English dictionary asset, both transcribed with
> recorded provenance), on measurements of the proprietary StuffIt Deluxe 16.0.5 `sitx` plug-in
> (chapters 13, 37, 38, 42, 25–34 and 47–55; measured values only, no code or disassembly), on
> StuffIt-Go (LGPL 2.1: chapter 12 prose only; its samples are oracle inputs and are not bundled),
> on public specifications (RFC 1740, MacBinary, RFC 1951, NIST SP 800-38A, RFC 1321), on the CC0
> ssokolow test corpus, and on Apple's CommonCrypto / CryptoKit for standard primitives.
>
> 2026-09-29 の利用者の決定: StuffIt の code は LHA 系の code に依存してよい。`StuffItLZAH` は LArc -lz5- の窓の seed と
> LZHUF の位置符号長を `Codecs/OkumuraLZSSSeeds.swift`(Okumura の公開解説由来、上の LHA の出所と同じ)から取る。
> 適応木と復号 loop は引き続き別実装。

StuffIt slice 7（2026-09-13、bd `cooViewer-gu28.7`）の実装入力は指定 Python 6 本と
Ch.25–34 のみで、16 ファイルの SHA256SUMS を照合した。数値表の出自は vendor バイナリからの
測定値（支給 `research/THIRD_PARTY_DATA.md` を出自記録として指定、今回は開いていない）。
`StuffItXJPEGTables.swift` は許可された Python の整数表と `SCALE` の十進定数を同順で生成する。
vendor バイナリ・逆アセンブル、他の JPEG 再圧縮・JPEG 実装ソース、Web は参照していない。
固定値生成器は許可 Python を呼び、試験用 range encoder はその区間更新式の逆演算だけを使う。
[関数対応・照合・制約](verification/2026-09-13-stuffit-slice7.md) と `Tests/Fixtures/NOTICE` に詳細を記録した。

StuffIt slice 6（2026-09-13、bd `cooViewer-gu28.6`）は Ch.13 全体、Ch.03 の順序付き
algorithm record、Ch.02 の Windows self-extracting wrapper 節、支給 RFC 1321 を参照した。
4 入力の SHA256SUMS は一致。`MD5Transform.swift` は RFC 1321 の圧縮関数を自前で実装し、
snapshot の byte count・buffer 継続は Ch.13 の数式から `StuffItXCrypto.swift` に実装した。
AES / DES / Blowfish は CommonCrypto の `CCCrypt`（ECB、padding なし）の一 block 暗号化のみ。
CFB は自前、RC4 は既存 `StuffItRC4` を使い、CommonCrypto の利用方法は既存 RAR / 7z を参照した。
CommonCrypto の Blowfish 最小鍵長は 8 のため、5〜7 バイトは周期を保って 2 回並べる。
KDF・verifier・鍵スライスは元の長さで計算する。password bytes は Ch.13 に記載された
Mac SDK 境界の結論に従い UTF-8 とし、正規化も NUL 終端処理もしない。
外部実装ソース・リンク先・Web・vendor binary は開いていない。
詳細な入力ハッシュ、受理 profile と照合結果は [slice 6 検証記録](verification/2026-09-13-stuffit-slice6.md) に記載する。

StuffIt X slice 4（2026-09-13、bd `cooViewer-gu28.4`）は指定の Ch.09 / Ch.08 / Ch.42 /
Ch.10 / Ch.38、Ch.07 §2、stuffitx-vectors.json と English 語リストを実装入力とした。
これら 8 ファイルの SHA256SUMS を照合した。既存 KaitoKit の slice 3 の range decoder と coordinator を共有する。
外部実装のソース、資料のリンク先、Web、既存 PPMd のアルゴリズムは参照していない。
Iron の native 用 fixture writer も指定の数式から独立に作成し、production に declared decoder は設けない。

English 辞書の出自は「XADMaster 内蔵の StuffItXEnglishDictionary.c を展開した語リスト
(`research/THIRD_PARTY_DATA.md`)。利用者が 2026-09-13 に組み込みを決定」。
100,366 語、881,863 バイト、SHA-256 は
`6095ebdbadd794ac50fe5b53b12a744b5833e046658777ee37dcb6da82512a31`。
`Scripts/fixtures/make-stuffit-english-dictionary.py` が Python 標準 zlib の raw Deflate で圧縮し、
`StuffItXEnglishDictionary.swift` に単一の base64 文字列リテラルを生成する。
KaitoKit の DeflateDecompressor で初回だけ展開し、SHA-256 の照合後に `[Substring]` を作る。
`static let` が成功・失敗を保持し、SwiftPM resource bundle は使用しない。
語列から再生成する XCTest は inbox の有無に依存しない。fixture と辞書の出自は NOTICE にも記載する。

元の 22 vector は変更せず保存する。旧 Iron 4 本の宣言頻度上限と旧 x86 2 本の末尾期待値は
採用する native profile と異なるため、別の native 期待値・fixture で区別して検証する。
[検証記録](verification/2026-09-13-stuffit-slice4.md) に根拠と全コマンドの結果を残す。

StuffIt X slice 3（2026-09-13、bd `cooViewer-gu28.3`）は、指定された Ch.03 全体、
Ch.07 §1〜7、Ch.37、Ch.11 の限界、および二つの検証 JSON だけを入力とした。
6 入力の SHA256SUMS を照合した。外部 StuffIt 実装のソース、リンク先、Web は参照していない。
既存 KaitoKit の ByteSource・CRC32・StuffItRC4・SevenZipFolderCoordinator の契約を共有する。
Deflate は新規 canonical lookup table を含む独立実装で、既存 DeflateDecompressor と
その Huffman helper は呼んでいない。range decoder と Darkhorse の重みは固定長ポインタ、
Cyanide は block ごとに N×6 の予算を検査する。新規コメントは日本語で記載した。
追加 fixture は既存と同じ CC0 コーパスから 10 本、各元ファイル 40 KiB 以下。
元データを base64 と SHA-256 で固定し、research vector は該当 10 本だけを転記した。
支給 archive-verification の期待値を runtime の名前や復元内容の代用品には使わない。
[検証記録](verification/2026-09-13-stuffit-slice3.md) に仕様と実コーパスの不整合を記す。

StuffIt slice 2（2026-09-13、bd `cooViewer-gu28.2`）は、指定の Ch.04（method 5/8/14）・
Ch.12（method 6）・Ch.02「Password verification and RC4」・Ch.05・
Ch.06「Finding MKey and SitC」と指定 vector / 検証 JSON を用いた。
`classic-key-substitution.json` の 8 × 64 個の数値を `StuffItCrypto.swift` に同順で転記した。
`research/THIRD_PARTY_DATA.md` による出自は MacPaw/XADMaster の
`137728c1d7e1ae8cd45234c4a8e5e540051bb6db` における `XADStuffItDESHandle.m` の
置換・順列表である。数値の出自を独立作成とは主張しない。同資料は原ファイルの
Copyright (c) 2017-present, MacPaw Inc. と LGPL 2.1 以降を記載している。
実装ソースや Web は参照せず、MD5 は CryptoKit、RC4 と改変 DES は指定散文から実装した。
入力 9 ファイルの SHA256SUMS と転記表を照合した。仕様と実コーパスの差は
[slice 2 検証記録](verification/2026-09-13-stuffit-slice2.md) に記す。

StuffIt slice 1（2026-09-13、bd `cooViewer-gu28.1`）は、`inbox/stuffit/` の形式再構築
レポート Ch.00・01・02・04（method 0/1/2/3/13/15）・06・11 と指定された表・検証値だけを
入力にした。使用 11 ファイルを `SHA256SUMS` と照合した。`method13.json` と
`arsenic-randomization.json` は形式定数であり、`research/THIRD_PARTY_DATA.md` は
XADMaster から転記した数値である旨を記録している。独自に作成した数値表とは主張しない。
XADMaster / The Unarchiver / stuffit-go / libxad / macutils 等の実装ソースは一切開かず、
検索・参照していない。Web も使っていない。XADMaster は `xadsha` 黒箱オラクルの
支給済み出力だけを用いた。利用者は 2026-09-13 に他実装解析を許可したが、
この実装は散文からの clean-room に留めた。fixture は CC0 コーパスだけを収録し、
stuffit-go の標本は外部オラクル入力に限定した。曖昧点と有限な検証の範囲は
[検証記録](verification/2026-09-13-stuffit-slice1.md) に示す。

> StuffIt slice 1 uses only the supplied prose, format constants and verification data under
> inbox/stuffit, checked against SHA256SUMS. method13.json and arsenic-randomization.json contain
> wire-format constants transcribed from XADMaster, as recorded in THIRD_PARTY_DATA.md; they are
> not claimed as independently authored numerical data. No XADMaster, The Unarchiver, stuffit-go,
> libxad, macutils or other StuffIt implementation source was opened, searched or consulted.
> No web access was used. XADMaster was used only through supplied xadsha black-box oracle output.
> Although the user authorized analysis of other implementations on 2026-09-13, this implementation
> remained a clean-room reconstruction from prose. Only CC0 corpus fixtures are included;
> stuffit-go archives remain external oracle inputs.


Zstandard（2026-09-12、bd `cooViewer-c1vj.3`）はローカルの
`inbox/zstd/rfc8878.txt`（RFC 8878）と `inbox/zstd/xxhash_spec.md` の XXH64 algorithm
description、および既存 KaitoKit の reader / codec / fixture 生成構造だけを実装入力とした。
同梱 SHA256SUMS と両資料の一致を確認した。Web は使用していない。
facebook/zstd、7-Zip / p7zip、libarchive、XADMaster、The Unarchiver、zstd-rs、zstandard、
その他の移植・教育用実装・ブログ解説コードは開かず、検索・参照していない。
zstd CLI 1.5.7 と 7zz は fixture の black-box writer / 展開 oracle としてのみ実行した。
FSE の定義済み分布は RFC §3.1.1.3.2.2 の数値で、他実装の table を転記していない。

> Zstandard uses only the supplied RFC 8878, the XXH64 algorithm description in xxhash_spec.md,
> and existing KaitoKit code. Both supplied document hashes were verified. No web pages, reference
> implementation, ports, third-party decoder sources or tutorial code were consulted.
> zstd 1.5.7 and 7zz were used exclusively as black-box fixture tools and extraction oracles.

ZIP method 98（`cooViewer-th30`、2026-09-11）の実装入力は、利用者提供の
Dmitry Shkarin **PPMd var.I rev.1（2002-04-28）** 原典 `inbox/ppmdi1/` と
同梱 `APPNOTE-5.10-method98.txt`（PKWARE APPNOTE §5.10）だけである。
原典の取得元は [ppmdi1.rar](http://www.compression.ru/ds/ppmdi1.rar)、取得物の SHA-256 は
`5a559300c26949fc5dd015983bfe680fd9a32c2b4afb85320dc9b38f90f8c5d6`。
`SHA256SUMS` の全 7 件を照合した。`Model.cpp` の SHA-256 は
`6548d0be2c4b88f07a75f774f2990ffcbb45e72ed091b3a14389cc76bb4cee9e`。
ヘッダの **“Written and distributed to public domain by Dmitry Shkarin”** 宣言を確認した。
carryless range coder は同梱 `Coder.hpp` にある Dmitry Subbotin の公開ドメイン実装に基づく。
32-bit pointer を UInt32 offset に置換し、12-byte context / unit、6-byte state、
free-list の Stamp と順序、復元判断に使う GetUsedMemory を保つ。
既存 KaitoKit の PPMd7 / RARPPMdRangeDecoder は安全な offset と入力処理の設計例としてのみ使用し、
PPMd7 側のファイルは変更していない。この作業で Web を閲覧せず、7-Zip / p7zip、
XADMaster、The Unarchiver、libarchive、pyppmd、その他の実装 source は開いていない。
method 98 の検証に使う 7zz は project-owned payload の **black-box writer としてのみ**使用した。

> The ZIP method 98 port uses only the supplied Shkarin var.I revision 1 public-domain reference
> and APPNOTE §5.10. The source archive and Model.cpp hashes are recorded above, and all seven
> supplied checksums matched. Subbotin's carryless coder comes from the same distribution.
> Existing KaitoKit code supplied arena and streaming design patterns; PPMd7 files are unchanged.
> No Web browsing or 7-Zip/p7zip, XADMaster, The Unarchiver, libarchive, pyppmd or other implementation
> source was consulted. For method 98 verification, 7zz was used only as a black-box writer.

RPM reader の形式入力は、利用者が rpmbuild 6.1.0 の project-owned package から
実測して提供した lead / header / index / payload の byte 表と固定 fixture、
および利用者による payload magic 優先の訂正仕様である。
許可資料は Linux Standard Base「Package File Format」、rpm(8)、rpm.org の prose、
RFC 1950/1951/1952。この作業では外部資料の追加取得も他の実装 source の閲覧も行っていない。
rpm の C source、libarchive、7-Zip/p7zip、XADMaster、The Unarchiver、dpkg の
source は開かず、参照・引用していない。当時の検証では fixture の再生成も行っていない。
signature header だけを 8-byte 境界へ進め、main header の直後から EOF までを payload とする。
既存 SingleFileMaterializer / codec / CpioReader を再利用し、対応 cpio の entry を直接公開する。
container identity は `.rpm` を保持し、cpio metadata に RPM metadata を非破壊で追加する。
codec は payload の magic を優先し、判別できない場合だけ PAYLOADCOMPRESSOR を hint にする。
tag 欠落は無圧縮の証拠とせず、古い gzip package も実体から判定する。
宣言値は rpmPayloadCompressor に残し、magic の判定が異なるときだけ
rpmPayloadCompressorDetected（無圧縮は `none`）を併記する。
未対応 compressor / payload format / cpio magic は生 payload の単一 entry に戻すが、
復号失敗・認識済み cpio の構造破損・resource limit は fallback で隠さない。
検証値と提供された位置例との差は [RPM 検証記録](verification/2026-09-09-rpm.md)。

ar reader の形式入力は macOS / FreeBSD ar(5)、System V ABI、SDK の ar.h /
mach-o/ranlib.h、Solaris ar.h(3HEAD)、GNU binutils の ar manual、deb(5) と、
macOS ar(1) / ranlib(1) / libtool(1)、Debian Policy 等の公開仕様・prose に基づく
利用者提供 PLAN.md の byte 表・説明だけである。ORACLE.md は受け入れ実測値にのみ使用した。
XADMaster、The Unarchiver、libarchive、GNU binutils（bfd / ar.c を含む）、LLVM、
ELF Tool Chain の実装 source は開かず、引用・参照していない。
macOS ar / clang / tar は小型 project-owned fixture の black-box writer としてのみ実行した。
利用者の訂正指示に従い、BSD 拡張名を解決してから symbol table を通常 entry として公開する。
`/` / `/SYM64/` も名前を保持して公開し、名前解決に消費される `//` だけを隠す。
SysV 表の内部 slash は保持する。
thin archive は外部ファイルを読まず unsupportedMethod("thin ar archive") とする。
名前の `..` / 絶対パスは一覧に保存し、既存 Extractor が展開時に拒否する。NUL は名前解決時に拒否。
文字列表の宣言範囲が EOF を超える場合は recovery でも拒否する。一方、範囲内の表の最終名に
終端が無い場合は PLAN §5 row 18 に従って表の末尾までを名前として受理する。
検証値と再実行手順は [ar 検証記録](verification/2026-09-09-ar.md)。


cpio reader の形式入力は POSIX / IEEE Std 1003.1（SUSv2 pax cpio interchange format）、
cpio(5)、GNU cpio manual、Heirloom cpio(1)、Linux initramfs buffer format、HP-UX cpio(4)
に基づく利用者提供の PLAN.md の公開仕様 byte 表・prose。ORACLE.md は受け入れ値だけに使用する。
XADMaster、The Unarchiver、libarchive、GNU cpio、bsdcpio、7-Zip/p7zip の source は
開かず、引用・参照していない。pax / GNU cpio executable は小型 fixture の black-box writer
としてのみ実行した。hard link の補正案は利用者指示を優先し、宣言サイズと実体をそのまま返す。
crc は通常 file の完全な非空データだけを単純加算で検証し、不一致は malformed。
HP-UX variant は対応 envelope と同じ解釈で、device number は復元しない。
検証結果は [cpio 検証記録](verification/2026-09-09-cpio.md)。

ISO reader の形式入力は ECMA-119、Joliet 仕様、IEEE P1281（SUSP 1.10）、IEEE P1282
（Rock Ridge）、Apple Technote FL 36 に基づく利用者提供の clean-room byte 表・実装仕様書。
`Formats/ISO/` の 4 source と `ISOImageBuilder.swift` はこの公開仕様の表から新規作成した。
ORACLE.md は black-box 実測による受け入れ値と木の選択判断にのみ使用する。
XADMaster、The Unarchiver、libarchive、libcdio、cdrtools/mkisofs、genisoimage、7-Zip/p7zip、
bsdtar、xorriso/libisofs、Linux isofs の実装 source は開かず、参照・引用していない。
`hdiutil` / `xorriso` は project-owned payload の black-box writer としてのみ実行した。
木は NM ありの Rock Ridge > Joliet > PVD。Joliet 優先で symlink が失われる差を避ける。
CE 8 回、階層 64、section 64、directory 65,536 の上限と ancestor extent 集合で前進を保証し、
ReadLimits は metadata の両候補走査にも共通適用する。record の sector 跨ぎは malformed とする。
検出では既存 ZIP 復旧 / SFX が CD001 を含む場合も既存形式を優先する。
検証値・再実行手順は [ISO 検証記録](verification/2026-09-09-iso9660.md)。

追補(2026-09-09): 名前の妥当性検査は UTF-8 の byte 走査で行う。`/` は単一 ASCII byte で
UTF-8 の継続 byte に 0x2F は現れないため、Foundation の Unicode 照合(`String.contains`)を
使う必要がない。NFC 正規化も非 ASCII byte を含む名前だけに限る(全 ASCII では恒等変換)。
5,110 項目の open profile で前者が 8.8%、後者が 3.2% を占めていた。
[新規 6 形式の検証記録](verification/2026-09-09-new-format-performance.md) §5 / §9.2。


xar reader の形式入力は xar の公開形式説明と xar(1) man page、RFC 1950 / 1951、
LZMA SDK `lzma-specification.txt`、XZ file-format spec、および本セッションで
`/usr/bin/xar --dump-header` / `--dump-toc` と自作 fixture から実測した byte 表である。
xar project の C source、libarchive、7-Zip/p7zip、XADMaster、The Unarchiver の
実装 source は開かず、参照・引用していない。
macOS の `/usr/bin/xar` 1.8dev と `pkgbuild` は project-owned payload の black-box
writer としてのみ実行し、lzma / xz / subdoc など macOS xar が書けない形は
公開仕様から自作 writer で組み立て、XADMaster を展開オラクルとして検証した。

実測で確定した点: TOC は zlib 生 stream(RFC 1950)、heap は圧縮 TOC の直後、
`<offset>` は heap 先頭からの相対、`<size>` が展開後・`<length>` が heap 上のバイト数、
TOC checksum は**圧縮後**の TOC bytes に対する digest、
`application/x-gzip` の実体は gzip container ではなく zlib 生 stream。

entry の並びは TOC の文書順(親 directory が子より先の pre-order)で、XADMaster と一致する。
順序込みの総合 digest は下記 (2) の書庫を除き全 fixture で一致した。
なお `xar --dump-toc` は保存されている XML をそのまま出さず、兄弟を逆順に再生成して
表示する。並びの検証には TOC を自前で inflate した生 bytes を使うこと。

XADMaster との意図的な差異は 2 点で、いずれも検証記録に測定値を残す。
(1) `<name enctype="base64">` を復号する(XADMaster は base64 のまま出す)。
中身の digest は一致するので、この差は名前だけに現れる。
(2) `<subdoc>` 内の `<file>` を entry にしない。XADMaster はこれを実在 member として
公開するため、細工した subdoc で heap の任意範囲を読ませる偽 member を注入できる。
KaitoKit は subdoc の subtree を丸ごと読み飛ばす。
加えて TOC checksum を開封時に検証する。heap 先頭の digest だけを壊した書庫を
XADMaster はそのまま開くが、KaitoKit は malformed で拒否する。

TOC XML は Foundation の `XMLParser` を使わず、必要な部分集合だけの自作 pull parser で
読む。libxml2 の DTD / 外部実体の攻撃面を持ち込まず、`ReadLimits` と `Checked` の
規律を TOC 解析にも通すためである。`<!DOCTYPE` と定義済み 5 実体・数値参照以外の
実体参照は malformed とする。

調査補助として kaitai_struct_formats の `archive/xar.ksy`(宣言的な binary format 記述)を
参照した。archiver の実装 source ではないが、その doc-ref は xar の実装ファイル行番号を
引用しているため境界的な資料として開示する。ここから得た header layout と
checksum algorithm の解釈は、いずれも `--dump-header` の実測と自作 fixture で
独立に再導出しており、実装は実測値だけに基づく。
encoding style と checksum style は大小文字を区別せず照合する(同一文書内で `sha1` と
`SHA1` が混在する実例がある)。`--rfc6713` が書く `application/zlib` は
`application/x-gzip` と同じ zlib payload なので同じ codec で受理する。
`application/x-lzma` と宣言されていても payload が xz magic で始まる場合は xz として読む
(LZMA_Alone の properties byte は 225 未満なので `0xFD` と衝突しない)。

xar は hard link の実体を参照より後ろに置くため、`Extractor` と compat 層にあった
「target は自分より前の index」という前提を外した。安全性は index の前後ではなく、
`trustedTargets` にこの reader が同じ root へ展開した inode があることで担保する。
1 entry 単位の `ArchiveReader.extract` を呼ぶ側は `ArchiveReader.extractionOrder()` の順に渡す。
この順は、実体が後ろにある hard link を、resource fork と directory 以外の entry の後に置く。`linkPath` と `hardLinkTargetIndex` は同じ entry を指す。
検証値・再実行手順は [xar 検証記録](verification/2026-09-09-xar.md)。

追補(2026-09-09): `mtime` の解析は二段構えにした。`yyyy-MM-ddTHH:mm:ss`(+ 任意の `Z`)の
定型かつ年が 1583 以上のときだけ桁を直接読み、UTC の proleptic Gregorian で秒を算術計算する。
1583 年以降は Foundation の `.gregorian`(1582-10-15 を境とする混合暦)と一致するため、
算術で厳密に同じ Date になる。1582 年以前・5 桁の年・形の違う文字列は、従来どおりの
非 lenient `DateFormatter` と `string(from:)` 往復検査へ落とす(遅延生成)。
5,110 項目の書庫では open の 68% が `NSDateFormatter` 経由の ICU 日付シンボル再読み込みで、
これが 3.55 倍の短縮になった。受理範囲の同等性は 23,724 通りの差分 test で固定している。
[新規 6 形式の検証記録](verification/2026-09-09-new-format-performance.md) §4 / §9.1。


RPM reader の形式入力は Linux Standard Base「Package File Format」、rpm(8)、
rpm.org の prose 文書、RFC 1950/1951/1952 と、本セッションで `rpmbuild` 6.1.0 が
生成した package から実測した byte 表である。rpm / libarchive / 7-Zip / XADMaster /
The Unarchiver / dpkg の実装 source は開かず、参照・引用していない。
`rpmbuild` は project-owned spec からの black-box writer としてのみ実行した。

実測で確定した点: lead は 96 byte で magic `ED AB EE DB`、header は
`8E AD E8 01` + nindex + hsize、**signature header の後だけ** 8 byte 境界へ padding し
main header の後には padding が無い、index entry は tag 番号順で offset 順ではない
(region entry 62/63 の data は store の末尾近くを指す)。

payload は `.tar.gz` と同じ方針で**中の cpio entry を直接公開する**。XADMaster は
payload の圧縮済みブロブを 1 entry 返すだけなので、この形式では総合 digest の直接比較が
できない。検証は「payload を取り出して XADMaster に渡した結果との比較」と
「blob fallback の byte 一致」の 2 系統に分け、さらに RPM ヘッダ自身の
`RPMTAG_FILEDIGESTS` を第 3 の参照値として使った。

codec は宣言 tag ではなく **payload 先頭の magic** で決める。`RPMTAG_PAYLOADCOMPRESSOR`
が導入される前の古い package は tag を持たず、その既定は gzip だからである
(tag 不在を無圧縮と決め打つと古い package を読めない)。宣言値は
`rpmPayloadCompressor` に保存し、実体と食い違うときだけ
`rpmPayloadCompressorDetected` を併記する。payload の復号に失敗した場合は
blob へ fallback せず開封時に失敗させる。壊れたデータを黙って別の形で見せない。

rpm 6 の簡略 cpio(`07070X`)は当初 blob で公開したが、2026-09-22 より下記の file list 復元で中へ降りる。
zstd payload は 2026-09-12 より cpio へ降りる (`cooViewer-c1vj.3`)。
以前の比較では XADMaster は中へ降りられず、しかも無圧縮 payload を
`.cpio.gz`、zstd payload を拡張子なしと誤って命名する。
検証値・再実行手順は [RPM 検証記録](verification/2026-09-09-rpm.md)。

追補(2026-09-22): stripped cpio の形式入力は、ruling 1 で許可された rpm.org manual の prose
（GPL-2.0-or-later）と、rpm 6.1.0 の `rpmbuild` / `rpm` / `rpm2cpio` の黒箱出力である。
`inbox/rpm/` のコピーは `SHA256SUMS` と照合済み。参照した資料の SHA-256 は次のとおり。

| 資料 | SHA-256 |
| --- | --- |
| `format_v4.md` | `4ed5c3fc49f6174095d3f6a89eebf4de64bea9f800c6d9e78cba2380db514d25` |
| `format_v6.md` | `1116a9d64b63abe2a48c540be9fdd8e3c57f5095d42f312f1d62cf506e28d430` |
| `large_files.md` | `7b13b84390cee0b92432911fc66129d85ff167ae72db691efba67e7f486d5d55` |
| `tags.md` | `52dcecb1d36d5a485dc4617d40d5d80b0a3b19d8ba3fab129ea6191675879b9a` |
| `format_header.md` | `70f10216b1bc7039e015f2d4a8642db349f6a5515ddfe46b07b24e5a8066a645` |
| `rpm-payloadflags.7` | `d77fdb59f0b40a40f86a29ad364e521fed9bb45befd72d09ab3c8b162216a711` |
| `COPYING` | `741781a756ecbe7cadd57ce9df2e4f9f8209cfe5f6f8488a035367d3a47382da` |

prose の範囲は rpm ≥ 4.12 の 4 GB 超 file、v6 の常用、8 桁 index と header tags、unsigned BE 配列、
UTF-8、LONGFILESIZES、RPMFORMAT(5114)、互換 lead major=4 である。利用者の黒箱計測 1〜6 は、
自作の同一 spec を v6 zstd / v6 gzip / v4 gzip にして再確認した。(1) `07070X` + 8 桁 hex + NUL 2 byte、
本文の 4-byte padding、(2) 通常 file の header size / symlink の target 本文 / directory の 0-byte member、
hard link の非 ghost 最大 file index だけが本文を持つこと、(3) ghost index の欠落、
(4) 最後の classic newc `TRAILER!!!`、(5) `rpm2cpio` の 0-byte placeholder と `rpm -qp --qf` の値、
(6) v4 / v6 の名前・種類・本文長・SHA-256 一致を確認した。圧縮 codec は既存 staging を共有する。
今回直接生成した codec は zstd / gzip、stored はテスト中の再包装で検証した。

設計は `RpmFileList` の整合性・件数・保持量を先に制限し、payload 順とは独立に (dev, ino) の非 ghost
通常 file をまとめ、最大 file index を carrier にする。ghost は省略し、先行 placeholder の本文は補完しない。
名前は絶対 path に「.」を付けて rpm の newc と揃える。`hardLinkGroup` の先頭値には carrier の公開 entry index を使う
（既存 `CpioReader` の同じ文字列形式では連結書庫番号）。SHA-256 は本文の完全読取時に検証する。
trailer は `CpioHeader` の newc 解析を使い、全非 ghost member の出現と厳密な終端、後続 NUL ≤ 512 byte を要求する。
既存 `CpioReader` は実際には NUL を 1 MiB まで走査し、trailer 後の連結書庫・未知の末尾も許すため、
この 512-byte 制約は stripped 専用の判断である。bare `07070X` の detector は変更しない。
rpm / libarchive / 7-Zip / XADMaster の実装 source は開いていない。Web 取得・追加 install も無い。
全コマンド出力と既存 v6 fixture の再確認は [stripped payload 検証記録](verification/2026-09-22-rpm-stripped-payload.md)。


CAB reader の形式入力は Microsoft の公開仕様 [MS-CAB]、RFC 1951、zlib manual と、
`gcab` 1.6 が生成したキャビネットおよび自作 writer で組んだキャビネットからの実測である。
libmspack、cabextract、gcab、7-Zip/p7zip、XADMaster、The Unarchiver、wine の実装 source は
開かず、参照・引用していない。`gcab` と `cabextract` は black-box の writer / oracle としてのみ
実行した。

MSZIP は各 CFDATA が `CK` + 独立した raw deflate stream でありながら、**LZ77 の履歴は
folder 内の CFDATA をまたいで引き継がれる**。zlib では block ごとに `inflateReset` した後、
最初の `inflate` の前に `inflateSetDictionary(直前までの出力の末尾 32 KiB)` を呼ぶ。
履歴は folder 境界は越えない。これを外すと block 0 は解けて block 1 で distance-too-far に
なるが、単一 block の書庫では露見しないため、11 block に分かれる fixture を専用に用意した。

予約領域(flags 0x0004)があると CFFOLDER と CFDATA のレコード長が伸びる。
多分割キャビネットは、フラグが立っていても手元のキャビネットのファイルは通常どおり読み、
実際にまたぐファイルだけを個別に拒否する(XADMaster の挙動を実測して合わせた)。
Quantum は CFDATA ごとに算術復号器を初期化し、適応モデルと 10〜21 bit の辞書を folder ごとに保持する。LZX は 2026-09-12 の追補で展開に対応した。
Quantum の辞書はフレーム先頭の位置を基準に `copyLZMatch` で既存履歴と当該出力を参照し、更新はフレーム末にまとめる。算術復号では `low ^ high` の先頭一致数 (E1/E2) と `~low | high` の bit 14 以下の連続ゼロ数 (E3) を別々に数え、後者では code の最上位ビットを保持する。最大 19 bit の入力は 4 バイトが残る場合に限り非整列 big-endian 読み出しとし、末尾では従来の最大 64 bit のゼロ補充制限を守る。モデル群はフレーム単位で `inout` に渡し、シンボル探索と累積頻度の加算を一度の走査で行う。
ZIP の DOS 日時変換は `Core/DOSTimestamp.swift` へ移して両 reader で共有する。
CAB では不正な日時を nil とし、書庫を失敗させない。
検証値・再実行手順は [CAB 検証記録](verification/2026-09-09-cab.md)。

**追補(2026-09-09): entry の検証範囲を「消費した block だけ」に改めた。**
当初は folder 全体の CFDATA を復号し、その checksum をまとめて entry の成否にしていた。
これは (a) 1 block の破損で folder 内の全ファイルが読めなくなり、(b) 1 folder に N entry が
あると展開が N × folderSize になる、という 2 つの問題を同時に起こしていた。
cabextract(libmspack)と XADMaster の 2 つのオラクルはいずれも、破損 block に重なる
ファイルだけを落として残りを救済する。その契約に合わせた。

そのため `CabReader` は folder 単位の前進復号器を保持する。設計は RAR5 の
solid coordinator と同じで、世代番号によって古い `EntryStream` を明示的なエラーで
無効化し、folder を切り替えるときに直前の復号器を解放する(復号器 1 つで約 170 KB を
持つため、短い folder を大量に並べた入力で累積させない)。

意図して受け入れた限界: MSZIP で entry の手前にある block は辞書再構築のために復号するが、
その CFDATA checksum は entry の成否に反映しない。反映すると、復号器を捨てて先頭から
やり直す経路を通じて (a) の folder 全滅が再発し、かつ結果が読み出し順に依存する。
残余 risk の実測は
[新規 6 形式の検証記録](verification/2026-09-09-new-format-performance.md) §8.5。

**CAB LZX の出自と読み替え（2026-09-12、bd cooViewer-c1vj.5）。**
実装資料はローカルの Microsoft [MS-PATCH] “LZX DELTA Compression and Decompression”
v20160613、[MS-CAB] “Cabinet File Format” v20110304、および既存 KaitoKit の CAB / MSZIP /
canonical Huffman 実装に限定した。PDF の SHA-256 は次の通りで、`inbox/lzx/SHA256SUMS`
と実ファイルを照合した。

| 資料 | PDF SHA-256 |
|---|---|
| MS-PATCH v20160613 | `490dda636f9d750e0d00717f3621498d7cdb6a8970ad5f695cbca5cf2194983a` |
| MS-CAB v20110304 | `09f796a493547697ed7d4bc36222ac132bf3ca1bd6b1da76fbdc3b38b5307709` |

全文テキストの SHA-256 はそれぞれ
`65ec0347256ccbfa155e017ee602e1558ce6928a5026bb5a31ef32ba89b6c625` と
`ffcb2e44a2c061252ec934894f1ac23a13c83fc6d506b8635867a0842b5e0860`。
LZXD から CAB LZX への相違は利用者が提示した十一項目を適用し、疑義は自作 encoder と
cabextract 1.11 の展開結果で確定した。ネットワークや他実装の source は参照していない。
libmspack / cabextract、7-Zip / p7zip、XADMaster、The Unarchiver、Wine cabinet.dll、
ms-compress、libfwnt、その他の LZX 実装 source は開かず、検索・引用・流用していない。
cabextract バイナリは生成器の入力と展開後のバイト列を照合する black-box oracle に限って使用した。
実 corpus 内の実行ファイルは展開データとして比較し、実行や source の閲覧はしていない。

1. LZXD の chunk-size prefix は置かない。CFDATA の `cbData` / `cbUncomp` を frame の境界とし、
   最終以外の frame は 32,768 byte とする。
2. Extra Length field は読まない。match length は 2〜257 で、257 でも追加ビットはない。
3. window bits は `typeCompress` の bit 8〜12 から 15〜21 のみを受理する。
   slot 数は 30 / 32 / 34 / 36 / 38 / 42 / 50、footer bits は最大 17。
   確保前に `ReadLimits.maxDictionarySize` と照合する。
4. reference data はない。R0/R1/R2 は 1/1/1 から開始し、実際に使う offset は既出力の履歴内に制限する。
5. frame ごとにビット列の残りを 16-bit word 境界まで捨てる。block type / 残量、path length、
   R0〜R2、ring window は持ち越し、木の構築は block 単位に留める。
6. E8 header は folder 先頭の 1 bit と任意の 16+16 bit。
   復号後の frame にだけ逆変換を施し、辞書には変換前のバイトを保持する。
   `chunk_offset < 0x40000000`、`chunk_size > 10`、`i < chunk_size - 10` の範囲を守る。
7. match が frame の残量を超える場合は malformed とし、出力範囲を越えてコピーしない。
8. uncompressed header の直後には 1〜16 bit のゼロ padding、little-endian の R0/R1/R2、
   raw bytes、奇数サイズなら 1 byte の padding を読む。raw bytes は CFDATA を跨いで読み継ぐ。
9. aligned tree を使うのは footer bits が 3 以上の slot のみ。それ未満は verbatim bits だけを読む。
10. main tree は `256 + 8 * slots`、length tree は 249、aligned は 8、pretree は 20 要素。
    main の前半 256 と後半は別 pretree で読む。最大 path length は 16、同長なら小さい symbol を先に置く。
    Kraft 違反と単一要素・長さ 1 の木は拒否する。cabextract はこの単一要素 main tree を拒否し、
    未使用の全ゼロ length tree は受理したため、length tree に限って空を許可する（使用すると malformed）。
    全ゼロ aligned tree は未使用でも cabextract が拒否したため受理しない。
11. block size 0、folder 残量を超える宣言、block サイズ総和との不一致、途中で尽きた入力、
    frame 終端に余る完全な圧縮 word は truncated / malformed とする。

`CabFrameWalker` が CFDATA 列の読み込み・checksum・読み飛ばしを受け持ち、方式ごとの展開は `CabFrameCodec`（stored・MSZIP・Quantum・LZX）が持つ。
LZX は先行 frame を復号して辞書を再構築するが、checksum の検査範囲は従来どおり
当該 entry が消費する CFDATA のみ。空 entry は復号を起動せず、folder の切替時は直前の辞書を解放する。

> **CAB LZX provenance.** Implementation inputs were the two Microsoft specifications above,
> the user-supplied eleven CAB/LZXD adaptations, and existing KaitoKit code. No external LZX
> implementation source or web material was consulted. A project-owned Python encoder creates
> payloads that cabextract 1.11 independently extracts and verifies before they become fixtures.
> Singleton main trees and empty aligned trees were rejected by the oracle; an unused empty length
> tree was accepted. Decoder state persists across frames, while checksums cover only consumed CFDATA.

**敵対レビュー追補（2026-09-12）。** 利用者からの 5 レンズのレビューで確定した minor 2 件を修正した。
同一 folder の後方 seek では旧 decoder を nil にして辞書を解放してから再構築する。
最後の CFDATA が `cbUncomp == 0`、または NEXT_CABINET がある最後の folder は継続と判定し、
その場合に限り cabinet 内の総展開量による block 宣言上限と folder 完了検査を省く。
継続中の全 frame は 32,768 byte を要求し、split CFDATA 自体と continued file は引き続き展開しない。
cabextract より厳格な四点（pretree run の overshoot、継続しない folder の末尾 block の過大宣言、
folder 末尾の奇数 raw block の pad 欠落、最終 frame 末尾の余剰 16-bit word）は仕様準拠として据え置いた。
回帰テストと cabinet 1 単体での oracle 比較は [検証追補](verification/2026-09-12-cab-lzx.md#敵対レビュー追補) に記録した。

> **Adversarial review follow-up (2026-09-12).** Fixed the two confirmed minor findings from the
> user-provided five-lens review: release the old dictionary before rebuilding on backward seeks,
> and distinguish continuing folders when checking block declarations and folder completion.
> Continuing frames must still be full-sized; split CFDATA and continued files remain unsupported.
> Four stricter-than-cabextract checks remain specification-compliant: pretree run overshoot,
> oversized final blocks in non-continuing folders, missing odd raw-block padding at folder end,
> and an extra 16-bit word after the final frame.


- XADMaster のコードは実装資料として**参照・流用しない**。比較する場合もブラックボックスの展開オラクルに限る。ユーザー指示。
- 復号器ごとに参照した資料を design.md と該当ソースの先頭コメントに記録する。
- 読んでよい一次資料(公開ドメイン/公式): LZMA SDK の `lzma-specification.txt`・`7zFormat.txt`・`C/Ppmd7.c`・`C/Ppmd7.h`・`C/Ppmd7Dec.c`、Shkarin の PPMd var.H / var.I、RARLab の RAR 5.0 technote、LHa for UNIX の `header.doc`、Lhasa の利用者向け `lha.1`、MacBinary / MacBinary II standard proposals、PKWARE APPNOTE、POSIX tar、RFC 1951/1952。LHArk については Jason Summers の公開 format note を用いる。 ISO 9660 については ECMA-119(Ecma International が無償公開。第 6 版 2025-12 を参照し、節番号を旧版と対応づけた)、Microsoft の Joliet 仕様、IEEE P1281(SUSP)、IEEE P1282(Rock Ridge)、Apple Technote FL 36。 xar については xar の公開形式説明・xar(1) man page・RFC 1950・XZ file format spec。
- RAR5 の形式固有の外部資料は **RARLab の RAR 5.0 technote だけ**とする。RAR5 LZ grammar を定義・検証した入力は、(1) container を定義する同 technote (圧縮 grammar の詳細は非公開)、(2) task orchestrator から供給された clean-room 仕様、(3) RAR 7.23 が生成・展開した black-box 入出力 vector、の 3 つである。orchestrator 仕様は第三者 decoder の source ではなく、`rar` / `unrar` executable は oracle としてだけ使い、その source は参照しない。
- RAR 1.5-4.x の形式固有の参照は bitplane/rar-research の非公式ノートと libarchive の BSD-2 `archive_read_support_format_rar.c` の挙動に限る。7-Zip の Rar29 復号器、unrar、XADMaster、The Unarchiver の source は参照しない。
- LHA の container と method parameter は LHa for UNIX `header.doc.md`、同 project の公開
  format note、Lhasa の利用者向け文書、task の clean-room grammar を入力にする。static Huffman
  は Haruhiko Okumura の公開記述、展開結果は installed `lha` (Lhasa) の black-box 出力で検証する。
  Lhasa の実装 source は最終的な実装入力に含めず、XADMaster と The Unarchiver の decoder source は
  参照しない。互換性追補中の Lhasa source incident と再導出結果はこの節の後段に記録する。
- 汎用 algorithm の参照として、既存 KaitoKit BCJ / Delta、XZ Utils の 0BSD IA-64 branch encoding 解説、RFC 7693 / 8018、BLAKE2 / AES / NIST の公開仕様を使う。これらは RAR5 container や LZ grammar を定義する形式固有資料とは区別する。
- 参照はいずれも「挙動と仕様」を学ぶためで、コードを写さない。ライセンスは MIT 単一。
- 作業中に禁止対象 source を誤って開いた incident とその是正は、この節に開示する。現在の実装入力に関する記述は、その incident をなかったことにする記述ではない。

2026-09-18 の incident 開示。RISC-V filter の公開仕様を探したWeb検索結果に、
XZ の `riscv.c` と Linux の `xz_dec_bcj.c` の実装断片が自動表示された。
実装ページを開いたりコードを転記したりはしていないが、表示自体を参照範囲の逸脱として記録する。
同じsessionではRISC-V decoderを実装せず、既存の未対応拒否を維持した。
Swap2/Swap4の実装と独立fixtureはこの検索前に作成済みで、検索断片はその入力に含めていない。
今後のRISC-V追加には、許可された資料から独立に確定した仕様とblack-box vectorを別途そろえる。

2026-11-02 の 7z RISC-V filter 実装は、この要件に沿って RISC-V の公開命令形式と 7zz 26.05 の
black-box 入出力だけから変換規則を再導出した。第三者の decoder source や実装解説は参照していない。
JAL、AUIPC と後続命令の対、変換済み marker、縮小命令を含む走査境界を独立モデルと固定ベクタで
検証した。資料・導出手順・全 byte 照合の範囲は
[7z RISC-V 検証記録](verification/2026-11-02-sevenzip-riscv.md)に記録する。

同日の XZ RISC-V 対応は、同じ black-box 導出済みの逆変換を再利用し、XZ container と block の
公開仕様だけを追加資料とした。block ごとの LZMA2 出力へ filter を接続し、逆変換後の byte で
check を検証する。RISC-V を含む stream は Apple Compression への再生と並列 job を使わず、
native の直列経路にする。x86 など他の filter との連結は block ごとに既存の Compression 経路を
使う。対象範囲と検証は [XZ RISC-V 検証記録](verification/2026-11-02-xz-riscv.md)に記録する。

2026-09-18 の追加incident開示。lzipの公式マニュアルのFile formatを確認する検索結果に、
同じマニュアル後半のReference source codeからCRC・member header/trailer処理等の断片が
自動表示された。仕様節だけを求めた検索でも参考実装を含み得ることを確認した。
lzipの製品コード・fixtureはまだ作成しておらず、このsessionではlzipの実装を行わない。
既存LZMAの改変も行っていない。今後は参考実装を含まない、許可された独立仕様を別途用意する。
LZ4の作業には既存のFrame/Block形式仕様と公式CLIの入出力だけを用い、この断片を用いない。

LZ4 legacyの実装入力は公開 `lz4_Frame_format.md` v1.6.4のLegacy frame節と
既存LZ4 Block仕様だけである。8 MiBの独立block、圧縮サイズ、EOF/既知magic境界、
Linuxのzero end markerを定義として用いる。LZ4 1.10.0 CLIでプロジェクト所有の入力を
生成・展開し、両方向の連結をblack-boxで比較した。CLIはmodern→legacy連結とzero
end markerを拒否するため、それらはCLI互換実績には含めない。短い中間blockはCLI互換で
受理する。legacyにはchecksum/declared sizeがなく、末尾block全体の脱落を検出できない。
[legacy追補](verification/2026-09-18-lz4-legacy.md)に境界・資源上限と検証範囲を記録する。

2026-10-29 の Deflate64 / LZ4 性能変更は 2026-10-10/11 の差分・境界証明・ASan の規律で行う。
Deflate64 は同じ RFC 1951 / APPNOTE に基づき、局所 64-bit reservoir・静的固定表・未初期化の
入力/履歴・検証済み bulk copy を用いる。LZ4 は既存の Block / Frame 仕様と Apple の
`compression.h` の buffer/scratch 契約だけを追加資料とし、checksum 付き独立 modern block を
構造検証後に `COMPRESSION_LZ4_RAW` で復号する。短い match が多い block は 32 sequence の probe で
Swift に戻す。dependent / checksum なし modern / legacy block は Swift のまま（legacy は必須 token walk
の費用が text で改善を打ち消した）。第三者の実装 source は参照しない。開始時 HEAD の test-only decoder、
破損入力の error/出力位置の同一性、境界証明・計測・全 test は
[wave 2 検証記録](verification/2026-10-29-wave2-codecs.md)に記録する。

2026-11-03 の性能追補。RAR15 は状態配列を固定長 buffer にする。LZ4 は単一の modern
independent frame について、全 block の文法と実出力長を先に検証して独立復号し、結果を入力順に返す。
サイズ未記録の frame も全量上限の内側では対象とし、dependent・legacy・連結・単一 block・予算超過・
解析できない入力は従来の直列 decoder に戻す。block buffer は `Data` へ所有権を移し、checksum と
部分出力の順序は直列と同じにする。Deflate64 は alignment を `availableBits` から導出し、
Huffman entry を 4 byte にする。CAB LZX は 10 bit prefix の fast lookup を固定 buffer に保持し、
table 参照を block ごとに解く。測定条件・境界証明・却下した試案は
[全形式の decode 性能・安定性検証](verification/2026-11-03-decode-performance.md)に記録する。

Swap2/Swap4の実装入力は公式 `Methods.txt` のID、既存 `Decompressor` 契約、
7zz 26.03の `SwapN + Copy` 出力だけである。
[2026-09-18 の検証記録](verification/2026-09-18-sevenzip-swap.md)に由来・境界・統合検証を記した。

7z Zstandard coder（2026-09-20）の実装入力は公式 `Methods.txt`（24.02）の ID `04 F7 11 01`、
既存の RFC 8878 実装、および Homebrew libarchive 3.8.9 `bsdtar` の出力の黒箱観察（packed stream の
配置と 5 byte の properties）だけである。7-Zip ZS / NanaZip / p7zip / libarchive の source は
開いていない。[2026-09-20 の検証記録](verification/2026-09-20-sevenzip-zstd.md)。

7z Deflate64 coder（2026-09-22）の実装入力は公式 `Methods.txt` の ID `04 01 09`、
既存 `Deflate64Decompressor`（記録済みの RFC 1951 + APPNOTE Deflate64 拡張）、
および 7zz 26.03 の black-box 出力だけである。7-Zip / p7zip / libarchive / XADMaster の
source は開いていない。[2026-09-22 の検証記録](verification/2026-09-22-sevenzip-deflate64.md)。

lzip（2026-09-20）の実装入力は draft-diaz-lzip-14 §2 "File Format" の散文だけである。
`inbox/lzip/draft-diaz-lzip-14-prose.txt`（SHA-256
`52e63dc6e3e4ded7f1c389d1ba341ea0d47bd28c5602c10eda37e48566f6f6bf`）は §3.1–3.5（lzd 参照実装に
沿った復号手順）と付録 A（参照ソース）を除いて保存した写しで、2026-09-18 の incident で
表示された参考実装の断片は使っていない。CRC-32 の多項式と「消費 byte 数 = member size − 26」は
仕様の散文に無く、fixture の黒箱検証で確定した。lzip / plzip / lzlib / libarchive / XZ Utils の
source は開いていない。[2026-09-20 の検証記録](verification/2026-09-20-lzip.md)。

brotli（2026-09-20）の実装入力は RFC 7932 §9.1（stream header の WBITS）と §1.5.1（bit の詰め方）、
RFC 9841 §6（large window の 14 bit header）と §8.1（shared brotli framing の署名が WBITS の無効
組合せであること）、および Apple Compression の公開 API だけである。`inbox/brotli/`（SHA256SUMS
付き）に両 RFC を保存した。復号本体は OS の decoder で、google/brotli を含む第三者実装の source は
開いていない。brotli CLI 1.2.0 は fixture の黒箱 writer / reader としてだけ実行した。
[2026-09-20 の検証記録](verification/2026-09-20-brotli.md)。

RAR5 file copy（2026-09-20）の実装入力は RAR 5.0 technote の redirection record と既存 RAR5Reader、
RAR 7.23 / UNRAR 7.23 の黒箱出力だけである。technote は参照先の順序も参照 header の Unpacked size の
意味も述べておらず、「先行する参照先だけを解決する」は UNRAR 7.23 が後方参照の展開を拒む観察から、
「宣言サイズの一致を要求する」は `rar u` 後の不整合な参照を UNRAR が新しい内容で複製する観察から
定めた KaitoKit 固有の検査である。
[2026-09-20 の検証記録](verification/2026-09-20-rar5-file-copy.md)。

ISO 9660 zisofs（2026-09-20）の実装入力は "Description of the zisofs Format"（Thomas Schmitt、
libburnia、distribute freely。`inbox/zisofs/zisofs_format.txt`、SHA-256
`8038f426a084ad4a560240739b0d8c3b5d98751c28b26b7d88b1004e955790b9`）、RFC 1950、既存 ISO reader である。
zisofs-tools / libisofs / Linux kernel / libarchive の source は開いていない。xorriso は fixture の
黒箱 writer としてだけ実行した。[2026-09-20 の検証記録](verification/2026-09-20-iso-zisofs.md)。

MacBinary / AppleSingle / BinHex 4 の単体公開（2026-09-21）は既存 wrapper parser（入力: 利用者所有の再構築レポート
Ch.00 / 06 の散文）の出力を 1 file の書庫として公開するだけで、新しい形式入力は無い。fixture は同じ散文から書いた
自作 writer（Python）の出力で、The Unarchiver 1.10.8 の `lsar` / `unar`（黒箱）が名前・data fork・resource fork を
同じ内容に展開することを確認した。[2026-09-21 の検証記録](verification/2026-09-21-macwrappers.md)。

WIM（2026-09-21）の実装入力は Microsoft の公開 whitepaper "Windows Imaging File Format (WIM)"（2007、
download.microsoft.com、`inbox/wim/wim.rtf`、SHA-256
`397772cca016508194d13ac860633b56b4f2f94cbf7476e2112f557ad61cfe0c`。文書の複製を禁じる通常の著作権表示を
持ち、「この仕様に基づいて開発された製品」への免責を含む）、[MS-XCA]（Open Specification、`inbox/wim/MS-XCA.pdf`、
`e7806b36adc81b75f50bf57559c55420fcaadeb98a0435e8865d2eb3512d5e9e`）の LZ77+Huffman の散文と擬似コード、
[MS-FSCC] 2.1.2.4 / 2.1.2.5（reparse data buffer）、既存の [MS-PATCH] 由来 LZX decoder である。whitepaper に無い
点は黒箱で確定した: DIRENTRY の固定部は struct より 4 byte 長い 102 byte で root entry の後にも終端が要る
（7-Zip 製 WIM の dump と 7-Zip の受理）、LZX chunk は E8 header bit を持たず変換サイズ 12,000,000 で
block header に「1 bit = 32768 / 0 + 16 bit size」の flag を持ち末尾の生 block に pad byte が無い（利用者所有の
Microsoft 製 boot.wim、29,335 entry の全 resource SHA-1 一致）、reparse resource は REPARSE_DATA_BUFFER の
header を含む（7-Zip が symlink を作る）。7-Zip は compressed WIM を書けないので、XPRESS / LZX の fixture は
仕様の散文から書いた自作 encoder（Python）の出力を 7-Zip が展開して原本と一致することで検証した。
7-Zip / wimlib / Windows の WIM・LZX・XPRESS 実装 source は開いていない。
[2026-09-21 の検証記録](verification/2026-09-21-wim.md)。

WIM の XPRESS chunk 拡張（2026-09-22）は同じ whitepaper の header offset 20 の欄、[MS-XCA]、
自作 encoder の出力を 7zz 26.03 が復元する黒箱観察を入力とした。whitepaper はこの欄を
`dwCompressionSize` と呼び圧縮 file のサイズと説明するが、chunk size としての意味と 4〜64 KiB の
受理範囲は黒箱で確認した。LZX は 32 KiB のまま。第三者実装 source は開いていない。

XZ の RISC-V エラー分類（2026-09-22）の追加入力は public domain の
[`xz-file-format.txt` v1.2.1](https://tukaani.org/xz/xz-file-format.txt) §5.3.2 の ID 表だけで、
filter の実装は取り込んでいない。既存 xz 5.8.4 同梱の同版を `inbox/xz/` に複製し、
`SHA256SUMS` で固定した。xz CLI は fixture の生成・展開にだけ使った。

tar の旧 GNU `S` 型（2026-09-22）は libarchive `tar(5)`（BSD-2-Clause）の header / sparse 拡張の
散文と、bsdtar / Python tarfile の黒箱観察だけを入力とした。man page の fragment ごとの padding という
説明に反し、非整列 fragment を連結し本文全体だけ 512 byte に揃えると両 reader が原本と一致した。
GNU tar / libarchive / Python tarfile の実装 source は開いていない。
以上の[検証記録](verification/2026-09-22-small-method-gaps.md)。

ZIP / tar の AppleDouble sidecar 方針（2026-09-21）の実装入力は Apple の公開 developer note
"AppleSingle/AppleDouble Formats for Foreign Files"（1990）の header 記述（既存の StuffIt AppleSingle unwrap と
同じ出自）と、macOS の `ditto -c -k --sequesterRsrc` / bsdtar が書く sidecar の黒箱観察（Finder 情報 + xattr の
entry 9 と resource fork の entry 2）である。XADMaster の `XADMacArchiveParser` は動作の参考（fork へ畳む見え方）
に留め、source は開いていない。[2026-09-21 の検証記録](verification/2026-09-21-appledouble.md)。

UDF（2026-09-21）の実装入力は ECMA-167 3rd edition（1997、ecma-international.org、`inbox/udf/ecma-167.pdf`、
SHA-256 `6efe0f591e21da2b17288076b2653dc616800bdc94f83e74acba9279c84c34b7`）、OSTA UDF 2.60（`inbox/udf/udf260.pdf`、
`e338ef7f06cb4c8ef9511fef337b3b12bf3ba29a3a2de85ae84dfd316f5ae71b`）と UDF 1.50（VAT の旧形式のため。
`inbox/udf/udf150.pdf`、`f4ecee7ebc3f0132e5f846a7f8cadd3cee19d8246202e1643699ffe3ec8a3e8a`。osta.org が 502 を返した
ため 2 つは Wayback Machine の保存分）の仕様本文である。UDF 仕様の本文を読む過程で §6.4 の OSTA Compressed
Unicode の sample C code と §6.5 の CRC 表も画面に表示されたが、実装は §2.1.1 の散文と ECMA-167 3/7.2.6 の
多項式から書き、表や code は写していない。writer は macOS の
hdiutil（makehybrid、create -fs UDF）と newfs_udf、真値は macOS の UDF driver（`hdiutil attach` した実体の
SHA-256）を黒箱で用い、7-Zip は symlink を含む UDF を "Unsupported feature" で開けないため補助に留めた。
sparable partition と VAT は newfs_udf で mount できる標本を作れず、pure150 fixture の volume 構造を仕様どおりに
書き換えた合成 image を macOS の driver が mount して原本と一致することで検証した。Linux udf、libudf、
7-Zip、UDFClient などの UDF 実装 source は開いていない。
[2026-09-21 の検証記録](verification/2026-09-21-udf.md)。

Apple Disk Image / HFS+（2026-09-22）の実装入力は、UDIF について Joachim Metz "Mac OS disk image types"（libmodi の
GFDL 1.3 文書、`inbox/dmg/libmodi-disk-image-types.asciidoc`、SHA256SUMS。裁定 1 の範囲）の koly / mish / blkx の表と
chunk 種別（0x80000007 LZFSE、0x80000008 LZMA を含む）、HFS Plus について Apple Technote TN1150 "HFS Plus Volume
Format"（`inbox/dmg/tn1150.html`）の構造体と散文（volume header、fork data、B-tree node と header record、key の pad
規則、catalog の folder / file / thread record、extents overflow key、BSD info、hard link の indirect node file と
`\0\0\0\0HFS+ Private Data`、symbolic link の data fork）、partition 表について UEFI 仕様の GPT header / entry の
位置と Inside Macintosh: Devices の Apple Partition Map の field 位置、UF_COMPRESSED について chflags(2) の man page
である。CC0 の Archive Team wiki（Apple Disk Image）と Jonathan Levin の "Demystifying the DMG File Format"（2013、
license 表示無し）は照合にだけ用いた。hdiutil の ULMO chunk が xz container であること、blkx の Name が空で CFName も
空になること、hdiutil が partition 表を GPT にすることは hdiutil 出力の黒箱観察。decmpfs（HFS+ 圧縮）の on-disk 形式は
TN1150 に無く Apple の header file（APSL）は開いていないので、UF_COMPRESSED の file は一覧だけにした（当初の判断。下記 decmpfs 追補で対応を追加）。ADC（UDCO）の
bitstream にも公開の記述が無い。fixture は macOS の hdiutil（create / convert / makehybrid）、HFS+ driver、ditto が
書いた image で、真値は `hdiutil attach` した実体、独立 reader は 7-Zip（hard link と decmpfs と resource fork は
当初 mount だけで確認。decmpfs の 7-Zip 展開照合は下記追補）。libdmg / dmg2img / 7-Zip / XADMaster / hfsplus / libhfs などの実装 source
は開いていない。[2026-09-22 の検証記録](verification/2026-09-22-dmg.md)。


HFS+ decmpfs（2026-09-22 追補）の実装入力は Joachim Metz "Hierarchical File System (HFS)"（libyal/libfshfs の
GFDL 1.3 文書、裁定 1、`inbox/dmg/libfshfs-hfs.asciidoc`、SHA-256
`26cfeafc3b35f3d78e93bd5e7615ab7cc4e87e2b4b4c45f78f978a52e8b6d470`）の "The HFS+ attributes file" /
"Compressed data extended attribute" / "File content" の散文と表、TN1150 の Attributes File 章
（`inbox/dmg/tn1150.txt` 2852–2970 行）、chflags(2)、利用者の orchestrator が提供した次の黒箱観察である。
Apple Compression は観測した LZFSE block envelope を介して LZVN を、直接 LZFSE を復号するために使う。

1. attributes fork は ID 8。key は BE の CNID / startBlock / UTF-16 名、data は偶数境界。対象名は大小文字を区別する
   `com.apple.decmpfs`。観測された属性は inline（0x10）。0x20 は fork data、0x30 は追加 extents。
2. 属性の先頭は `fpmc`、type（u32 LE）、展開長（u64 LE）の計 16 byte。
3. type 1 / 9 は stored inline（1 は raw、9 は `0xCC` + raw）、3 / 4 は zlib、7 / 8 は LZVN、10 は stored resource、11 / 12 は LZFSE。
   5（dataless / sparse、driver は EAGAIN）と 13 / 14（LZBITMAP）は一覧のみで、本文は unsupportedMethod。
4. resource fork は 65,536 byte ごとの chunk。個数は展開長を 65,536 で切り上げた値、空なら 0。
5. type 8 / 10 / 12 は先頭の u32 LE offset 表から範囲を得る。raw marker はそれぞれ 0x06 / 0xCC / 0xFF。
6. type 4 は BE resource envelope の dataOffset を使う。count / descriptor は LE、offset は dataOffset + 4 起点。
   raw marker は 0xFF。zlib は Deflate 最終 block を持つが Adler-32 を欠く実物があり、末尾 0–4 byte を許容する。
7. LZVN は `bvxn` + raw size + payload size + payload + `bvx$` で包む。復号先は raw size ちょうど。
   失敗時は末尾の 0 を除去し、なお失敗なら後ろから 0x06 で切った prefix を最大 64 個試す（長い padding の観測）。
8. inline の zlib / LZVN / LZFSE も同じ復号と raw marker（type 3 は `0xFF` + raw を許す）。
   type 1 は payload 長 = 展開長。type 9 は `0xCC` が必須で payload 長 = 展開長 + 1（orchestrator の追試で FACT 8 を訂正）。
9. `setxattr(..., XATTR_SHOWCOMPRESSION)` と `chflags(UF_COMPRESSED)` で合成した属性 / fork を HFS+ driver が
   読む。type 4 の 50 byte の cmpf resource map も黒箱で確定。空の type 1 を含め原本との cmp を真値とする。

追試では `compression_decode_buffer` が切り詰めた LZVN にも宣言長を返す反例を得たため、実装は
`compression_stream_process` の END・実出力長・入力消費長を検証する。stream API で切った EOS 候補を
受理させるには 7 byte の 0 padding が必要で、除去後の候補に補う。観察 7 からの変更と実測出力は検証記録に残す。

Apple の decmpfs / xnu headers（decmpfs.h / hfs_format.h）、libarchive、The Sleuth Kit、afsctool、lzfse、
libfshfs C code、dmg2img、7-Zip、XADMaster その他の実装 source は開いていない。fixture generator は hdiutil / ditto /
HFS+ driver と Apple Compression を黒箱で使う。orchestrator の黒箱観察（裁定 4）では 7-Zip 26.03 は
type 3 / 4 / 7 / 8 / 9 を byte 一致で展開し、1 / 10 / 11 / 12 / 13 は空 file、壊れた type 4 は Data Error にする。
生成器は一覧に加えて対応 5 type を `7zz x` / `cmp` で照合し、成功した file を manifest の `sevenZipVerified` に記録する。
同じ追試で ditto は圧縮可能な入力でも 16,384 byte 以下は非圧縮、16,385–65,536 byte は type 7、
300,000 byte は type 8（5 chunk）と確認された。orchestrator が sandbox 外で新 image と manifest の生成を完了し、
読める 11 file の mount / KaitoKit 照合、対応 5 type の 7zz 展開照合、新 image を含むテストが通過した。
実物も 20 MB の raw HFS+ image で Apple の属性 / resource fork をそのまま移し、type 4 の最大 499 chunk、
type 8 の web2（39 chunk）・長い 0 padding・raw chunk と ditto の type 7 / 8 を原本の SHA-256 と照合した。
dict からの直接コピーは source の SIP restricted flag で ditto に拒否されたため、属性 / fork の組を移した。
以前の sandbox エラー、FACTS の訂正、既存 fixture・新 image・実物の実行結果は
[検証記録](verification/2026-09-22-hfsplus-decmpfs.md)を参照。

ARJ（2026-09-21）の実装入力は ARJ 2.86 配布物（`inbox/arj/arj286.exe`、sac.sk から取得、SHA256SUMS）に含まれる
TECHNOTE.TXT（2005 年 9 月版）の散文と、CC0 の Archive Team wiki "ARJ"（fileformats.archiveteam.org、
`inbox/arj/archiveteam-arj.html`）である。technote 末尾の find_header() の C 抜粋は、文書を読む前に切除して
`inbox/arj/technote-2012-prose.txt` を作った（切除の際に関数の宣言行 4 行が画面に出たが、本文の手順（id → size ≤ 2600
→ CRC）は散文に書かれているものと同じで、実装はその散文から行った）。圧縮 method 1〜3 の bitstream は technote に
記述が無く、wiki の「LHA の lh6 と本質的に同じ、窓は 26 KB」に基づいて既存の LHA static-Huffman decoder を lh6 の
parameter で使う。候補調査の裁定 5（開示済みの ARJ / ar002 `read_pt_len` スニペット）については利用者が 2026-09-21
に「注意深く進めて」と指示した。ARJ 用の decoder code は新たに書いておらず、既存 LHA decoder（その出自は本節の LHA
の項に記録済み）を parameter 違いで呼ぶだけであり、bitstream の同一性は利用者所有の実物 11 書庫 203 file（DOS SFX 5 本
を含む）が 7-Zip と byte 一致し、うち MAPS.ARJ は deark / unar とも一致したことで黒箱確認した。method 4 の
bitstream は公開の記述が見つからず非対応。fixture の method 1 data は LHA lh5/lh6 の公開記述から書いた自作 encoder
（Python）の出力で、7-Zip / deark / unar が原本と同じ内容に展開する。UNARJ / Open-Source ARJ / 7-Zip / deark /
XADMaster の ARJ 実装 source は開いていない（UNARJ の source を含む配布物は取得していない）。
[2026-09-21 の検証記録](verification/2026-09-21-arj.md)。

HTML Help / CHM（2026-09-21）の実装入力は Matthew T. Russotto の "Microsoft's HTML Help (.chm) format"
（2001–2003。russotto.net が到達不能のため Wayback Machine の保存分 `inbox/chm/chmformat-wayback.html`。「無改変の複製と
配布を許す」著作権表示を持つ RE 散文）と、Paul Wise / Jed Wing の "Unofficial (Preliminary) HTML Help Specification"
（GNU GPL v2+ の文書、`inbox/chm/chmspec/`、SHA256SUMS。ITSF 節は Russotto への追補）である。GPL 文書を入力に使う
ことは候補調査の裁定 1 として利用者が 2026-09-21 に認めた。LZX 本体は既存の [MS-PATCH] 由来 decoder（CAB と同じ
bitstream）で、CHM 固有の点—reset interval ごとに LZ 状態と E8 位置を含む全状態を捨てて新しい stream として読む、
0x8000 byte の block ごとに 16 bit 境界を取る、展開後の section は 0x8000 の倍数に padding される—は Russotto の
記述を、利用者所有の実物 2 本（`inbox/chm/pinball.chm`、`TVTest.chm`。fixture には含めない）と自作 fixture の 7-Zip
展開で黒箱確認した。CHM を書ける導入済みツールは無いので、fixture は Russotto の配置どおりに書いた自作 writer（Python）
と既存の CAB LZX encoder（`Scripts/fixtures/make-cab-lzx.py`）の出力を 7-Zip が展開して原本と一致することで検証した。
7-Zip は ITSF version 2 の自作 file を "Is not archive" と拒むため version 2 の fixture は無い。chmlib / libmspack /
7-Zip / kchmviewer などの CHM 実装 source は開いていない。[2026-09-21 の検証記録](verification/2026-09-21-chm.md)。

CHM の再オープンとページ移動（2026-12-19）。名前で検索するのは `::DataSpace/` 以下に絞り、
同じ section のファイルで属性辞書を共有する。`reopen()` は解析済みの一覧、各ファイルの位置、LZX の
リセットテーブルを共有する。展開した区間は reader ごとに section と区間番号で識別し、全 section で
合計 8 ブロック（256 KiB）に収まるように、最後に使った時刻が古い区間から捨てる。
これより大きい区間は従来どおり単独で保持する（上限 4 MiB）。新しい区間の復号が完了してから入れ替える。
[2026-12-19 の検証記録](verification/2026-12-19-chm.md)。

Microsoft Compound File（2026-09-21）の実装入力は [MS-CFB] v20240423（Microsoft Open Specification、
`inbox/cfb/MS-CFB.pdf`、SHA-256 `9d0d61e34495347ee32f3de5b06f2d59953cc60607ea72605d4162d21a34863f`）§2.1〜2.9 の
散文と表である。Windows Installer が stream 名に使う詰め込み表記（U+3800〜U+4840 の UTF-16 unit）は公開仕様が
無い（Windows Installer SDK も記述しない）。候補調査の裁定 4（GPL / LGPL ツールの挙動だけを参照する）を利用者が
2026-09-21 に認めたので、7-Zip 26.03 の一覧を黒箱の基準に、利用者所有の実物 MSI の 23 名と自作 file の探り
（数字・`.`・`_`・単独の `!`・U+47FF・範囲外の unit・root CLSID の有無）から写像を確定した: U+3800〜U+47FF は
2 文字（下位 6 bit が先）、U+4800〜U+483F は 1 文字、U+4840 は `!`、字母は 0-9 A-Z a-z . _。7-Zip の MSI 名処理の
source は開いていない。制御文字で始まる名前を `[5]SummaryInformation` と綴るのも 7-Zip の一覧の見え方に合わせた。CFB を書ける導入済みツールは無い（7-Zip は読むだけ）ので、fixture は仕様の
散文から書いた自作 writer（Python）の出力を 7-Zip が展開して原本と一致することで検証した。この過程で、どの stream
にも属さない FAT 上の孤立 sector を多数持つ file を 7-Zip が開かないことを黒箱で観察し、DIFAT sector を要する
fixture は 7.2 MB の実 stream で作った。7-Zip / libgsf / olefile / Apache POI などの CFB 実装 source は開いていない。
[2026-09-21 の検証記録](verification/2026-09-21-cfb.md)。

BIN/CUE などの生 sector CD image（2026-09-21）の実装入力は ECMA-130 2nd edition（1996、ecma-international.org、
`inbox/bincue/ecma-130.pdf`、SHA-256 `576fb91e38e850b7597767ea48402a33e79a89ae4f7d41290e884142ad47f7b8`）§14 の sector
配置（sync 12 byte、header 4 byte と byte 15 の Sector Mode、Mode 1 の user data 2048 byte、Mode 2 の 2336 byte）である。
ECMA-130 に無い CD-ROM XA の 8 byte sub-header、2448 byte 版の sub-channel 96 byte、sync / header を落とした 2336 byte
版は仕様を読まず、logical sector 16 に ISO 9660 の `CD001` か ECMA-167 の `BEA01` が現れる位置から user data の
開始位置を黒箱で決める（sub-header の中身は解釈しない）。EDC / ECC は検証しない（独立 oracle が無い）。CUE sheet
には公開の正式な仕様が無く、`FILE` / `TRACK` の 2 keyword だけを一般に知られた綴りで読む。導入済みの 7-Zip /
bsdtar / hdiutil は生 sector image を読めないので、fixture は既存の ISO / UDF fixture を自作 writer（Python）で
sector に包んだもので、剥がすと元 image に戻ることと、既存 ISO / UDF reader と同じ entry・内容になることで検証した。
libcdio / cdrdao / bchunk / XADMaster などの生 sector 実装 source は開いていない。
[2026-09-21 の検証記録](verification/2026-09-21-bincue.md)。

ZIP の Shrink / Reduce / Implode（2026-09-21）の実装入力は PKWARE APPNOTE.TXT 6.3.10 §5.1〜5.3
（pkware.cachefly.net、`inbox/zip-legacy/APPNOTE.TXT`、SHA-256
`0b993022a7d320a0bf704e6980bea36fafd17a6066ab994db0a0c16278a50cd6`）の散文である。APPNOTE が暗黙にしている点は
黒箱で確定した: bit は byte 内で LSB 先頭に詰められ stream に終端記号は無い（宣言サイズで止める）、Shrink の
部分クリア（256,2）では直前に出した code も葉なら解放され、次の code で「直前 + 先頭 byte」を最下位の解放 code
に登録する（この規約の stream だけを Info-ZIP unzip 6.00 / 7-Zip 26.03 / deark 1.7.3 の 3 者が受理し、直前 code を保護する
案と登録を省く案は 3 者とも拒む）、Reduce の follower set は S(255) から順に 6 bit の個数と 8 bit の値で並び
要素 1 個の set の index も 1 bit で読む（APPNOTE の B(N) の定義は 0 bit とも読めるが deark は 1 bit だけを受理）、
Implode の Shannon-Fano 木は §5.3.8 の手順で code を作って bit 反転して読む。PKZIP は手元に無く、7-Zip も
これらの method を書けないので、fixture は仕様の散文から書いた自作 encoder（Python）の出力を unzip / 7-Zip /
deark（Reduce は deark のみ。unzip は UNREDUCE 無しで build され 7-Zip は Reduce を持たない）が原本と同じ内容に
展開することで検証した。deark の Reduce は距離より長い copy を拒むため、Reduce の fixture は重なる copy を含まない。
Info-ZIP / 7-Zip / deark / PKZIP の Shrink・Reduce・Implode 実装 source は開いていない。
[2026-09-21 の検証記録](verification/2026-09-21-zip-legacy.md)。

classic StuffIt 分割セット（2026-09-20）の実装入力は利用者所有の再構築レポート
`inbox/stuffit/report/06-wrappers-and-segments.md` §"Classic StuffIt split files" の散文（既存の StuffIt
出自一覧の一部）と、合成 part を unar 1.10.8（The Unarchiver CLI、黒箱）が同じ内容に展開する観察である。
XADMaster の split parser source は開いていない。
[2026-09-20 の検証記録](verification/2026-09-20-stuffit-split.md)。

バイト分割（`.001` 系）と native ZIP 分割（`.z01` / `.zx01` … `.zip` / `.zipx`）を URL から
2 巻以上連結した場合は、`ArchiveReader.volumeSet` に `ArchiveVolumeSet` を公開する。
巻は論理順で、同一性（dev / ino / size / mode / mtime）は読み取りに使う保持 fd の `fstat` から採り、
後からパスを走査しない。入口はバイト分割の先頭、ZIP の最終巻。`reopen()` は既存 source とこの
スナップショットを共有し、新しい `open(url:)` はその時点の巻を組み立てる。単独巻・symlink の入口・
Data / ByteSource・StuffIt 固有の分割・`.cue` は nil。`fileName(forVolumeAt:count:)` は出力巻数を受け取り、
ZIP の `count - 1` だけを元の最終巻名にし、それ以外は番号付き巻名（既存巻の綴りを保持）を返す。
I/O なしの `parse(fileName:)` は正の番号を 0 始まりに変換し、巻数不明の `.zip` / `.zipx` は index -1 を返す。
numbered の桁幅、ZIP の大小文字と桁あふれの規則は既存 reader と共有し、検出・読取・既定上限 128 は変えない。

pbzx（2026-09-20）の実装入力は macOS 27.2 の `pkgbuild` / `xar` 出力の黒箱計測（xz CLI と bsdtar で
chunk 構造を確定）と既存 XZ / cpio reader だけで、Apple の文書も第三者の pbzx 実装・記事も参照して
いない。tar の GNU sparse（2026-09-20）は libarchive `tar(5)`（BSD-2-Clause）の散文と
`bsdtar --format pax` 出力の黒箱観察を入力とし、GNU tar manual（GFDL）と実装 source は参照していない。
PE prefix 内 CAB は既存 MS-CAB 実装の署名判定を SFX 走査へ広げたもの。
[pbzx](verification/2026-09-20-pbzx.md)、[tar sparse](verification/2026-09-20-tar-sparse.md)。

7z x86 BCJ / ARM64 filter の符号境界の修正（2026-09-20）は、KaitoKit 自身のコードと 7zz 26.03 の
`-m1=Copy -mhc=off` 出力から推定した折り返し規則だけを入力とし、filter 実装ソースは開いていない。
[2026-09-20 の修正記録](verification/2026-09-20-sevenzip-bcj-large-payload.md)。

RAR 関連 source file ごとの実装入力は次のとおり。表の「black-box」は生成物と展開結果だけを
指し、実行ファイルの source は含まない。

| source file | 参照した仕様・挙動 |
|---|---|
| `Sources/KaitoKit/Formats/FormatDetector.swift`・`Formats/RAR/RARSignatureScanner.swift` | RAR4 signature は bitplane/rar-research、RAR5 signature は RARLab technote。SFX の探索上限は task 要件 |
| `Sources/KaitoKit/Formats/RAR/RAR4Reader.swift`・`RAR4VolumeParser.swift`・`RAR4EntryPublisher.swift`・`RAR4Structures.swift`・`RARSolidCoordinator.swift`(2026-09-29 に RAR5 版を generic 化し RAR4 と共有)・`RAR4SolidDecoding.swift`(`RAR4Reader.swift` から分離) | bitplane/rar-research の RAR 1.5-4.x note、BSD-2 libarchive `archive_read_support_format_rar.c` の header traversal / optional-field order / Unicode name / timestamp の挙動だけ、RAR 7.23 black-box |
| `Sources/KaitoKit/Formats/RAR/RAR13Reader.swift`・`RAR13Crypto.swift`・`RAR13VolumeLocator.swift` | bitplane/rar-research の RAR13_FORMAT_SPECIFICATION、RAR 1.402 実書庫と UNRAR 7.23 展開の black-box vector。main header のみの solid 指定、旧暗号、packed / stored comment、`RSFX` と MZ 画像サイズによる SFX 検出、old `.r00` の payload 連結も実書庫で確認 |
| `Sources/KaitoKit/Codecs/RAR/RAR15Decoder.swift` | bitplane/rar-research の RAR13_FORMAT_SPECIFICATION §6、RAR 1.54 実書庫と UNRAR 7.23 展開の black-box vector、独自 encoder が生成し UNRAR で検証した fixture。第三者 decoder source は不使用 |
| `Sources/KaitoKit/Codecs/RAR/RAR29Decoder.swift`・`RAR3FilterToken.swift` | bitplane/rar-research §§18-20、同 libarchive RAR4 file の block/table transition・match・RAR3 standard-filter 挙動だけ、RAR 3.00 生成物と RAR 7.23 展開の black-box vector |
| `Sources/KaitoKit/Codecs/PPMd/VariantH/RARPPMdRangeDecoder.swift` | bitplane/rar-research の RAR PPMd range-coder note、public-domain LZMA SDK PPMd7 model contract、RAR black-box vector |
| `Sources/KaitoKit/Codecs/PPMd/VariantH/PPMd7Decoder.swift`・`PPMd7RangeDecoding.swift`・`SevenZipPPMdRangeDecoder.swift` | public-domain LZMA SDK `C/Ppmd7.c` / `C/Ppmd7.h` / `C/Ppmd7Dec.c`、Shkarin PPMd var.H description |
| `Sources/KaitoKit/Codecs/PPMd/VariantH/PPMd7Model.swift` | 同じ public-domain LZMA SDK / Shkarin var.H。RAR 固有 container / LZ source は不使用 |
| `Sources/KaitoKit/Codecs/PPMd/VariantH/PPMd7Suballocator.swift` | public-domain LZMA SDK `C/Ppmd7.c` / `C/Ppmd7.h` の allocator contract |
| `Sources/KaitoKit/Formats/RAR/RAR5Reader.swift`・`RAR5VolumeParser.swift`・`RAR5EntryPublisher.swift`・`RARSolidCoordinator.swift`(RAR4 と共有) | RAR5 の sole external format-specific source である RARLab technote、task orchestrator の clean-room 要件、RAR 7.23 black-box vector |
| `Sources/KaitoKit/Formats/RAR/RAR5Structures.swift` | RARLab technote の header / flags / compression-info / extra-record layout のみ |
| `Sources/KaitoKit/Codecs/RAR/RAR5Decoder.swift` | RARLab technote、task orchestrator 供給の clean-room LZ grammar、RAR 7.23 black-box vector。第三者 decoder source は不使用 |
| `Sources/KaitoKit/Codecs/RAR/RARStandardFilters.swift` | RAR5 部分は technote + orchestrator 要件 + 既存 KaitoKit BCJ / Delta + black-box vector。RAR3 部分は bitplane note、libarchive RAR4 の挙動 / fingerprint、XZ Utils 0BSD IA-64 branch encoding 解説 |
| `Sources/KaitoKit/Formats/RAR/RAR3Crypto.swift`・`RAR5Crypto.swift`・`RARAESCBCByteSource.swift`（旧 `RARCrypto.swift`）と `Core/CommonCryptoPrimitives.swift`・`Core/ConstantTime.swift` | RAR5 は technote、RAR3 は bitplane note、汎用暗号は RFC 8018 / FIPS 197 / NIST SP 800-38A、RAR 7.23 black-box vector |
| `Sources/KaitoKit/Core/Blake2.swift`（旧 `Formats/RAR/Blake2.swift`） | RFC 7693、BLAKE2 paper / official CC0 vector、technote の BLAKE2sp record |
| `Sources/KaitoKit/Formats/RAR/RAR5Integrity.swift` | technote の CRC / BLAKE2sp / HashMAC field と RFC 7693。archive decoder source は不使用 |
| `Sources/KaitoKit/Formats/RAR/RARVolumeLocator.swift` | RAR5 numbering / header envelope は technote、RAR4 old/new naming は bitplane note、same-directory / dirfd / volume-limit は task の安全要件 |
| `Sources/KaitoKit/Reader/SplitVolumeSet.swift` | 7-Zip `-v` の公開ユーザーマニュアル（ソース不参照）、7zz 26.03 のブラックボックス観察（バイト連結一致、`.999` → `.1000`、欠番停止、stale 巻許容）、公開仕様 LZMA SDK `7zFormat.txt` の start header。XADMaster / 7-Zip のソース参照・移植なし |
| `Sources/KaitoKit/Core/ConcatenatedByteSource.swift` / `Core/FileByteSource.swift` の DirectoryAnchor helper | KaitoKit 自身の既存 RAR 巻連結・openat / fstat / dev-ino 検証を形式非依存に移設。第三者ソース不使用 |
| `Sources/KaitoKit/Reader/ArchiveReader.swift` | 既存 KaitoKit reader API と task の dispatch / reopen / password 要件。RAR grammar の外部 source は不使用 |
| `Sources/KaitoKit/Reader/EntryStream.swift` | 既存 streaming / CRC 基盤と task の unknown-size / completion / limit 要件。RAR grammar の外部 source は不使用 |
| `Sources/KaitoKit/Reader/Extractor.swift` | 既存 dirfd-based extraction と task の redirection failure semantics。RAR grammar の外部 source は不使用 |
| `Sources/KaitoKit/Core/ReadLimits.swift` | task の dictionary / volume / metadata / archive-header KDF work の resource-limit 要件のみ |
| `Sources/kaito/main.swift`・`Sources/kaito/Commands/` | task の list / SHA / benchmark harness 要件と CryptoKit incremental SHA API のみ |

LHA 関連 source file ごとの最終的な実装入力は次のとおり。`lha` / liblhasa は生成物と公開 API の
入出力だけを black-box oracle として使い、実装 source から得た詳細は含めない。

| source file | 参照した仕様・挙動 |
|---|---|
| `Sources/KaitoKit/Formats/FormatDetector.swift`・`Formats/LHA/LHASignatureScanner.swift` | LHa for UNIX `header.doc.md` の level 0〜3 common prefix / size layout、供給 bitstream、task の LHA detection / bounded SFX 要件 |
| `Sources/KaitoKit/Reader/ArchiveReader.swift` | 既存 `FormatReader` dispatch と task の LHA reader integration 要件 |
| `Sources/kaito/main.swift`・`Sources/kaito/Commands/` | 既存 list output と task の LHA method / header-level 表示要件 |
| `Sources/KaitoKit/Formats/LHA/LHAHeaderParser.swift`・`LHAExtendedHeader.swift` | LHa for UNIX `header.doc.md` と公開 README の header / extension note、task の 0x40〜0x46 要件、供給された unusual / malformed bitstream と lhasa black-box listing。互換性追補の level 3、OS-9 LHA 2.01 が raw creator ID に 0x4B (OS/68K marker) を記録する level-2 size、名前、日時、限定的な EOF 挙動はこの組合せから検証 |
| `Sources/KaitoKit/Formats/LHA/LHAReader.swift` | 既存 `FormatReader` / `EntryStream` API、task の method dispatch / independent-member 要件、MacBinary / MacBinary II standard proposals、供給 bitstream と lhasa black-box 出力 |
| `Sources/KaitoKit/Codecs/LHA/LHAStaticHuffmanDecoder.swift`・`LHAStaticHuffmanTable.swift`・`LHAStaticBitCursor.swift`（旧 `LZSStaticHuffmanDecoder.swift`） | task の pt-len / c-len / position grammar、LHa method parameter、Haruhiko Okumura の public-domain static-Huffman description、ARJ/ar002 `read_pt_len` の search-result snippet (zero-run grammar の曖昧さだけ)、LHX は Lhasa `lha.1` と black-box candidate parsing、LHArk は Jason Summers の公開 format note、供給 bitstream と lhasa black-box 出力 |
| `Sources/KaitoKit/Codecs/LHA/LZHUFDecoder.swift` | task の 314-symbol / fixed-position 要件、LHa / Lhasa の LZHUF format note、Okumura の公開 LZHUF 解説、CiderPress2 の LZHUF format note、Debian `lzhuf.c` の search-result snippet (64-symbol prefix-length distribution)、liblhasa public raw-decoder API の black-box vector |
| `Sources/KaitoKit/Codecs/LHA/LArcDecoder.swift` | task の LArc parameters、LHa / Lhasa の LArc format note、Okumura の公開 LZSS 解説、LHa `larc.c` / `delharc` の search-result snippet (token / seed semantics)、liblhasa public raw-decoder API の black-box vector |
| `Sources/KaitoKit/Codecs/OkumuraLZSSSeeds.swift`(2026-09-29、旧 `LArcDecoder.initializeLZ5Window` と `LZHUFDecoder` の位置符号長) | 上の二行と同じ。`Codecs/StuffIt/StuffItLZAH.swift` も利用者の 2026-09-29 の決定でこれを共有する(StuffIt provenance map の注記を参照) |
| `Sources/KaitoKit/Formats/LHA/MacBinaryDataForkDecompressor.swift`・`Formats/MacEnvelope/MacBinaryHeader.swift`（旧 `Codecs/LHA/`） | MacBinary / MacBinary II standard proposals、供給された MacLHA bitstream、installed lhasa の black-box data-fork 出力。LHA CRC contract は既存 `CRC16` / `EntryStream` |
| `Sources/KaitoKit/Codecs/LZWindowCopy.swift`（旧 `Codecs/LHA/LHABoundedWindow.swift`） | task の shared bounded-copy requirement と既存 KaitoKit ring-window contract |
| `Sources/KaitoKit/Codecs/LHA/LHAPackedInputStorage.swift` / `Sources/KaitoKit/Core/BitReader.swift` | task / §11 の one-allocation raw-input と sentinel 方針、既存 MSB-first reader contract |
| `Sources/KaitoKit/Core/CRC16.swift` / `Sources/KaitoKit/Reader/EntryStream.swift` | LHa header CRC polynomial / member CRC contract と既存 streaming completion path |

指定資料だけでは `-lh1-` の固定 position code の詳細が不足したため、追加の format description
として CiderPress2 の LZHUF note を参照し、検索結果が自動表示した Debian `lzhuf.c` の短い
snippet で 64-symbol prefix-length distribution を確認した。これは task で列挙された参照集合
からの明示的な deviation である。file 自体は開かずコードも転記せず、実装結果は liblhasa の
black-box vector で独立に確認した。

調査中、検索結果画面に LHa for UNIX `larc.c`、`delharc`、libarchive の LHA 実装、
ARJ/ar002 `read_pt_len`、Debian `lzhuf.c`、および Lhasa `ext_header.c` の 0x41 field 名の短い
snippet が自動表示された。`larc.c` / `delharc` の token / seed semantics、`read_pt_len` の
zero-run grammar、`lzhuf.c` の position prefix-length distribution は曖昧さの解消に参照した。
各 file 自体は開かずコードは転記しておらず、該当 semantics は公開文書と installed lhasa /
liblhasa の black-box vector で独立に確認した。libarchive と Lhasa の snippet は実装入力に
せず、header edge case / 0x41 field は一次文書と black-box で確認した。XADMaster と
The Unarchiver の implementation source は開いていない。

今回の LHA 互換性追補を調査中、公式 Lhasa implementation source を誤って開いた。その source から
得た detail と citation はすべて実装と文書から除去し、該当部分を許可資料と black-box vector だけで
再導出した。追補で最終的に用いた新しい入力は Lhasa の利用者向け `lha.1`、Jason Summers の公開
LHArk format note、MacBinary / MacBinary II standard proposals、供給された bitstream、および installed lhasa の
black-box 出力だけである。`-lhx-` の 1 MiB dictionary は `lha.1` から得て、文書にない position-table
count は候補を black-box parsing し、5-bit count だけが完全な canonical tree と oracle と同一の出力を
与えることから独立に決定した。`-pm2-` は許可資料だけでは復号 grammar が足りないため、実装せず
`unsupportedMethod` のままとした。誤って開いた source に由来する detail は現在の実装に残していない。

`unrar` は source を参照せず executable oracle として試したが、この環境では引数なしでも停止したため、
M3 の実差分では RAR 7.23 の `rar p -inul` を使用した。

2026-09-07 の RAR / LHA format-compatibility / robustness review で追加した実装入力は、
供給された review 報告と clean-room 要件、既存の許可済み資料、RAR 7.23 / installed lhasa の
black-box 入出力だけである。新たな第三者 decoder source は参照していない。固定テストに追加した
`Tests/Fixtures/rar4/libarchive_*.rar.b64` は libarchive test suite の BSD-2-Clause フィクスチャ、
`Tests/Fixtures/lha/lh{4,6,7}-small.lzh.b64` は ISC フィクスチャであり、`Tests/Fixtures/NOTICE` に記録する。

2026-09-09 の incident 開示。この日の作業 session では、cooViewer 側の XADMaster fork にある
RAR4 solid entry の不具合を修正するため、`XADRAR30Handle.m` と `XADRARParser.m` を読み、
`XAD7ZipParser.m` に対して grep を実行した。加えて harness が session 開始時に `CSFileHandle.m` を
context へ挿入し、`CSMultiHandle.h` の method 一覧を参照した。これは LGPL である fork 側の
保守作業としては正当だが、§10 は KaitoKit について XADMaster source の参照を無条件に禁じる。
是正として、同一 session 内では KaitoKit の RAR3 / RAR4 復号領域
(`Formats/RAR/RAR4Reader.swift`、`Codecs/RAR/RAR29Decoder.swift`、
`Codecs/PPMd/VariantH/RARPPMdRangeDecoder.swift`、`Codecs/RAR/RARStandardFilters.swift`、および
RAR solid stream・filter 実行に触れる箇所)を変更しない。この session で行う XADMaster との
機能・性能比較は §10 どおり black-box 展開オラクル(実行ファイルの入出力)に限り、
XADMaster の source は KaitoKit の実装入力にしない。

2026-09-09 の incident 開示(2 件目)。ユーザーから The Unarchiver の対応形式一覧
(`code.google.com/archive/p/theunarchiver/wikis/SupportedFormats.wiki`)を参考資料として
提示された。当該ページは JavaScript で描画されるため本文を取得できず、Google Code Archive
の storage から取得を試みた際、誤って `source-archive.zip`(The Unarchiver の全 source、
50,905,501 byte)を `/tmp/uawiki.out` へダウンロードした。ダウンロード直後に
`head -c 300` の出力として ZIP の先頭 —— central directory のパス断片
(`theunarchiver/UniversalDetector/UniversalDetector.m` 等の名前)と圧縮済み byte 列 —— が
端末に表示された。**source file を展開・閲覧しておらず、内容は読んでいない。**
発見と同時に当該ファイルを削除した。形式一覧はその後、prose の documentation
(`theunarchiver.com` および GitHub wiki mirror `mietek/theunarchiver`)から取得しており、
source を実装入力にしていない。是正として、以後 The Unarchiver 関連の URL を取得する際は
prose ページであることを確認し、`source-archive` を含む URL は取得しない。

**Apple Archive・LZFSE・ASAR・framed Snappy の出自（2026-12-01、0.24.0）。** 4 形式の reader は、外部の AI agent が
PR #98 で書いた実装を元にしている。PR #98 は Snappy の 2 文書（`format_description.txt`・`framing_format.txt`）の
ほかに実装入力を記録しておらず、元の作者が何を参照したかは確かめられない（同じ PR は、削除した形式で GPL の実装を
参照元に挙げていた）。修正 branch（`fix/format-review-2026-12`）の実装者が読んだ資料は下表のとおりで、GPL / LGPL の
実装（XADMaster、The Unarchiver を含む）は開いていない。review では残した code に GPL 由来の識別子や構造は
見つからず、指摘のあった部分（Snappy の block decoder、ASAR の link 変換・走査・header 検査、LZFSE の終端検出、
Apple Archive の CKS・DAT の共有・上限・検出）は書き直した。それ以外の元の code に残る出自の不確かさは、
2026-12-01 の利用者の判断（この 4 形式は出荷し、出自を示せない同じ PR の 2 形式は削除する）で受け入れた。
経緯と再着手の条件は [検証記録](verification/2026-12-01-format-review.md)。

| 形式 | 修正時に読んだ資料 | 性質 | 独立した oracle |
|---|---|---|---|
| Apple Archive | macOS SDK の公開 header（AppleArchive/AADefs.h・AAByteStream.h・AAFlagSet.h）、AppleArchive.framework（§6 の裁定 7）、`aa(1)` の man page | Apple の公開 header と system framework | `/usr/bin/aa`（archive / manifest）、`/usr/bin/cksum`、AppleArchive.framework の encoder（重複除去 flag） |
| LZFSE | Apple Compression（`COMPRESSION_LZFSE`、黒箱）。終端検出の block header 長は LZFSE 参照実装 github.com/lzfse/lzfse の `lzfse_internal.h` の定義 | system framework、BSD-3-Clause | Apple Compression の encoder、`compression_tool` |
| Electron ASAR | @electron/asar（MIT）の README と `src/filesystem.ts`・`src/asar.ts` の書き方（link の値は root 相対）、Electron（MIT）の `shell/common/asar/archive.cc` と Chromium（BSD）の `base/json/json_reader.h`（入れ子の上限 200）、Chromium Pickle の配置 | MIT / BSD のソースと文書 | @electron/asar 4.3.4 の `asar pack` / `asar extract` |
| framed Snappy | Google Snappy（BSD-3-Clause）の `format_description.txt` と `framing_format.txt`、RFC 3720（CRC-32C の既知値） | 公開仕様 | snzip 1.0.5（BSD-2-Clause）の `-t framing2` |

> **Provenance of Apple Archive, LZFSE, ASAR and framed Snappy (2026-12-01, 0.24.0).** These readers are based
> on code that an external AI agent wrote in PR #98. That PR recorded no implementation inputs other than the
> two Snappy format documents, so its author's inputs cannot be attested (the same PR named GPL code as the
> reference of a format that was later removed). The implementer of the fix branch read only the material in
> the table above and opened no GPL / LGPL source. The review found no GPL-derived identifiers or structure in
> the retained code, and the parts with findings were rewritten (the Snappy block decoder, ASAR link conversion,
> walk and header checks, LZFSE end detection, and Apple Archive CKS, DAT sharing, limits and detection). The
> residual provenance risk of the remaining original code was accepted by the owner's rulings of 2026-12-01:
> these four formats ship, and the two formats of the same PR without provenance were removed.

## 11. 実装記録(2026-09-06〜13)

- StuffIt slice 8（2026-09-13、bd `cooViewer-gu28.8`）: `.file` で末尾 2 成分が
  `..namedfork/rsrc` の entry は data ファイルの resource fork に streaming で書く。
  parent dirfd と `fstatat(AT_SYMLINK_NOFOLLOW)` で対象を検査し、未存在時だけ
  `openat(O_CREAT|O_EXCL|O_NOFOLLOW)` で空 data ファイルを作る。symlink / directory は拒否し、
  上書き禁止時は `O_TRUNC` 前に fork の `fstat.st_size` を検査する。属性と抽出 provenance は
  data inode に帰属させ、通常ファイルの検証後 `renameat` は変更しない。
  CLI は `extractionOrder()` の順（data / hardlink → resource → 深い directory）に展開する。
  classic / SIT5 の `name` は reader で `pathComponents` を結合した完全な相対パスとし、
  一覧・Compat・展開へ同じ親階層を渡す。Extractor に書庫形式ごとの path 分岐は持たせない。
  書庫の判定が Shift_JIS で CP932 から単名 fallback へ落ちた名だけ CoreFoundation の
  MacJapanese decode を試す。厳密 UTF-8 と CP932 の成功結果、SITX の名前処理は維持する。
  0xFF の U+2026 に付く round-trip 私用タグ U+F87F は除く。公開 API・codec・容器 parser・暗号は変更しない。
  全 1,046 tests（41 skip、失敗 0）、警告 0。指定 3 書庫は抽出失敗 0、90 data / 84 resource の SHA が一致し、
  `compare.py` は変更前と同じ mismatch 0。検証結果と実装入力は
  [slice 8 検証記録](verification/2026-09-13-stuffit-slice8.md) に記載する。

- StuffIt slice 7（2026-09-13、bd `cooViewer-gu28.7`）: compression 7 の mode 0 / 色 baseline mode 1 /
  baseline・progressive mode 2 を追加した。整数分布の重複アドレス、更新順、i16、符号付き切捨て、
  SCALE、MCU hint、component slot、scan ごとの Huffman snapshot と最終 byte を保持する。
  統計と係数は固定長ポインタ。baseline / mode 1 の近傍は二行、progressive の量子化係数は
  `maxJPEGBlocks` 以下の全 plane、出力は MCU 行／scan と 255 バイト以下の tail chunk に分ける。
  入力・出力は `maxEntrySize`、係数ブロック数は新設 `ReadLimits.maxJPEGBlocks`（既定 2,097,152）で制限する。
  24 MP の 4:4:4 と 48 MP の 4:2:0 はともに 1,125,000 ブロックで、この既定値に収まる。
  progressive の量子化係数 plane は最大 512 MiB で、既存 `maxDictionarySize` 既定 1 GiB の資源方針の範囲内。
  入力不足は `truncated`、構造の破損は `malformed`、未対応 profile は `unsupportedMethod` として entry 単位で伝える。
  JPEG の key-6 digest は圧縮入力、単層暗号では verifier・IV/salt を除く暗号文で検証する。
  コーパス 292 本は 280 一致・参照と同じ 12 拒否・差分 0。歴史的 Root recovery 例の制約、
  性能・ASan・関数別固定値は [slice 7 検証記録](verification/2026-09-13-stuffit-slice7.md)。

- StuffIt slice 6（2026-09-13、bd `cooViewer-gu28.6`）: continuing-MD5（256 round）、
  2 バイト verifier、CFB / RC4 と複数 key-4 の逆順復号を framed 入力の直後に追加した。
  coordinator は鍵を保持し、password 変更時だけ破棄する。catalog は open 時に password を解決し、
  データ・暗号化補助 stream は列挙後の取得時に復号する。MZ `.exe` は classic の初回 entry CRC、
  StuffIt 5 の archive header CRC、StuffIt X の Root header 走査に通る最初の候補へ rebase する。
  全 1,034 tests（40 skip、失敗 0）、build / test / release の警告 0。
  `.exe` 21 本は全 fork 一致、暗号 `.sitx` は 15 本完全一致・DES 2009 の JPEG 一つだけ未対応。
  40 暗号要素は 38 CRC・catalog 圧縮入力・JPEG 圧縮入力の照合で検証した。
  受理鍵長・SFX 上限・試験結果は [検証記録](verification/2026-09-13-stuffit-slice6.md) を参照。

- StuffIt slice 5（2026-09-13、bd `cooViewer-gu28.5`）: 共通 Huffman 木に MSB/LSB 各 10 bit の
  固定長一次表と元の木への fallback を追加した。既存の符号割当・不安定 partition・明示木を保ち、
  節点の 32 bit 化で既存のメモリ予算に収めた。method 13 は所有者が保持する木のポインタだけを
  値として選択する。bit reader はゼロ詰め先読みと実消費を分離し、入力切れ・未定義の枝・I/O
  エラーの優先順、byte 境界を維持する。Arsenic は商と頻度更新を保って正規化の bit 読み出しを
  まとめ、Cyanide は大きい model を 4 slot ずつ判定する。Arsenic の累積表・SIMD 二分探索、
  Cyanide の累積表・逆向き走査は実測で退行したため撤回した。MTF は旧ループも既に 1 回の
  memmove へ変換されており、効果のない書換えを残していない。250 書庫の 10,679 行、敵対的入力
  7,086 件を変更前 release・変更後 release・変更後 ASan で照合し相違 0。
  A/A 床・変更ごとの A/B・最終性能・profile は
  [検証記録](verification/2026-09-13-stuffit-slice5.md) に記載。

- StuffIt X slice 4（2026-09-13、bd `cooViewer-gu28.4`）: Brimstone の A / D / F と placeholder、
  binary / escape estimator、exclusion、rescale、promotion、allocator 枯渇時の restart を実装した。
  arena は 12 バイト unit・38 クラス・gap の両端・LIFO と split / grow / shrink を再現する。
  model restart は range coder を初期化しない。9 vector の出力と記録されたモデルイベント数が一致した。
  Iron は宣言指数を読み捨て、Ch.42 の native 固定上限 `(64,64,256)` を使用する。
  二重 binary weight は別々に更新し、ST4 の alias は direct entry の可変 cursor を共有する。
  空 raw block の継続、N×6 と ST4 の 23 bit 制限、確率 shift 1〜31 を検査する。
  English と x86 は要素全体に適用する。English の中間長が未知の場合、各 codec の終端まで復号する。
  x86 は六バイト lookahead と、Ch.38 の `2×入力長+16` の補正作業上限を採用する。
  catalog を含む CC0 対象 20 書庫、JPEG を含む 2 書庫の対応 fork、SMSSender の全 95 entry が一致した。
  perf 5 本の全 fork は stream CRC が一致。展開後 SHA 不在の 18 fork は CRC 検証と区別する。
  残る暗号・recovery・JPEG・Iron version 1・その他の前処理は未対応。
  [検証記録](verification/2026-09-13-stuffit-slice4.md) に native と旧 vector の相違、支給 compare.py の
  圧縮書庫 SHA / 展開後 SHA の不整合、全体テストと実書庫の検証結果を記載する。

- StuffIt X slice 3（2026-09-13、bd `cooViewer-gu28.3`）: 全要素の索引後に catalog・親 ID・
  fork slot・同一区間の複数 owner を解決する。二列の framed block は区間索引で連結し、
  codec の状態は frame を跨いで継続する。catalog と stream 終端で CRC-32/MD5 を照合する。
  UTF-8 名、key 10 の整列、type 9 の comment catalog、非公開 kind 3 の実長を扱う。
  未圧縮と codec 1/2/3/4/5、Deflate window 10〜25・50 距離 symbol を実装した。
  未対応 payload は entry の読み取りで失敗する。未対応 catalog は名前を復元できないため
  open 自体が unsupportedMethod となる。支給実書庫は全て Brimstone catalog または
  Root recovery を持つため、通常 open/list の互換性は後続 slice の範囲。
  Cyanide は依頼仕様の是正に従い n=0〜255 を受理する。n=255 の群分割は
  `2,4,8,16,32,64,129`、M1FFN の list は 256 entry のままとし、実際の rank が
  256 以上の場合だけ `malformed("StuffIt X Cyanide rank")` を返す。
  perf 5 本で以前拒否した Cyanide 31 + 53 + 2 + 1 + 1 = 88 fork を復元し、stream CRC が一致した。
  支給 SHA がある Cyanide 70 fork も一致。resource 16 fork と MacBinary 包み内の展開内容 2 fork は
  展開後 SHA が未収録のため CRC 検証までとする。Darkhorse 1 fork を加えた SHA 一致は 71、mismatch 0。
  Brimstone catalog の未対応は維持し、根拠とコマンドを
  [検証記録](verification/2026-09-13-stuffit-slice3.md) に記載した。

- StuffIt slice 2（2026-09-13、bd `cooViewer-gu28.2`）: LZAH（5）、fixed Huffman + PackBits（6）、
  MW（8）、installer（14）を追加した。履歴と辞書は fork ごとの固定ポインタとし、出力は逐次返す。
  LZAH の葉順・等重み交換・rescale、MW の pair 展開と幅上限、installer の不安定 partition と
  木記述の 16 段上限、method 6 の部分翻訳表の fork 単位寿命を検証する。
  書庫自身の resource map は宣言された type-list offset に従い、`MKey` / `SitC` の ID 0 を読む。
  StuffIt 5 の archive hash と fork 鍵、classic の padding を保持し、password 設定後に
  復号 source → codec → 従来の CRC の順で読む。復号 source は Mutex 内の cursor を使い、
  任意位置への巻戻しでは初期鍵から再生する。password の文字コードは UTF-8 bytes。
  書庫コメントは reader の `archiveComment` と最初の entry の metadata に公開する。
  長さ 8 の classic password の 1 block 互換経路と、StuffIt 7 の空 fork に鍵があるケースは
  実コーパスから確認した。未記述の classic flag `0x10` は平文 codec に渡さない。
  全 977 tests（38 skip、失敗 0）、StuffIt 51 tests、コンパイラ警告 0。
  CC0 は 145 match / 71 既知非対応 / mismatch 0、暗号化 35 書庫の全 fork が平文版と一致した。
  検証件数、全 CC0 比較、go オラクルの制約、指定コマンドは
  [検証記録](verification/2026-09-13-stuffit-slice2.md) にまとめる。

- StuffIt slice 1（2026-09-13、bd `cooViewer-gu28.1`）: classic / StuffIt 5 の容器と
  method 0/1/2/3/13/15 を追加した。ヘッダ CRC・fork 範囲・directory 関係を検証し、
  data/resource を独立 entry として公開する。MacBinary / AppleSingle は data fork を
  rebased・bounded source で提示し、BinHex は上限付きメモリに復号する。
  書庫自身の resource fork は後続 slice 用に保持する。LHA の MacBinary 検査は変更しない。
  LZW・Huffman 木・method 13 history・Arsenic の arithmetic / MTF / BWT は固定ポインタで
  処理し、出力は呼出し元へ逐次書き込む。BWT の last column と置換表だけ block ごとに保持する。
  固定 vector は対象 method の実数に合わせて 11 本、CC0 fixture は 26 本。
  全 956 tests（38 skip）が成功、build の警告 0。CC0 は 110 match、既知非対応 106、
  mismatch / name_diff は 0。全 fork 1,014 行と ASan の 30 tests も成功した。
  詳細・オラクルとの比較・CRC 不一致の外部標本は [検証記録](verification/2026-09-13-stuffit-slice1.md)。

> StuffIt slice 1 adds classic and StuffIt 5 containers, methods 0/1/2/3/13/15, and independent
> data/resource entries with header CRC, extent and directory validation. MacBinary and AppleSingle
> expose bounded rebased data forks; BinHex decodes within the memory limit. The archive's own
> resource fork is retained for the next slice, without changing LHA's MacBinary handling.
> LZW, Huffman, method 13 history and Arsenic arithmetic/MTF/BWT use pointer storage in hot loops;
> output goes directly to the caller, with only BWT work retained per block. Tests fix all eleven
> applicable vectors and twenty-six CC0 archives. See the verification record for observations,
> oracle comparisons and the external sample with a damaged resource-fork CRC.


- ZIP PPMd var.I 復号ループ（2026-09-12、bd `cooViewer-2weq`）: mask・確率表・非マスク状態を
  model 所有の固定長ポインタにし、再初期化は既存領域への更新、最大 16 要素の pending は
  呼出しごとの局所領域にした。state の 6 バイト検査と stats の全配列検査を再利用し、
  検証範囲内だけを unchecked load / store で扱う。添字上限・失敗条件・エラー文言を維持する。
  着手前の profile では排他チェックが約 13%、Array の CoW 一意性判定が約 2.6% を占めており、
  対象はこの 3 点だけでアルゴリズムは変えていない。是正後 `swift_beginAccess` は約 1.8% に下がった。
  新旧の release を交互 5 巡（各 3 回）で比べた各巡 B/A 比の中央値は、
  big.zip（Swift source 3,768,058 バイト、o=8 mem=64m）が 442.707 → 284.905 ms で **0.6436**、
  mixed.zip（PNG 連結 3,000,000 バイト、o=16 mem=256m）が 5147.709 → 1283.218 ms で **0.2507**。
  A/A ノイズ床はそれぞれ 1.0016 と 0.9980 で、改善はその 20〜40 倍ある。
  高 order × 非圧縮向きデータの方が改善幅が大きく、`7zz` との比は約 3.3 倍 / 約 9 倍から
  約 2 倍 / 約 2.3 倍に縮んだ。926 tests・38 skip・失敗 0、警告 0。
  正常書庫の全 SHA 行が一致し、敵対的入力 3,516 件の
  `(終了コード, stdout, stderr 先頭行)` も新旧で完全一致、ASan でも所見 0。
  検査の等価性、初期化失敗時の解放、実測全値は [検証記録](verification/2026-09-12-ppmd-vari-perf.md) を参照。

> ZIP PPMd var.I hot loop (2026-09-12, bd cooViewer-2weq): fixed model-owned pointer buffers replace
> mutable arrays, mask resets reuse storage, and each successor/reduce-order call uses its own temporary
> stack of at most 16 offsets. Checked six-byte states and complete stats ranges cover every unchecked
> access; bounds, failure conditions and error messages are preserved. Before the change, exclusivity
> checks took about 13% of profile leaves and array CoW checks 2.6%; only those three causes were
> addressed and the algorithm is unchanged. Five alternating A/B rounds of three extractions give median
> paired B/A ratios of 0.6436 for big.zip (Swift source, order 8, 64 MB: 442.707 to 284.905 ms) and
> 0.2507 for mixed.zip (concatenated PNG, order 16, 256 MB: 5147.709 to 1283.218 ms), against A/A floors
> of 1.0016 and 0.9980. High-order incompressible data gains the most. All 926 tests passed with 38 skips
> and no compiler warnings. SHA output matched on every archive, 3,516 hostile inputs produced identical
> exit codes, stdout and first stderr lines on both binaries, and ASan reported nothing.
> See the verification record.

- Zstandard（2026-09-12、bd `cooViewer-c1vj.3`）: `Codecs/Zstd/` の 7 ファイルに、FSE、
  Huffman、前向き byte / 逆向き bit reader、XXH64、frame / block / sequence、Decompressor を実装。
  ヘッダの先読みは 4 KiB とし、本文は先読みの残りを消費後、残り要求が 4 KiB 以上なら直接まとめて読む。
  履歴は空の配列から実出力に比例して伸ばし、保持上限に達したらリングとして更新する。
  保持上限は content size が既知なら `min(windowSize, max(1, contentSize))`、不明なら宣言 window。
  既知の全出力より古いバイトを参照できないという LZMA の retainedDictionarySize と同じ根拠である。
  宣言 window は従来どおり maxDictionarySize（既定 1 GiB）で検証し、block 上限・match 距離にも使う。
  圧縮 block / literals の scratch は frame ごとに遅延確保し、初回は `min(block 上限, max(4 KiB, 要求))`、
  以後は必要時だけ倍増する（各最大 128 KiB）。block の前 8 byte と有効データ直後の 32 byte だけを
  padding として初期化し、raw literals は block 内を直接参照、RLE / Huffman literals は再利用領域に復号する。
  出力には書込み専用の 32 byte 余白を設け、有効 byte だけを履歴・返却値・XXH64 の対象とする。
  sequence は 8 byte の FSE cell と境界付きの逆向き word reader で実行し、各コピー前に長さ・距離を検査する。
  Huffman は frame 所有の 2 byte cell 表を rank ごとに埋め、重みと集計領域も再利用する。
  pair 表は同じ表での累計復号記号数が校正済みの閾値 32,768 に達した時だけ構築し、新表で無効化する。
  1 / 4 stream の復号は残り bit 数と出力余地の両方で batch 長を制限し、同じ padded reader で終端を厳密検証する。
  raw block は出力 storage へ直接読み、RLE block は同じ領域を直接埋める。
  block は実 byte の view を返し、Decompressor が全 byte を消費するまで frame を保持する。
  次 block の復号・storage の再配置・frame 解放は消費後だけ行う。最終サイズと checksum は view 返却前に検証し、
  XXH64 は同じ算術で view を読み取る。空 block は出力領域を確保せず、raw/RLE の既知サイズは確保前に検証する。
  skip の挙動を保ちつつ一覧の先読み破棄量を抑える。[P11 検証記録](verification/2026-09-26-zstd-p11.md)。
  `.zst`・圧縮 tar・RPM cpio・ZIP method 93 と CLI / Compat の表示名を接続した。
  全 frame の宣言サイズがあれば合計を entry に公開し、欠落があれば nil とする。
  fixture 46 件は決定的 text / binary / random / repetitive / empty / one byte、level 1/3/9/19/22、
  checksum / content size の有無、thread / rsyncable / long、連結・skippable、辞書拒否、tar・ZIP・RPM。
  80 通りの実行時 matrix と 7zz の第二オラクルも備える。未対応は外部辞書（7z の zstd method は 2026-09-20 に対応）。
  件数・時間・コマンド・破損入力の受理範囲は [検証記録](verification/2026-09-12-zstd.md) に記録する。

> Zstandard (2026-09-12, bd cooViewer-c1vj.3): seven codec files implement bounded streaming decoding,
> FSE/Huffman, frame/block/sequence processing and XXH64. History grows with actual output up to a
> retained size of min(windowSize, contentSize) when the content size is known and the declared window
> otherwise, then updates as a ring; the declared window is still validated against maxDictionarySize and
> still bounds block size and match distance. Header lookahead is 4 KiB and bodies above that are read
> directly. Compressed-block and literal scratch is lazy and owned by each frame: it starts at the smaller
> of the block limit and max(4 KiB, first request), then doubles as needed, up to 128 KiB each. Only the
> 8-byte front pad and 32 bytes immediately after valid input are initialized as padding. Raw literals
> remain in the block; RLE and Huffman literals use reusable storage. Output has 32 write-only slack bytes;
> only valid bytes enter history, returned output and XXH64. Sequences use 8-byte FSE cells and a bounded
> backward word reader, checking lengths and distances before copying. Huffman builds rank ranges in reusable,
> frame-owned 2-byte cells, also reusing weights and rank workspace. Its pair table is built only when the
> current table's cumulative symbol count reaches the calibrated threshold of 32,768, and is invalidated by a new table.
> One- and four-stream batches are bounded by both remaining bits and output room, with exact tail checks on
> the same padded reader. Raw blocks are read directly into output storage, and RLE blocks fill that storage.
> Each block returns a view of its valid bytes. The Decompressor retains the frame until that view is fully
> consumed, before decoding another block, relocating storage or releasing the frame. Final size and checksum
> checks run before returning the view; XXH64 reads it using unchanged arithmetic. Empty blocks allocate no output
> storage, and known raw/RLE sizes are checked before allocation.
> Standalone and tar streams, RPM and ZIP 93 share the decoder. Known frame sizes are summed; any unknown size makes the entry size unknown.
> The corpus has 46 fixed fixtures plus a 80-case runtime matrix and a 7zz oracle.
> External dictionaries remain unsupported (the 7z zstd method was added on 2026-09-20); see the verification record for results.

- LZMA / LZMA2 matched literal の子確率先読み（2026-12-15）:
  literal-run の予測付き木では、確率 index の `0x100` / `0x200` がそれぞれ予測 0 / 1 を表す。
  予測と一致する子だけに次の予測 offset を付け、両 bit が 0 なら通常木を辿る。
  先読みは最初の 7 段に限定し、子の symbol ≤ 255、offset ≤ 512、合計 ≤ 767。
  最終段は現在値だけを更新する。plain の手展開・常時正規化・左右の一括 32 bit load は採用しない。
  M4 Max の 4 MiB 混合データで .lzma / XZ / 7z / ZIP の展開が約 4〜5% 改善。
  `LZMADecoderTests.testMatchedLiteralsWithSingleBitDifferencesAtEveryDepth` で外部生成列と照合する。

- LZMA / LZMA2 bit tree 先読み（2026-09-12、bd `cooViewer-r897`）:
  `decodeBit(probability:store:)` と旧 signature の薄い wrapper を分け、通常木・逆順木・
  plain literal 木で子二つの確率を先読みして復号 bit で選ぶ。子 node 2s / 2s+1 の address は
  bit 確定の 1 段前に判るので、probability の load が range / code の loop-carried 依存鎖から外れる。
  最終段は子を持たないので先読みせず、逆順木の深さ 0 は確率を load せず 0 を返す。
  算術、`normalize()`、direct bits、確率表の確保・配置、matched literal、
  literal-run の early exit、batch の呼出構造は変更していない。
  **literal 木は loop のまま残す。** 深さ 8 を手展開すると本体が大きくなり、
  book-solid.7z が実測で退行する（`@inline(__always)` のみで +31%、`@_transparent` を
  足しても +18%）。採用形に `@_transparent` は付けない。
  origin/main を A とした交互 5 巡（各 3 回）の各巡 B/A 比の中央値は次のとおり。

  | 変種 | book-solid.7z | book-tiff.7z |
  |---|---:|---:|
  | 採用形（literal は loop） | **0.8573**（−14.3%） | **0.8931**（−10.7%） |
  | literal 手展開 + `@_transparent` | 1.1791（+17.9%） | 0.8943（−10.6%） |
  | literal loop + `@_transparent` | 0.8637（−13.6%） | 0.8965（−10.4%） |
  | A/A ノイズ床 | 0.9982（0.9708〜1.0029） | 0.9999（0.9977〜1.0116） |

  4 変種の binary はすべて SHA-256 が異なり、両書庫の total digest は一致する。
  tiff は match symbol が約 97%、solid は literal が約 99% なので、
  match 側 tree が tiff を、literal tree が solid を支配する。両方を直す必要がある。
  先行の設計検討にあった「literal 木を loop に戻すと solid が +40% 遅くなる」という主張は、
  この 4 変種 A/B で**否定された**（実際には loop 形が solid の最速形だった）。
  同じ先行検討にある「手書き branchless 化 +5.4〜6.3%」「normalize の branchless 化
  tiff +7% / solid +55%」は今回再測していないため、確定した根拠としては扱わない。
  全値・digest・テスト件数は [検証記録](verification/2026-09-12-lzma-bit-tree.md) に記載した。

> LZMA / LZMA2 bit-tree preloading (2026-09-12, bd cooViewer-r897): split
> `decodeBit(probability:store:)` from a thin pointer wrapper and preload both children before
> each nonfinal stage in the forward, reverse and plain-literal trees. A child's address at
> 2s / 2s+1 is known one stage early, so the probability load leaves the loop-carried dependency
> chain on range/code. Final stages have no children and are not preloaded; the reverse tree
> still returns 0 at depth zero without loading. Arithmetic, normalization, direct bits, table
> allocation/layout, matched literals, early exits and batch calls are unchanged.
> **The literal tree stays a loop.** Unrolling its eight stages enlarges the body and regresses
> book-solid.7z (+31% with `@inline(__always)` alone, +18% even with `@_transparent`); the adopted
> form carries no `@_transparent`. Median paired B/A over five alternating rounds of three
> repetitions, against origin/main: adopted 0.8573 solid / 0.8931 tiff; unrolled literal
> 1.1791 / 0.8943; looped literal with `@_transparent` 0.8637 / 0.8965; A/A floor 0.9982 / 0.9999.
> All four binaries differ by SHA-256 and both total digests match. Tiff is ~97% match symbols and
> solid ~99% literals, so match-side trees dominate tiff and the literal tree dominates solid.
> The earlier design claim that looping the literal tree costs +40% on solid is **refuted** by this
> four-way A/B — the looped form is in fact the fastest on solid. The same earlier notes on
> handwritten branchless decoding (+5.4–6.3%) and branchless normalization (tiff +7%, solid +55%)
> were not re-measured here and are not treated as settled.

- ZIP PPMd（2026-09-11、bd `cooViewer-th30`）: var.I allocator / model / range decoder /
  Decompressor の 4 ファイルを追加し、ZIP method 98 を接続した。二バイトの little-endian
  parameter word を検証し、辞書上限を確保前に確認する。指定サイズで停止して arena を解放する。
  fixture は text（order 8 既定、2、16）、構造化 binary（order 6 / 4 MiB）、同一乱数入力の
  restart / cut off、stored・PPMd・空 entry が混在する書庫の計 7 本、10 entry。
  各 base64 は 40 KiB 以下で、seed から再生成した全ファイルも byte 一致した。
  新設 16 tests は一覧・CRC・SHA-256・reopen・小分け stream、64 通りの writer matrix、
  復元カウンタ、不正パラメータと切断・反転を扱う。restart fixture で restart 1 回、
  cut off fixture で cut off 2 回と restart 1 回を確認した。freeze は parameter と破損入力の
  分岐到達だけを検証し、正常な freeze 書庫との一致は未検証（7zz が `a=2` を拒否）。
  全 bundle の件数・コマンド・制限は [検証記録](verification/2026-09-11-zip-ppmd.md) を参照。

> ZIP PPMd (2026-09-11, bd cooViewer-th30): four var.I codec files add method 98 with checked
> properties, dictionary limits before allocation, exact-size decoding and arena release.
> Seven fixtures contain ten entries; all base64 files fit within 40 KiB and regenerate identically.
> Sixteen new tests cover metadata, CRC/SHA-256, reopen, streaming, a 64-case writer matrix,
> restoration counters and malformed inputs. Restart ran once; cut off ran twice plus one restart.
> Freeze parameters and the restoration branch are exercised, but valid freeze streams remain
> unverified because 7zz rejects `a=2`. Full-suite counts and commands are in the verification record.

- 2026-09-12、bd cooViewer-c1vj.5: CAB LZX を追加。固定 14 書庫（window bits 15 / 16 / 17 / 21、
  三 block type、frame を跨ぐ block、境界ちょうどの block、奇数 raw、長さ 1 の block、
  slot 0〜49、反復 R0/R1/R2、length 2 / 8 / 9 / 257、E8 有効/無効、空 length tree、
  長さ 16 の Huffman 符号と encoder の長さ制限、raw header の全 1〜16 bit padding、
  異なるデータを参照する反復 offset、複数 file / folder）を自作 encoder で生成した。
  全標本は cabextract の展開が入力と一致してから採用。大きな raw block は test 時生成する。
  新規 `CabLZXTests` 15 件と既存 `CabReaderTests` 13 件が成功し、seed 固定の 20 書庫、
  利用者提供 LZX:21 corpus の 106 ファイルも cabextract と一致した。
  未検証は E8 の 1 GiB 到達境界、全ての商用 CAB writer、Intel 実機。
  Quantum / CAB 分割ファイルは対象外。全 bundle・性能・再現手順は
  [CAB LZX 検証記録](verification/2026-09-12-cab-lzx.md) を参照。

> **2026-09-12, bd cooViewer-c1vj.5:** Added CAB LZX with fourteen oracle-verified fixed fixtures,
> twenty seeded differential archives, fifteen new tests and thirteen existing CAB tests.
> The supplied LZX:21 cabinet also matches cabextract for all 106 files. The E8 1 GiB cutoff,
> all commercial writers and Intel hardware remain unverified; Quantum and split CAB files are out of scope.

- M0(コミット da98a9f, 16d27f8): 骨格・コア・tar・互換層・CLI・fuzz 基盤。CI は macos-26 / macos-26-intel。
- M1(592b230, d05da82): ZIP 一式。名前の文字コード判定は **書庫単位**(XADMaster と同じ契約)に変更し、
  sjis2000.zip の open 46 → 9 ms(XADMaster 14 ms)。stored 展開は宣言サイズの最終バッファへ直接読み。
- M2(29a04e8): LZMA/LZMA2・PPMd7・BCJ/BCJ2/Delta・7zAES・7z リーダ。PPMd7 は公開ドメインの
  LZMA SDK(Ppmd7.c / Ppmd7Dec.c)を参照して再実装(7zz 生成 7,424 ケースで一致)。
- M2/M5 format-compatibility / robustness 追補(2026-09-07):
  - ZIP は marker の無い ZIP64 end+locator、EOCD 後 1 MiB までの padding、zipalign 型 local-extra
    zero padding、entry 単位で縮退できる central extra / timestamp / bit-11 name を扱う。local
    header+payload range の alias は eager open で全件、lazy では要求 entry までの local-offset prefix
    を検証して読み順にかかわらず拒否する。
  - 7z folder の coder、coder ごとの stream、総 input/output、packed stream は共通 cap 64 とする。
    7zz の AES+BCJ2 (8 coder / 11 input) と 5-coder chain を含みつつ、graph 検証と decoder 構築の
    深さを固定上限に保つ。folder 完了後は decoder state を解放し、単一 substream folder の
    coordinator は reader に cache しない。
  - `ReadLimits.maxTotalUncompressedSize` は既定 64 GiB。compat は `extractEntry(_:to:)` を directory
    引数として扱い、directory 名の末尾 separator を互換層だけ除去し、サイズ不明を `Int64.max` とする。
    permissions が無い entry と implicit directory は umask 由来の mode を使う。
  - 7z の実効的な一覧上限は files-info と公開 entry の 256 byte/file 予約が重なるため約 440K entry、
    復号後 header 全体は `maxMetadataSize` (既定 16 MiB、典型的に約 150K file) で制限される。
    7z の 4 GiB 超 declared entry は既定 `maxEntrySize` により list/open 時点で拒否され、`read()` /
    `readAll()` は既定 `maxInMemorySize` 1 GiB まで宣言サイズの最終 buffer を確保する。
  - 初期 PPMd7 の検証付き load は実測約 136 KiB/s だった（下記 2026-09-08 追補で改善）。
    展開量の上限は CPU 時間の上限を保証しない。anti directory は現在 `.file`。CLI `oneLine` は
    U+202A〜U+202E / U+2066〜U+2069 の bidi 制御文字を escape する（2026-10-26 修正）。
    `SevenZipAESKeyCache` は reader 単位なので `reopen()` では鍵を再導出する。未対応 coder の folder も
    PackInfo CRC を先に走査するため、その範囲の I/O は発生する。
- M3(本変更):
  - RAR4 は main / file / end header、header CRC、64-bit packed / unpacked size、RAR Unicode 名と
    legacy 名判定、DOS 日時 / `EXT_TIME`、stored、展開後 CRC32 を実装した。上限 1 MiB の SFX
    signature 探索、old (`.rar` / `.r00`) と new (`.partN.rar`) の URL-backed multi-volume、
    非最終 split part の packed CRC32、検証済み handle graph を共有する `reopen()` を含む。
    SFX prefix を持つ first volume からの continuation volume 検索は M3 では明示的に非対応。
  - RAR4 圧縮は unpack version 29 の LZ と PPMd-H、PPMd embedded match、LZ↔PPMd block transition、
    table reuse、E8 / E8E9 / Itanium / Delta / RGB / Audio の 6 standard RARVM program を扱う。
    standard program は fingerprint を検証して native filter を実行し、custom VM は実行しない。
    compressed version 15 / 20 / 26 を含む version 29 以外は、一覧可能だが stream 作成時に
    `unsupportedMethod` として明示的に拒否する。
  - RAR4 solid は window / history、Huffman table、repeat distance、standard-filter program、PPMd
    model / escape を group 内で共有する。順方向要求は predecessor を CRC 検証しながら捨て読みし、
    同一 / 後方要求は group 先頭から再開する。世代番号で古い同時 stream を無効化し、`reopen()` は
    独立 state を持つ。stored member は共有状態を変えず独立に読む。暗号化 solid も扱うが、
    unpack version 29 以外、dictionary size
    変更を含む RAR4 solid group は M3 では明示的に非対応。
  - RAR4 暗号は RAR3 per-file AES-128-CBC / SHA-1 KDF と `-hp` archive header encryption を実装し、
    password provider と派生鍵 cache を実書庫で検証した。`-p` の compressed entry は
    decoder の `.malformed` / `.truncated` を、独立の password check を持たない暗号文の
    `.wrongPassword` として正規化する。`-hp` は password 不一致を `.wrongPassword`、物理的に短い
    encrypted-header envelope と後続切断を `.truncated` として区別する。
  - RAR5 は CRC 付き main / file / service / encryption / end header、vint / extra record、stored、
    圧縮アルゴリズム version 0 の LZ (method 1〜5)、Delta / E8 / E8E9 / ARM filter を実装した。
    E8 / E8E9 の位置は RAR5 の下位 24 bit 規則で変換し、サイズ不明 stream でも filter 待機時の
    前進を保証する。filter 出力の途中で caller buffer が満杯になった場合も、
    `filterEmitCount` を保持して次回の `read(into:)` から buffer 長に依存せず再開する。
  - RAR5 solid は window / Huffman / repeat-distance state を継続し、順方向 skip と group 先頭からの
    後方再開を行う。stored member は順序には参加するが LZ history を変更せず、member ごとの
    dictionary 値は minimum として扱い group 最大値を確保するため、圧縮 / stored の混在と
    dictionary minimum の変更を扱える。body を持たない redirection type 4 / 5 は solid chain に
    参加せず、後続 member の history に影響しない。
  - RAR5 per-file AES-256-CBC と archive `-hp` header encryption、PBKDF2-HMAC-SHA256、password
    check、暗号化 CRC / BLAKE2sp HashMAC を実装した。URL-backed multi-volume は visible / encrypted
    header、暗号化 data、solid とその組合せを含め、分割 ciphertext を一つの stream として扱う。
    各 continuation は保持した directory descriptor から symlink を追わず regular file として開き、
    volume signature / main-header CRC / zero-based number を検証して既定 128 volume に制限する。
    header KDF の個別 `count` は最大 24 とし、全 header-encrypted volume の実際の派生処理を public
    API の `ReadLimits.maxRAR5HeaderKDFWork` へ累積する。同じ `(password, salt, count)` context の cache hit
    は再加算せず、HMAC-SHA256 iteration 単位で各 context を `2^count + 32` と数える。既定値
    `4 * (2^24 + 32)` は最大コストの `count = 24` context 4 件分である。
    7z / RAR5 entry と StuffIt X の reader 予算は下記「鍵導出の累積予算」に追記した。
  - RAR5 は header CRC32、展開後 CRC32、`verifyRAR5Blake2sp` が true (既定) のとき BLAKE2sp-256、
    暗号化 checksum の HashMAC、非最終 file part に存在する packed CRC32 / BLAKE2sp を検証する。
    サイズ不明の圧縮 entry は `uncompressedSize == nil` のまま終端まで streaming する。
    codec 辞書は stream 作成時に `ReadLimits.maxDictionarySize` (既定 1 GiB) で制限する。
  - 2026-09-11 (bd cooViewer-yd18): RAR5 の単独 SFX に対応し、上限 1 MiB 内の署名位置へ source を寄せて読む。
  - M3 の明示的な RAR5 非対応は file-copy redirection の展開、RAR5 SFX と分割の併用、
    Data / 任意 `ByteSource` からの sibling volume 継続、サイズ不明の暗号化 stored entry である。
    redirection type 5 は一覧と 0-byte read / stream を行えるが、copy target の展開は行わない
    （2026-09-20 に変更: 解決できる参照は参照先の本文を返す `.file` として公開する）。
    compression method 1〜5 の algorithm version 0 / 1 を展開し、stored method 0 は圧縮 grammar を
    使わない。version 1 は 80 distance symbols を使い、非2の累乗辞書を次の2の累乗の ring に確保する。
    実確保量を `ReadLimits.maxDictionarySize` で制限し、match distance は宣言辞書で制限する。
    version 2 以上は対象 entry の stream 作成時に拒否する。version 1 の変換規則は RAR 7.23 の
    black-box 入出力から導出し、第三者 decoder source は使っていない
    （[検証記録](verification/2026-11-02-rar5-version1.md)）。
  - 最終 RAR5 release `bench` の warm median は `book-rar5.cbr` extract 29.965 ms、
    `book-tiff-rar5.cbr` extract 518.363 ms。XADMaster 基準 34 / 352 ms に対して 0.881 / 1.473 倍で、
    RAR 固有の 1.5 倍目標内。同じ実行環境での 784b37a は 29.698 / 512.411 ms で、差は
    0.9% / 1.2% だった。再利用する 4 MiB buffer に変更した incremental `kaito sha` は最終確認で
    book 0.15 s、TIFF 0.61 s。以前の約 0.62 秒差は `swift run` の cold-start / build planning を
    decoder 時間へ混ぜた測定誤差だった。
  - RAR5 は 5 corpus の全 431 file stream (915,433,332 bytes)を RAR 7.23 `rar p -inul` と比較し、
    SHA-256 が全件一致した。RAR4 は `st1200-pts.rar` の 19/19 file、PPMd↔LZ 変換の
    241,647,978-byte entry が一致した。追加 RAR4 corpus 20 書庫では 47 regular file の byte count /
    SHA-256 と 5 symlink の名前 / target bytes が一致した。この 5 件は当時 read 結果のみの
    検証で、現在は checked-in BSD-2-Clause fixture で `linkTargetStoredAsData` と実際の
    symlink 展開も回帰テストする。既知 password 集合で oracle を得られない暗号化 entry は
    1 件残り、供給 RAR4 corpus 内の malformed archive 1 件は RAR 7.23 と KaitoKit の双方が
    拒否した。RAR4 / RAR5 の unit-level deterministic mutant 544 件は stored seed を使った
    container 変異である。旧 locator で 8 種の RAR seed から作った 400 件も whole-container 変異で、
    8 種のうち 4 種は stored、2 種は password を与えなければ packed decoder へ進まない。
    これら 944 件は ASan build で crash / hang / sanitizer finding 0 件だが、payload-aware の
    圧縮 RAR 実行数とは数えない。
  - プロベナンス: RAR5 の sole external format-specific source は RARLab technote で、圧縮 grammar の
    実装入力は同 technote、task orchestrator 供給の clean-room 仕様、RAR 7.23 black-box vector だけである。
    RAR4 の format-specific input は bitplane/rar-research note と BSD-2 libarchive RAR4 `rar.c` の
    挙動だけで、7-Zip Rar29、UnRAR、XADMaster、The Unarchiver の source は使用していない。
    作業途中に禁止対象の libarchive RAR5 source を誤って開いた incident が一度あり、その時点の
    filter file は全削除した。現在の `RARStandardFilters.swift` は §10 の許可資料と入力だけから
    独立に新規実装しており、incident 前のコードや構造は残していない。
- 2026-11-02 の追補(cooViewer-c1vj.10): RAR4 unpack version 15 の adaptive Huffman + LZ77 と
  solid を実装した。頻度補正後の表を読み直す規則、ShortLZ code 14 が repeat-distance 履歴を
  更新しない規則を守り、peek の末尾 padding と実際に消費した bit を区別する。64 KiB 窓の
  zero-fill は match 開始時に確定する。実装入力と実書庫の照合範囲は
  [検証記録](verification/2026-11-02-rar15-unpack.md)を参照。custom VM、version 15 の旧暗号、
  solid 内の分割 member は当初対象外とした。
- 2026-11-03 の追補(cooViewer-c1vj.11): RAR 1.3 / 1.4 の `RE~^` container、stored・Unpack15 圧縮、
  16-bit rolling checksum、solid を実装した。実 RAR 1.402 は main header だけで solid を指定し、
  file flag がなくても最初の圧縮 file を group 先頭として状態を共有する。RAR15Decoder は internal
  version 13 でも同じ codec を使う。2026-11-03 の追補(cooViewer-c1vj.12)では、旧暗号を
  entry ごとに復号し、packed archive comment と stored file comment も公開する。password は
  ASCII に限定し、誤 password は `wrongPassword`、未指定は `passwordRequired` にする。
  2026-11-03 の追補(cooViewer-c1vj.14)では、`RSFX` marker と MZ 画像サイズ、その位置の
  `RE~^` を照合する SFX を追加した。Data では opt-in とし、偶然の署名は信用しない。
  2026-11-03 の追補(cooViewer-c1vj.13)では、directory anchor で old `.r00` を解決し、
  header を除く payload を `SourceSegment` で連結して stored・圧縮・solid を展開する。
  最終巻の checksum を使い、solid の辞書と adaptive Huffman 状態は巻をまたいで保持する。
  追補(cooViewer-c1vj.15)で solid 分割を追加した。Data からの継続巻は拒否する。
- 2026-11-03 の追補(cooViewer-c1vj.16): ENDARC を省略した RAR4 volume では、末尾 file の
  `SPLIT_AFTER` から次巻を解決する。結合後の record は `isSplit == false` となり、version 15 の
  solid 分割も既存の coordinator で辞書と adaptive Huffman 状態を継続する。
  ENDARC がある場合の `EARC_NEXT_VOLUME` と Data からの継続巻拒否は変えない。
- M3(784b37a + 第 2 段): RAR 5.x(v0 LZ・フィルタ・solid・AES-256・ヘッダ暗号化・分割・BLAKE2sp)と RAR 2.9/3.x
  (LZ・標準 VM フィルタ 6 種・PPMd var.H・solid・AES-128・ヘッダ暗号化・分割・SFX 前置)。RAR5 corpus と実書庫、
  RAR4 の st1200(19 JPEG)と libarchive の BSD 試験書庫が `rar` オラクル / XADMaster と一致。第 1 段の敵対
  レビュー(35 エージェント)で見つかった E8 の 16 MiB 位置還元漏れ・未知サイズ entry の無限ループ・
  decoder dictionary 上限の適用時点は第 2 段で修正。未対応: RAR5 圧縮 v1、file-copy リダイレクトの展開（2026-09-20 に対応）、
  RAR4 unpack version 15/20/26、
  SFX と分割の併用。Swift 6.3.3(Xcode 26.6)では暗黙メンバ推論と private 構造体の init に互換修正が必要だった。
- M4(本変更): LHA / LZH header level 0 / 1 / 2 / 3、header byte sum / optional 0x00 CRC16、
  拡張 header、書庫単位 legacy-name 判定と 0x46 codepage 932 / 65001 / 936、member CRC16 を
  実装した。SFX は先頭から最大 1 MiB の範囲だけを探索し、候補の method / size / checksum または
  extension envelope を認証してから LHA reader へ渡す。完全な header traversal に失敗した候補は
  採用せず、上限内の次の認証済み候補を試す。
  `-lh0-` / `-lz4-` / `-pm0-` は stored、`-lh1-` は 4 KiB adaptive Huffman、
  `-lh4-`〜`-lh7-` は 4 / 8 / 32 / 64 KiB static Huffman、`-lhx-` は 1 MiB static Huffman、
  `-lz5-` / `-lzs-` は LArc decoder で展開する。LHArk OS marker 付き `-lh7-` は 6-bit
  position-table count と LHArk 固有の length / position mapping を使う。全 member の
  `solidGroup` は `-1`。`-pm1-` / `-pm2-` / `-lh2-` / `-lh3-` は一覧可能だが、stream 作成時に
  明示的に `unsupportedMethod` とする。
  - 名前は末尾 separator / MS-DOS directory bit を種別判定へ反映し、先頭 slash と drive prefix を
    除いて相対化する。`..` は解決せず Extractor に拒否させ、filename field の最初の NUL より後ろは
    pathname に含めない。空の通常 member は公開せず、空名の root directory marker は終端として扱う。
    OS/2 extended-attribute payload を持つ subdirectory は directory のまま子 entry を保持する。
  - OS-9 LHA 2.01 が raw creator ID に 0x4B (既存 mapping では OS/68K marker) を記録し、
    level-2 total header size から終端 size field の 2 bytes を除いた case は、
    extension chain がその 2 bytes で厳密に完結するときだけ受理する。level 3 は 4-byte の total / next
    extension size を境界検査して読む。無効な DOS timestamp は書庫全体を拒否せず `nil` にする。
    zero terminator がなく、最終の境界検証済み payload の直後で exact EOF に達する archive は、
    最終 member が LArc の場合、または書庫内に構造検証済みの匿名通常 member を少なくとも 1 件含む場合だけ
    受理する。この条件を満たさない non-LArc archive には許容しない。
  - MacLHA の Macintosh OS marker を持つ member は、MacBinary header を検証して一致した場合だけ
    data fork を公開する。LHA CRC16 は header / padding / resource fork / compatible trailing extension を
    含む全出力を最後まで drain して検証し、MacBinary でない Macintosh member は pass-through する。公開 metadata の
    `uncompressedSize` は LHA header の envelope size を維持する。
  `-lz5-` の length nibble は +3 (3〜18 bytes)、`-lzs-` は +2 (2〜17 bytes) として扱う。
  LHa `header.doc` の `-lz5-` max 17 表記とは 1 byte 異なるため、後続 literal と区別できる
  black-box vector で installed liblhasa の +3 挙動を確認した。
  - これは自前 decoder library に対する通常の format-compatibility / robustness 追補であり、
    supplied corpus directory の unusual / malformed archive と black-box 出力を境界条件の検証に使った。
    227 archive の当時の tally は、lhasa と byte-identical 203 件、Unix symlink semantics の差 8 件、
    KaitoKit 側の想定内 failure 9 件 (PM1 系 4 件: 非対応 3 / truncated 1、PM2 非対応 3 件、
    4.5 GiB member に対する既定 4 GiB 上限 1 件、parent traversal 拒否 1 件)、lhasa / oracle 側の
    failure 7 件 (LH2 / LH3 2、malformed PM2 1、truncated 1、unusual link / EA 3) だった。symlink の 8 件は
    decoded byte の差ではなく、`-lhd-` + `S_IFLNK` を directory として公開し、展開で directory を
    作っていた semantics の差だった。現在は `name|target` を name / `linkPath` に分離して
    `.symlink` とし、許容される相対 target は symlink として展開、absolute / root 外へ出る parent target はその entry だけ拒否する。
    hand-built level 0 / 1 / 2 と extension / codepage / decoder vector、cooViewer `book.lzh` の
    level-2 `-lh0-` 4 member (合計 33,104 bytes)、hand-built `-lh5-`、`-lh1-`、`-lz5-`、`-lzs-`
    vector は installed lhasa の出力と SHA-256 が一致した。Swift 6.4 AddressSanitizer では
    hand-built stored seed 全体を変更する parser / container 384 件と、外部 corpus の LHX / LHArk
    packed range を直接変更する 320 件の計 704 deterministic mutant を実行し、test / sanitizer
    failure は 0 件だった。後者は corpus 依存で、checked-in lh4 / lh6 / lh7 seed の coverage ではない。
  - release `kaito bench book.lzh 9` の warm median は open 0.049 ms、4 member / 33,104 bytes の
    extract 0.189 ms だった。総合 SHA-256 は
    `53bbe8926086ebd7d4e65b9c90dc9c367385ee0808a23bae3972cbfe5e3ce97c`。
- M4(fba37e2 + e5d771c): LHA/LZH(level 0〜3、lh0/lh1/lh4〜lh7/lhx/lz4/lz5/lzs/pm0、SFX、MacLHA の MacBinary)。
  lhasa の試験書庫 227 件で 211 一致・差異 0(残りは pm1/pm2 未対応・上限超過・親走査拒否・両者失敗)。
- レビュー修正(0f3eae3): ZIP/7z/リーダ層の敵対レビュー(40 エージェント)確定 12 件 + cooViewer PoC で判明した
  互換層のディレクトリ名/不明サイズを修正。
- M5(本コミット): gzip/bzip2/xz/.Z と圧縮 tar、SFX 判定、KaitoKitCompat の完成(delegate・attributes・
  nameEncoding・extractEntry はディレクトリ)、DocC、.spi.yml、移行ガイド完成。
- RAR / LHA format-compatibility / robustness review 追補(2026-09-07):
  - RAR29 LZ は全 symbol iteration で `bits.overrun` を検査する。直前 match の無い symbol 258 が
    no-op となる場合も、入力終端で `.truncated` となり前進不変条件を満たす。
  - RAR5 filter は途中まで出力した状態を次の `read(into:)` で再開できる。手組み Delta / E8 と
    RAR 7.23 `rar a -s` の executable archive を 4,096 / 100,000 / 65,537 byte buffer で drain し、
    12 MiB + 1 byte の predecessor を持つ solid group の random access を含めて元バイトと一致した。
  - RAR5 redirection type 4 (hard link) / 5 (file reference) は宣言サイズにかかわらず
    `uncompressedSize == compressedSize == 0` の body なし entry とし、read / stream は 0 byte を返す。
    solid chain と archive output budget に参加させず、type 4 は既に展開した先行 file への hard link として
    展開する。type 5 の copy 展開は引き続き非対応である（2026-09-20 に変更: 先行する同一サイズの file に
    解決できる type 5 は参照先の本文を返す `.file` として公開し、解決できないものだけ zero-body に残す）。
  - `ArchiveReader.extract` の hard-link provenance key は、最寄りの存在する ancestor を
    `resolvingSymlinksInPath()` して未作成 suffix を戻す。これにより未作成の `/private/tmp`
    root と作成後の `/tmp` spelling、および `/tmp` 下の relative root で tar / RAR5 hard link を継続できる。
  - RAR4 / RAR5 の Unix symlink は redirection record を持たない場合に
    `linkTargetStoredAsData=true` を公開し、stored target bytes から展開する。LHA は
    `-lhd-` + `S_IFLNK` の `name|target` を `.symlink` / `linkPath` として扱う。absolute または
    root 外へ出る parent traversal を含む unusual target の展開失敗はその entry だけに限定する。
  - `maxMetadataRecordCount` は LHA の extension chain と RAR5 の extra area ごとにリセットする。
    5 record を持つ LHA level-2 member の 13,107 / 13,108 件と、htime extra を持つ RAR5 header
    65,600 件を列挙する境界テストを持つ。
  - RAR5 file header の method > 5、compression version > 1、file-encryption record version != 0、
    `maxRAR5KDFCountPower` 超過は open / listing を妨げず、その entry の stream 作成時に拒否する。
    他の public entry は引き続き読める。service header は public `ArchiveEntry` にはならないため、
    stream 作成時の検査対象を持たない。method > 5 も enclosing header の境界内で構造検査した後に
    service payload と共に skip し、open で拒否せず後続 public file を読める。これを requested
    stream-time check に対する API 上の deviation として明記する。
  - corpus 依存テストは環境変数 override と checked-in base64 fixture を使う。fuzz tooling は
    RAR4 / RAR5 / LHA の packed-range locator と RAR4 LZ / PPMd-H、RAR5 LZ、LHA lh4 / lh6 / lh7
    seed を追加した。旧 whole-container 変異の集計を新しい packed-payload coverage としては扱わない。
- cooViewer PoC(cooViewer 9153ef2、ローカル): ArchiveEngine 抽象で XADMaster/KaitoKit を設定切替、
  両エンジンの同値テスト、snapshot A/B 12/12 一致。
- **ホットループの方針(確定)**: 復号器のホットループは、辞書(窓)・確率表・入力を一度だけ確保した生バッファで
  持ち、状態はループ内ローカルに保持し、算術検証は原則としてチャンク/ブロック境界で行う(番兵で
  物理的読み越しを防ぐ)。ただし RAR29 symbol 258 のように入力消費も出力もしない分岐を
  持つ loop は、各 iteration で入力枯渇を検査し、失敗状態を記録して抜ける。安全性は
  境界での検証と前進不変条件のコメントで担保する。バイト単位の安全な
  配列アクセスは排他検査と COW 検査で 8 倍遅くなることを実測した(book-tiff.7z 4.9 s → 0.64〜0.94 s)。
- RAR29 / LHA 性能追補(2026-09-08、Swift 6.3.3 release、各 3 回、XADMaster と交互実行):
  `book-tiff-rar4.cbr` extract median は 987.587 → 386.113 ms (XADMaster 317.41 ms、1.22 倍)、
  `book-lh5.lzh` は 5987.840 → 2105.210 ms (2716.64 ms、0.77 倍)、
  `book-tiff-lh7.lzh` は 2500.154 → 339.283 ms (843.58 ms、0.40 倍)。
  CRC16 は slice-by-eight、RAR29 は既存 LHA の bounded period / doubling copy と distance-one
  memset、loop-local window / history / emitted state、生の slot 定数、64-bit sentinel peek、
  10-bit primary / 15-bit fallback lookup を使用する。LHA static Huffman は 11-bit primary と
  loop-local 64-bit reservoir に変更した。論理入力終端と物理番兵の境界を分離し、RAR29 の各
  iteration の枯渇検査、table / token 境界の検証を保持する。全 LHA method と regression 書庫の
  数値、段階別計測、実行出力と sandbox 制約は
  [検証記録](verification/2026-09-08-performance-rar-lha.md) に記録する。
- 性能(release、M4 Max、`kaito sha` のプロセス全体 / XADMaster 同条件): stored cbz 0.17 / 0.18 s、deflate cbz
  0.82 / 0.84 s、book-tiff.7z 0.94 / 0.57 s、book-solid.7z 10.1 / 7.65 s。§4 の目標 1.3 倍以内を LZMA2 solid は
  わずかに超過(1.32 倍)。

### 鍵導出の累積予算（2026-10-26）

7z header は `ReadLimits.maxSevenZipHeaderKDFWork`（既定 `4 * (1 << 24)`）で open 中の
SHA-256 rounds を累積する。従来の「entry reads are unbudgeted」は共有 salt の cache に依存し、
folder ごとに異なる salt を置く自作書庫では安全でなかった（2026-10-26）。
`maxSevenZipEntryKDFWork`（既定 `16 * (1 << 24)` = 268,435,456）を reader と password の組ごとに保持し、factory / coordinator と
decrypted packed stream SPI に渡す。cache miss の直前だけ課金し、direct key は無料。
header の予算とは独立だが cache は共有する。cyclesPower 19 なら512種の salt 分、
最大 cyclesPower 24 なら16回を許す。7zz と GyoshukuKit で実測した暗号化 7z は saltSize 0 で、多数 folder でも一度だけ導出する。
既存の writer 由来の暗号化 fixture はこの二者のみで、第三者 writer の corpus はない（`Tests/Fixtures/NOTICE`）。
cache は最大 64 鍵の FIFO、退去後の再導出も課金する。KDF は chunk ごとに取消しを検査する。
StuffIt X は鍵長を丸めた R に対し約 `16 * R²` byte を MD5 に再投入するため、
`maxStuffItXKDFWork`（既定 `1 << 22` MD5 圧縮回数）で鍵と verifier の全仕事を導出前に課金する。
catalog / entry / 補助 stream の coordinator は同じ reader の予算を共有する。
実際の鍵素材は1 KiB未満（RC4 実例64、AES最大32、Blowfish最大56、DES 8 byte）で、通常の小鍵なら数千 entry を許す。
約4 KiBの一導出（release 実測で約1.7秒）が目安。padding・verifier も数えるので password `x` での実境界は4,032 byte、
4,096 byteは超過し、8 KiB以上も拒否する。
必要な caller は明示的に上限を上げる。仕事量が残予算と等しければ受理し、超過だけを拒否する。
受理する鍵長範囲は維持し、256 round の各先頭で取消しを検査する。
RAR5 entry は `maxRAR5EntryKDFWork`（既定 `16 * ((1 << 24) + 32)` = 268,435,968）を
reader と password の組ごとに持ち、通常・solid の導出で共有する。cache miss の直前に
`2^count + 32` HMAC-SHA256 iterations を課金する。既定は最大 count 24 の16回分で、
header の既定 `4 * ((1 << 24) + 32)` は変えない。cache は最大16鍵の FIFO で、退去後の再導出も課金する。
KDF は7z と同じ4,096回ごとの粒度で取消しを検査する。
7z / RAR5 / StuffIt X は `CancellationError` で中断した導出だけを返金し、誤 password などの失敗は返金しない。
いずれの予算も別の password を設定すると全額戻る。同じ password の再設定・stream() の繰返し・読取失敗では戻らない。
StuffIt X の reset は reader が一度だけ行い、coordinator ごとには行わない。
reopen() / open() は独立した予算を全額持つ。複数 password を自動試行する host は自分で試行回数を縛る責務があり、
全体の露出は試行回数 × reader 数に比例する。7z の旧既定 `4 * (1 << 24)` は正規の試行や distinct-salt 書庫を
拒むことが実測で判明したため、2026-10-27 に予算を4倍に緩め、reader と password の組ごとの意味論へ変更した。
header の KDF 予算と StuffIt X の既定値は据え置く。StuffIt 5 の秘密 verifier は
`ConstantTime.equals` に揃え、公開値の比較は変えない。
[修正・計測・回帰テスト](verification/2026-10-26-audit-kdf-fixes.md)。

### 実ツール互換性・PPMd 性能追補（2026-09-08）

- パスの構成要素と包含判定は UTF-8 の `/` byte で扱う。Swift の grapheme 境界による
  `String.split` / prefix 判定では slash に続く結合文字を分離できないため、すべての reader と
  展開層で byte 境界を使用する。`\` から `/` への変換、directory を表す末尾の `/`、旧形式の区切り（`|`・`:`）も byte で探す。dirfd の一回の `openat` に separator / NUL を含む成分を渡さない。
  互換 API の hard-link staging / relocation も同じ byte 境界を使う。
- symlink target は link の親を基準に各段階の深さを検査し、root を一度でも越える場合は拒否する。
  `a/..` は字句的に消さず、既存の `a` が symlink なら `O_NOFOLLOW` で拒否する。
  link の親と target を結合した成分列の最後の `..` まで、全成分が既存の実 directory であることを
  検証する。そこに ENOENT があれば拒否するため、後続 entry / 別 archive が未作成成分を symlink に
  変える pivot は成立しない。最後の `..` より後だけは未作成でもよく、前方参照は引き続き許容する。
  directory sticky / setgid bit は書庫から復元する（macOS rar 6/7 と異なり XADMaster / bsdtar -xp と同方針）。
  file など directory 以外の setuid / setgid bit は既定で落とし、sticky は変更しない。
  `ExtractionOptions.preserveSetUserIDBits = true` で従来の XADMaster / bsdtar -xp 相当の復元を選べる。
  `preserveMetadata = false` なら、この opt-in によらず mode / mtime は復元しない。
  resource-fork entry の metadata は、この reader が同じ展開 root で作った data inode にだけ復元する。
  `trustedTargets` の device / inode / generation と開いた fd の identity を照合し、data fork → resource fork の順でも mtime を保つ。
  reader が作っていない既存 inode には `overwriteExisting` によらず書庫の mode / mtime を適用せず、trusted target にも加えない。
  その場合は fork 書込みによる OS の mtime 更新が残る。resource fork 本文の
  上書き規則（`overwriteExisting = false` で既存の非空 fork は `EEXIST`）は維持する。
- RAR3 Audio program は 216-byte fingerprint を使用し、実 RAR 6.24 の PCM 生成物で検証する。
  長い RAR3 password は、直接 SHA-1 block として処理された password buffer に schedule word が残る
  旧規則を再現する。汎用 SHA-1 圧縮は CommonCrypto、schedule 更新だけは供給された挙動所見と
  black-box archive から自前実装した。外部 decoder 実装の source は参照しない。
- BMP 外の password は UTF-16 を優先し、Unix writer の scalar 下位 16 bit 方式を次候補とする。
  header は CRC、file data は独立 reader の CRC で選び、未検証候補の bytes を caller へ返さない。
  候補数は二つ、scratch は 64 KiB、既存の size / dictionary limits を適用する。選択は reader と
  password ごとに archive 単位で保持する。solid は最初の非空の暗号化 member で一度だけ選択し、
  後続 entry ごとの prefix replay を行わない。probe と header / file data は既存 KDF cache を共有し、
  header CRC の勝者も file data に再利用する。候補の全 error を捕捉し、両方失敗した場合は最初の
  error を返す。空 member の CRC は候補を区別できないため方式の選択には使わない。group ごとの
  probe index は事前計算し、非暗号化 / 空 prefix でも member ごとの全走査を避ける。
  reopen は選択値を複製し、password 変更では選択と cache を破棄する。
  CRC は暗号学的な認証 tag ではない。
- LHA はすべての header level で 0xFF を区切りにし、文字コード復号後に backslash を変換する。
  level-0 `U` minor 0 の完全な拡張は Unix mtime / mode / uid / gid を公開する。短い拡張や未知 minor は
  境界外を読まず、従来の基本 header metadata を保持する。0x8E / 0x8F だけで EUC-JP に決めず、
  CP932 と EUC-JP の候補全体を採点する。EUC-JP の半角カナが 4 文字以上かつ非 ASCII 成分の
  過半数なら、既知語の有無によらず加点する。単独の 0x8E lead-byte 漢字を EUC-JP と断定しない。
- PPMd の context / state は model が生成して検証する内部値である。symbol ごとの全 state 構造検査を
  除き、初期化 / 更新の整合検査と arena 範囲・range・frequency・進捗検査を保つ。走査開始時に
  state block の全範囲を検証し、再配置が起きる更新前までだけ arena span を借用する。
  range decoder を generic に特殊化し、binary probability を平坦配列にし、mask の集計と選択を改善する。
  リーダ間の state 共有・同時使用契約は変わらない。測定と検証の詳細は
  [検証記録](verification/2026-09-08-performance-stability.md) に記録する。

RAR3 password は writer と同じ最大 127 wide characters に制限してから KDF へ渡す。
UTF-16 候補は 127 code units、Unix 候補は 127 Unicode scalars で区切る。

RAR5 password は先頭 127 Unicode scalars の UTF-8、入力全体の UTF-8 の順に候補を検証する。
rar 6.24 / 7.23、`-p` / `-hp` の実測では、128 scalars 以上の 40 書庫すべてが前者で開き、
全体と 255 scalars の候補ではいずれも 0/40 だった。絵文字でも境界は UTF-16 units ではない。
127 scalars 以下では入力を一切変えない 1 候補だけとする。全体の候補は切り詰めない writer との
後方互換のために残す。未検証の Windows UTF-16 unit 候補は追加しない。
有効な password check で候補を archive 単位に選択し、header / file と KDF cache で再利用する。
reopen は選択を複製し、password 変更で選択と cache を破棄する。header KDF work は候補ごとに課金する。
検査値が無い / 内部 checksum が破損した場合は、既に選択済みならその候補、未選択なら先頭候補だけを
使う（spec が許容する方式）。stream / solid state を候補ごとに巻き戻す CRC probe は追加せず、
従来の header CRC / payload integrity 検証と error 分類を維持する。この場合は候補を確定しない。

CLI の entry failure は `failed entry N`（供給できなかった entry）と `source member M`
（CRC が不一致だった member）を区別する。`sha` の ERROR TSV 行も同じ label を用いる。

本レビュー修正の回帰テスト、実書庫の parity、RAR4 の N=5/10/20/40 測定と両 toolchain / ASan の
実出力は [検証記録](verification/2026-09-08-review-fixes-verification.md) に記録する。

### RAR5 / PPMd 性能追補（2026-09-08、batch 11）

Swift 6.3.3 release、各 3 回の XADMaster / KaitoKit 交互実行。開始 commit は
`7a1d210`。`book-tiff-rar5.cbr` は 518.768 → 390.867 ms（最終 paired XADMaster
309.14 ms、1.264 倍）、`ppmd-s-m5-mctp.rar` は 2010.998 → 1702.270 ms
（1260.47 ms、1.351 倍）。指定 regression 9 書庫の最大増加は stored CBZ の
4.36% で、5% を超えない。

RAR5 は既存 `lhaCopyMatch` の period staging / doubling / distance-one memset を
再利用し、window / mask / position / history / produced を `read(into:)` の局所状態とする。
履歴と出力位置は chunk ごとに集計し、正常終了・error のどちらでも一度だけ書き戻す。
後続 profile の Huffman / bit-reader work に対しては、既存 RAR29 と同じ 10-bit primary /
15-bit fallback と小さな bit-reader helper の inline 化を採用した。8 byte 以下の
特別な copy loop は実測で改善しなかったため採用していない。

PPMd は escaped-symbol scan と配列更新の profile に基づき、128 × 64 の binary probability
と 256-byte character mask を model ごとに一度確保する raw buffer にし、検証済み state span
を走査中だけ借用する。mask 世代の wrap と model restart は同じ buffer を再初期化する。
frequency / context / arena / range / suffix-chain の検査、logical input end と sentinel の
区別を保持する。新たな第三者 decoder source は参照せず、public API は変更しない。

LZMA literal-run / match-batch は既存最適化済みの経路であり、今回の profile から安全な
局所改善を確定できなかったため変更していない。最終 paired ratio は solid 7z が 1.391、
TIFF 7z が 1.303 で、1.3 倍の stretch goal は未達。性能改善とは主張しない。

この実行環境は `sample` の他プロセス取得を拒否した。before / after の実エラーを保存し、
代わりに対象プロセス内の一時 SIGPROF program-counter sampler で各段階を計測した。
SwiftPM は repository 内の module cache と `--disable-sandbox` を使い、環境の nested
sandbox 制約を回避して検証する。製品に profiling code や sandbox 設定は追加しない。
指定 15 書庫の SHA 比較はすべて一致し、PPMd 2 書庫も rar の member SHA / XADMaster の
binary-digest aggregate と一致する。Swift 6.3.3 / 6.4 は各 629 tests（33 skip）、0 failure。
ASan / UBSan は指定 seed 群（41 seeds）から 400 mutants を実行し、crash / hang / finding は
すべて 0。段階別の数値、profile、受入判定、検証コマンドの実出力は
[性能・検証記録](verification/2026-09-08-performance-rar5-ppmd.md) に記録する。

### 大規模差分検証とホットループ敵対レビュー（2026-09-08、`a70bd9d` 時点）

これまでの corpus 検証はサンドボックス実行の申告値だったため、`a70bd9d` の release バイナリで
ホスト上から取り直した。名前はバイト列を UTF-8 → CP932 → EUC-JP → Latin-1 の順に復号して
NFC 正規化し、内容は展開木の全ファイルの SHA-256 で比較する。

- lhasa 試験書庫 227 件: 209 一致・**内容差 0**。残りは kaito 失敗 11（pm1/pm2 未対応、4 GB
  上限超過、意図的な切り詰め検体）、両者失敗 6、lhasa のみ失敗 1。M4 当時の 211 との差は、
  その後に入れた symbolic-link target の脱出拒否（親鎖の実在要求）を反映したもの。
- 実ツール書庫 671 件（rar 6.24 / LHa for UNIX が作成、分割は先頭巻のみ）: 454 一致・
  **内容差 0**。名前のみ差 26 は LHa for UNIX 側がヘッダのバイト列をそのまま書くことによる
  検証ハーネス上の差で、XADMaster オラクルと突き合わせると KaitoKit の復号は一致する。
  kaito 失敗 47 のうち 33 は絶対パス・脱出 link target の拒否（仕様どおり）、6 は下記 U1、
  2 は切り詰め検体、1 は NAME_MAX 超過。実ツールのみ失敗 35 は LHa for UNIX の iconv 失敗で
  KaitoKit は展開できた。両者失敗 107 は password なしで開いた暗号化書庫。
- **同じ 671 件を `7a1d210` のバイナリでも通し、判定は 671 件すべて一致（差 0）**。`a70bd9d`
  の最適化は観測可能な挙動を変えていない。
- ホットループ（CRC16 slice-by-8、RAR29 / RAR5 の周期倍加コピーと局所状態、LHA static Huffman
  の一次 lookup、PPMd7 の固定 raw バッファ）に対する 2 レンズの敵対レビューは確定所見 0。
  計装済み ASan/UBSan ビルドで書庫 256 種・ミュータント 2,196 体・実行 9,471 回を行い、
  sanitizer report / トラップ / KaitoError 以外の失敗 / ハングはすべて 0。呼び出し側バッファを
  1 / 7 / 4096 / 65537 バイトに変えた分割読みも全ミュータントで実施した。bit-exactness は
  書庫 1,092 件と暗号化 44 ケースで `a70bd9d` = `7a1d210`。
- 検証ツールの注意: `swift build` に `-Xswiftc -sanitize=address -Xswiftc -sanitize=undefined` と
  フラグを分けて渡すと sanitizer runtime だけがリンクされ **instrumentation が入らない**。
  `Scripts/fuzz/build-asan.sh` は `-sanitize=address,undefined` と 1 つにまとめており正しい。
- U1（当時の非対応、batch 13 で解消）: rar が `-s -ol` で書く symbolic link は
  "RAR 1.5(v20) -m0" + solid flag になるため、圧縮メンバより後ろに並ぶと
  `RAR4Reader.streamSolidEntry` の method 検査が群全体を拒否する。XADMaster は展開できるため
  移行時の差になっていた。この U1 は下記 batch 13 で解消した。
- 逆に XADMaster 側の欠陥も確定した。`m5-solid.rar`（RAR4 solid、24 メンバ）で XADMaster は
  10 メンバを 0 バイトで返すが、KaitoKit は rar 6.24 の展開結果と 24/24 一致する。同型は 8 書庫。

### RAR symbolic link の読み取り互換性（2026-09-08、batch 13）

- RAR4 の method 0x30 は solid group 構築から除外し、最後の圧縮 member を predecessor
  として維持する。task 仕様の RAR 6.24 black-box 測定では target 長 0 / 5 / 200 / 1000 と
  stored member 数を変えても後続圧縮データが一致し、window、table、距離、filter を含む
  共有状態への完全な no-op が確定している。solid flag、unpackVersion、サイズ一致では判別しない。
  stored member は従来の CopyDecompressor / AES 復号 / padding 切り詰め経路を使う。
- RAR5 redirection type 1 / 2 / 3 は header target の UTF-8 bytes を read / stream の内容とする。
  direct read と solid predecessor の捨て読みの双方に適用し、宣言サイズとの不一致は malformed、
  出力上限超過は limitExceeded とする。target は header CRC で検証済みであり、data-body の
  checksum は適用しない。公開サイズと type 4 / 5 の zero-body 動作は維持する（type 5 は 2026-09-20 に
  解決できる参照だけ `.file` へ変更）。
- 新規入力は task の実測仕様、既存 KaitoKit コード、RAR 6.24 の生成物と展開結果だけである。
  禁止対象の実装ソースは参照していない。小さな base64 fixture と出自を Tests/Fixtures に追加し、
  暗号化 stored、solid 再読と並行 stream、UTF-8 target、type 1〜3、サイズ不一致と上限を検証する。
- 検証（本コミットの受け入れとして host で実行）: 実測 fixture 17 書庫の全 entry が
  `rar6 x -ol`（symbolic link の target を含む）と完全一致。実ツール書庫 671 件の全数比較で
  判定が変わったのは 5 書庫（いずれも失敗→一致）だけで、内容不一致は引き続き 0 件。
  既存 corpus 87 書庫で `a70bd9d` と出力差 0。
- 残る 2 つの失敗は本修正の欠陥ではない。(a) `meta-solid.rar` の絶対 target を持つ
  symbolic link 2 件は、設計どおり拒否している（rar は作成する）。内容の読み取り自体は
  57 entry すべて成功するようになった。(b) target の末尾成分が 255 バイトを超える
  symbolic link は `Extractor.validateSymbolicLinkTarget` の `fstatat` が ENAMETOOLONG を
  返して失敗する。これは本修正の前から存在する Extractor 側の欠陥で、別途起票した。
- Swift 6.3.3 / 6.4 の全テストは 632 件、既存 skip 33 件、失敗 0。既存 corpus 51 書庫の
  SHA / 終了値と、password 付き 93 ケースは a70bd9d と差分 0。指定 59 seed の ASan/UBSan
  400 mutants と、新規 fixture 4 seed の password 付き 400 mutants は crash / hang / 所見 0。


### RAR5 長い password と長い symbolic-link target の訂正（2026-09-08、batch 14）

- 以前の「RAR5 は意図的に全 UTF-8 のみを維持する」という判断を、RAR 6.24 / 7.23 の
  56 書庫行列の実測に基づき撤回した。127 Unicode scalar 前置を優先し、全 UTF-8 を
  fallback として保持する。公開 API と 127 scalars 以下の入力 bytes は変更しない。
- base64 fixture で 127 / 128 の境界、かな、絵文字、`-p` / `-hp`、切り詰めない synthetic writer、
  結合文字、reopen / password reset、KDF work 上限、検査値なし / 破損を検証する。
- Extractor の final-leaf `fstatat(..., AT_SYMLINK_NOFOLLOW)` に限り ENAMETOOLONG を
  ENOENT と同じ扱いにする。NAME_MAX 超過の leaf は既存 symlink になれない。
  ENOTDIR は開いた directory と separator のない leaf という前提の破綻なので引き続き拒否する。
  1000-byte / multibyte target と危険な parent の回帰を追加し、既存 6 safety tests は変更しない。
- 入力は task の実測仕様、KaitoKit 自身のコード、RAR executable の生成物と展開結果だけであり、
  禁止対象の実装ソースは参照していない。
- 検証: Swift 6.3.3 は 639 tests（既存 skip 33）、失敗 0。Swift 6.4 は corpus 依存 suite が
  除外されるため 15 tests、失敗 0（従来の測定と同じ形）。環境の writable module cache と
  `--disable-sandbox` を使用した。spec のコマンドも原文どおり実行したが、無指定の SwiftPM
  build / test は host の `sandbox_apply: Operation not permitted` で失敗するため、release を
  同じ環境調整で再 build し、原文の matrix Python を再実行した。
  元の password で RAR5 48/48、RAR4 4/4 が成功。既存 RAR4 暗号化 50 書庫・67 ケースと
  wrong-password 8 ケースの終了値 / stdout / stderr は `kaito-a70bd9d` と完全一致。
  full-password synthetic writer の 2 書庫も同バイナリと一致する。
- 1000-byte target の再現は展開成功し、`len1000.rar` / `probe-link-then-same.rar` の各 4 entry は
  rar6 の展開木と type / file bytes / readlink target が一致。macOS `diff -r` は 0 終了だが
  dangling link を追って NAME_MAX の警告を出すため、lstat / readlink で独立に全件を比較した。
  指定 seed の ASan / UBSan 300 mutants と、full-password fixture の password 付き 300 mutants は
  crash / hang / sanitizer finding がすべて 0。`git diff --check` も成功。


### RAR5 の復号状態とヘッダ先読みの最適化（2026-09-08）

- 入力は指定の性能仕様書、malloc / bzero / pread の実測、KaitoKit 自身のコードのみ。
  XADMaster / The Unarchiver / unrar / 7-Zip / lhasa の実装ソースは参照していない。
  初期の探索で親ディレクトリを広く列挙し、作業対象外の隣接リポジトリにある
  エージェント向け指示ファイルのパス名を誤って取得した。これは対象ディレクトリの外に
  触れないという指示からの逸脱であり、同ファイルや実装ソースの本文は開かず、変更・実行も
  していない。以降の探索は KaitoKit と指定された一時ディレクトリに限定した。
- `RAR5Decoder.failure` はペイロードなしの `DecodeFailure?` に変更した。固定エラーは
  変換表で元の case / 文字列を再現し、動的な match 診断は数値だけを保持して throw 時に
  文字列化する。ブロック遷移・filter 処理で捕捉した `KaitoError` は cold storage に保存する。
  記号ループでは失敗タグ・bit cursor・保留 match・距離履歴・終了状態をローカルに保持し、
  正常・異常・filter / read 境界のすべてで defer により書き戻す。length / distance の
  小さな復号関数も inline 化した。境界検査、番兵、出力内容、公開 API は変更していない。
- 平文ヘッダ走査はボリュームごとに `ByteReader` を一度だけ作り、payload を seek して
  同じ先読みを再利用する。先読み容量は `min(16 KiB, options.limits.maxMetadataSize)`。
  メタデータ上限 0 でも元のヘッダ検証エラーを返すため、scalar 読取り用の最小 1 byte は
  保持する。書庫の申告サイズに基づく新たな確保はない。public `ByteReader` の容量と
  API は従来どおり。公開時に必要な formatSpecific の hex 文字列は Swift の radix 変換か
  `HexEncoding` で作り、Foundation の `String(format:)` を使わない。
- ゼロ埋めの特定: `sample <pid> 5 1` は環境のプロセス検査制限で失敗したため、一時的な
  dyld interpose 計測ライブラリで malloc / calloc / bzero のサイズ別回数と backtrace、
  pread の回数・要求 byte 数を採取した（計測コードは配布物に含めない）。100 回の open で
  256 KiB 級 malloc と bzero がそれぞれ **10,400 回**（最初に捕捉したサイズはそれぞれ
  262,176 / 262,144 bytes）。両 stack は
  `RAR5Reader.parseVolume → readBlock → ByteReader.init` を示した。bzero の発生源は
  この initializer の `[UInt8](repeating: 0, count: 256 * 1024)` と実測で確定した。
  修正後は両者とも **0 回**となり、16 KiB の初期化 **100 回**に置き換わった。
  同じ 100 open の pread は **10,700 → 10,400 回**、要求量は
  **2,666,211,000 → 164,534,300 bytes**。主な I/O 改善は payload の過剰な先読みを
  減らしたことで、隣接ヘッダの再利用による呼出回数削減も確認した。
- 計測は HEAD `e5c717d` を変更前に Swift 6.3.3 の release でビルド・保存し、同じ
  toolchain / flags の変更後と比較した。指定 `bench3/src/benchkaito.swift` を SwiftPM の
  KaitoKit object files に直接リンクし、framework や別プロジェクトは使用していない。
  extract は 1 回 open した reader の全 entry を順番に読んで都度破棄、初回だけ SHA を計算。
  各プロセスの初回を除外した中央値を取り、before → after を 3 巡交互に実行した。
  extract は各 11 reps、open は各 1,001 reps。ビルド・テストとの同時実行はしなかった。
  指定パスの `book-tiff-rar5.cbr` は、仕様書の 200 entries とは異なり実物は 100 entries
  （1 周 384,498,400 bytes）。新旧の全エントリ SHA 集約値も一致した。

| book-tiff-rar5.cbr | before 各巡 (ms) | after 各巡 (ms) | before 中央値 | after 中央値 | 改善 |
|---|---|---|---:|---:|---:|
| A: extract | 375.486 / 376.894 / 379.462 | 342.519 / 344.422 / 345.021 | 376.894 ms | 344.422 ms | 8.62% |
| B: open | 1.218 / 1.230 / 1.245 | 0.278 / 0.274 / 0.273 | 1.230 ms | 0.274 ms | 77.72% |

指定した他 6 ケースも before → after を各 3 巡交互に実行し、各プロセスの中央値の中央値で
比較した（各 9 reps、solid 7z のみ各 5 reps。初回除外）。全ケースの SHA 集約値は新旧一致。

| extract | before (ms) | after (ms) | 時間変化 |
|---|---:|---:|---:|
| book-rar5.cbr | 26.186 | 26.246 | +0.23% |
| book-rar4.cbr | 26.347 | 26.288 | -0.22% |
| book-tiff-rar4.cbr | 361.358 | 362.567 | +0.33% |
| book-solid.7z | 9321.025 | 9359.135 | +0.41% |
| book-deflate.cbz | 662.333 | 659.884 | -0.37% |
| book-lh5.lzh | 2083.533 | 2090.763 | +0.35% |

最大の遅延は 0.41% で、3% 以上の退行はなかった。A の 5%、B の 20% の改善条件を達成。

- 最終 release の `kaito sha` は、指定 2 ディレクトリの全 86 files（51 書庫と 34 uuencode
  files、1 一覧テキスト）で `kaito-b14` と stdout / stderr / 終了値が完全一致した。
  正常展開は 31 書庫。残りには暗号化、意図的破損、継続 volume 単体、書庫でないファイルが
  含まれ、これらは元と同じエラー結果の一致を確認した。正常展開できない入力について、
  展開後の内容まで確認したという意味ではない。
- 最終ソースの ASan / UBSan は指定の全 41 seeds から 300 mutants を生成し、各 8 秒上限で
  crash 0 / hang 0 / sanitizer findings 0。追加の回帰テストは、短い read、先読み境界を
  またぐ長いヘッダ、payload skip、上限内の I/O 再利用、不正な read count、各エラーの
  完全な文字列と再読時の保持、solid / filter 境界の状態保存を検証する。

- 最終ソースで Swift 6.3.3 (`DEVELOPER_DIR=/Applications/Xcode.app`) と Swift 6.4 の
  `swift test` はいずれも 643 tests、既存 skip 33、失敗 0。6.4 は KaitoKit 628 と compat 15
  の別 bundle として全件実行した。書込み可能な module cache と `--disable-sandbox` を
  使用し、6.4 の scratch path は通常の SwiftPM build と分離した。
  `git diff --check` も成功。HEAD は `e5c717d` のままで、commit / bd / --resume は実行していない。
- 測定・検証ログと再実行用ハーネスは `/private/tmp/kk-rar5-perf/` に保持した。
  `accepted-{a,b}.jsonl` が各巡の全測定値、`regression-*.jsonl` が他形式の測定値、
  `alloc-{before,after}.txt` が malloc / bzero stack と I/O 統計、`alloc-profile.c` が
  計測ライブラリのソース。`final-test-{633,64}.log` / `final-fuzz.log` /
  `sha-comparison.json` が最終検証の詳細。指定された性能・出力比較・テスト・sanitizer の
  受入条件に未達はない。作業範囲の制約逸脱は上記に別途明記した。

### CRC-16/ARC carry-less multiply folding（2026-09-09）

新規タスクとして clean な `66bc07a` から開始し、指定 `kk-crc16-spec.md` の全文を読んだ。
変更は CRC16、既存 C bridge に追加する小さな helper、Tests、設計記録、CHANGELOG に限定する。
公開 API、初期値 0、final XOR なし、逐次 update の意味論は変えない。
禁止対象の実装 source、および zlib / isa-l / libdeflate の CRC 実装は参照・転記していない。
隣接リポジトリへのアクセス、課題管理コマンド、commit、既存スレッドの再開は行っていない。

**実装入力と参照資料**（CRC algorithm / 定数は以下の独自導出による）:

- ユーザー指定 `kk-crc16-spec.md` と `66bc07a` の `Core/CRC16.swift` の reflected recurrence。
- Arm, [Neon Intrinsics Reference — Polynomial multiply](https://arm-software.github.io/acle/neon_intrinsics/advsimd.html#polynomial-multiply-1):
  `vmull_p64` / `vmull_high_p64` と PMULL / PMULL2 の対応・64 × 64 → 128 bit の命令仕様。
- Intel, [Intel 64 and IA-32 Architectures Software Developer’s Manual, Vol. 2B](https://www.intel.com/content/dam/www/public/us/en/documents/manuals/64-ia-32-architectures-software-developer-vol-2b-manual.pdf),
  PCLMULQDQ、pp. 4-241〜4-243、および [Intel Intrinsics Guide](https://www.intel.com/content/www/us/en/docs/intrinsics-guide/index.html):
  carry-less 積、immediate 0x00 / 0x11 の lane 選択、legacy XMM 命令の仕様。
- Apple, [Addressing architectural differences in your macOS code](https://developer.apple.com/documentation/apple-silicon/addressing-architectural-differences-in-your-macos-code):
  CPU feature を `sysctlbyname` で実行時照会する方針。
  `hw.optional.arm.FEAT_PMULL` の実機照会は成功、値 1。

**独自導出**:

GF(2)[x] の商環で `Q(x) = x^16 + x^14 + x + 1 = 0x14003` と置く。
`x * 0xA001 = Q(x) + 1` なので、元の reflected bit step
`T(c) = (c >> 1) XOR ((c & 1) ? 0xA001 : 0)` は `c * x^-1 mod Q` である。
これは体であるという仮定を必要とせず、Q の定数項が 1 なので x の逆元がある。
入力の最初の bit を x^0 とする little-endian 多項式 B、bit 数 n、初期状態 c について、
CRC は `(B XOR c) * x^-n mod Q` となる。

128-bit representative `A = L + x^64 H` を d bit 先へ進める fold は
`CLMUL(L, x^-d mod Q) XOR CLMUL(H, x^(64-d) mod Q)`。
代表元は都度 16 bit へ reduce せず、次の 16-byte block と XOR する。
定数は `T^d(1)` から算出し、第三者の定数表を使用しない:

| 距離 d | low の乗数 | high の乗数 |
|---|---:|---:|
| 128 bits | 0x90C1 | 0xCCC1 |
| 512 bits | 0xF0C1 | 0xBFFA |

4 本の独立 lane が各 64-byte group 内の同じ位置を処理し、512-bit fold で依存鎖を分散する。
初期状態は最初の lane の low bits にだけ XOR する。最後に 128-bit fold 3 回で lane を順序どおり
結合し、残る完全な 16-byte block を処理する。最後の代表元 16 bytes の CRC を既存 slicing
表で計算すれば、必要な `x^-128` と 16-bit reduction が同時に得られる。
元入力の 0〜15 byte の末尾は Swift の既存 slice-by-eight / byte loop が処理する。
`Tests/Measurement/crc16/CRC16Constants.py` は逆べきの積を独立した多項式長除算で検査し、
両 fold の全 128 basis vectors（合計 256）について恒等式を確認する。

`Sources/CBzip2/CRC16Folding.h` は既存の private C module を介して命令 intrinsic を使うための
header-only helper。`shim.h` に include を 1 行追加し、Package.swift / product / binary target
を変えない。arm64 は PMULL feature、x86_64 は CPUID leaf 1 ECX bit 1 を実行時に判定し、
`Core/CPUFeatures.swift` の immutable static が process で一度だけ評価して保持する。arm64 の照会失敗・未対応値は false。
対象命令を使う helper にだけ `target("aes")` / `target("pclmul")` と `noinline` を指定し、
未対応 CPU で呼ばれない境界を保つ。x86 は AVX を要求しない legacy PCLMULQDQ を使用する。
64 bytes 未満、および対象命令が無い場合は現行 slice-by-eight にフォールバックする。
テスト用の内部入口は任意 seed と folding=false を許すが、true でも実行時 feature check を省略しない。

hot loop に heap allocation はない。16-byte load は memcpy による unaligned / alias-safe な
読取りで、開始時 64 bytes、以後残り count によって各 group / block 全体の存在を確認する。
count は検証済み Swift buffer 長から 16 の倍数へ切り下げ、減算は残量チェック後だけに行う。
末尾の read-ahead、padding 仮定、入力 buffer への書込みはない。借用する immutable slicing
表は従来どおり一度だけ初期化し、最終 reduce の scratch は固定 16 bytes の stack storage。

**実測**（Apple M4 Max、Swift 6.3.3 release / standalone `swiftc -O`、decimal GB/s）:

変更前 HEAD を release build して保存した `kaito-before` と変更後を交互に 3 巡実行。
CLI は仕様書どおり `kaito bench ARCHIVE 3`、各プロセスの extract-median の中央値を比較する。
CLI の既存仕様どおり、各巡は 3 回の読取りから中央値を取り、全 entry の Data を保持する。
テスト・build・corpus 比較との同時実行はしない。

| 展開 | before 各巡 ms | after 各巡 ms | before 中央値 | after 中央値 | 短縮 |
|---|---|---|---:|---:|---:|
| store.lzh（367 MiB 相当） | 166.595 / 166.091 / 167.109 | 45.329 / 45.556 / 46.036 | 166.595 ms | 45.556 ms | 72.65% |
| book-tiff-lh7.lzh | 347.216 / 351.121 / 349.948 | 227.758 / 226.082 / 233.489 | 349.948 ms | 227.758 ms | 34.92% |

仕様書が指定する既存 `scratchpad/bin/kaito-r3` との交互 3 巡も別途実行した:

| 展開 | r3 各巡 ms | after 各巡 ms | r3 中央値 | after 中央値 | 短縮 |
|---|---|---|---:|---:|---:|
| store.lzh | 166.917 / 166.743 / 166.537 | 46.227 / 50.864 / 45.924 | 166.743 ms | 46.227 ms | 72.28% |
| book-tiff-lh7.lzh | 354.149 / 347.704 / 354.462 | 232.577 / 227.660 / 227.558 | 354.149 ms | 227.660 ms | 35.72% |

マイクロベンチは `Tests/Measurement/crc16/CRC16Bench.swift`。旧 source を変更前に保存し、同じ harness / flags
で旧・新 binary を生成する。1 warmup 後、累積 update を 7 samples 計測し、中央値を取る。
入力生成 / mmap / copy は計測外。計測済み全 pass の CRC を出力し、最適化による計算除去を防ぐ。
さらに旧→新を交互 3 巡実行して各中央値の中央値を採る。旧・新の全 checksum は一致した。

| 入力長・内容 | slice-by-eight GB/s | folding GB/s |
|---|---:|---:|
| 64 bytes、固定 seed の擬似乱数 | 2.743 | 3.897 |
| 128 bytes、同上 | 2.868 | 7.016 |
| 256 bytes、同上 | 2.942 | 11.633 |
| 4 KiB、同上 | 2.990 | 30.998 |
| 64 KiB、同上 | 3.005 | 34.066 |
| 1 MiB、同上 | 2.991 | 33.277 |
| 16 MiB、同上 | 2.980 | 33.444（11.22 倍） |
| 16 MiB、実 store.lzh の先頭 bytes | 2.979 | 30.718（10.31 倍） |

16 MiB 擬似乱数の各巡は旧 2.980 / 2.989 / 2.974、新 33.444 / 28.780 / 33.584 GB/s。
実 bytes は旧 3.013 / 2.967 / 2.979、新 30.362 / 30.718 / 30.860 GB/s。
開始境界は 16 / 32 / 48 / 63 / 64 / 65 / 80 / 96 / 112 / 127 / 128 bytes を実測し、
helper が扱える最小長 64 bytes ですでに高速なため 64 を採用した。64 未満は元の loop だが
dispatch の固定費は残り、16 bytes は 2.179 → 1.983 GB/s（約 0.73 ns/update の増加）。
小入力を 3 倍高速化したという主張はしない。

**検証結果と再実行**:

- 0〜4096 の全長、64 KiB / 1 MiB / 16 MiB、seed 0 / 0xFFFF / 擬似乱数で旧 slicing と一致。
  1-byte、素数長 257 / 4093、16 / 64 / 128 / 64-KiB 境界前後での分割 update も一致する。
  全長検査で offset を 0〜63 に巡回させ、別途 guard page 直前・直後の buffer で端点を検査する。
  既存の bit-serial oracle / `123456789` → 0xBB3D も維持する。
- Swift 6.3.3 / Swift 6.4 とも 646 tests、既存 skip 33、失敗 0。
  6.4 は KaitoKit 631 と compat 15 の別 bundle を全件実行した。
- Swift 6.4 の `swift build --arch x86_64 --product kaito` は成功（sandbox/cache 調整あり）。
  Swift 6.3.3 でも x86_64 の全 test target を build し、CRC 5 tests を Rosetta 上で実行して失敗 0。
  SwiftPM 自身の test discovery helper は host arm64 で動いて x86-only bundle を拒否したため、
  同じ bundle を `arch -x86_64 .../usr/bin/xctest -XCTest CRC16FoldingTests,CRC16Tests` で実行した。
  C helper の単独 ASan/UBSan は arm64 と x86_64（Rosetta）で各 16,192 cases、所見 0。
  物理 Intel マシンの性能測定や、実際に命令が無い CPU 上での実行は行っていない。
  software fallback は同じ一致行列で明示的に強制して検証した。
- 指定 `kaito sha` 比較は stdout / stderr / exit status をすべて比較する。
  仕様書の直下 glob では 20 files（18 正常）で差分 0。ただし lha-corpus の本体が subdirectory
  にあるため、そこも再帰的に全 228 files（227 書庫 + paths.txt）を比較して差分 0。
  合計は重複を除いて **246 書庫、正常展開 233、既存エラー一致 13**、一覧テキスト 1。
  13 書庫は password 未指定、未対応 pm1 / pm2 / lh2 / lh3、4 GiB limit、意図的な truncation。
  これらについて展開後の全 bytes を検証したという意味ではない。store.lzh の SHA も別途一致。
- 指定 41 seeds から ASan/UBSan mutant 300 件、timeout 8 秒で crash 0 / hang 0 / finding 0。
  Swift の `-sanitize=address,undefined` だけでは imported C helper が計装されないため、
  `-Xcc -fsanitize=address,undefined` も必須とし、IR と fuzz binary の逆アセンブルで helper 内の
  ASan / UBSan 呼出しを確認した。既存 `Scripts/fuzz/build-asan.sh` / `run-mutants.sh` は変更せず、
  build に C flag を補う wrapper から実行した。再実行用は `Tests/Measurement/crc16/CRC16Fuzz.sh`。
- 通常の無指定 SwiftPM build は既定 module cache の書込み制限で失敗した。
  `CLANG_MODULE_CACHE_PATH` / `SWIFTPM_MODULECACHE_OVERRIDE` を `.build/crc16-work/cache` にし、
  `--disable-sandbox`、toolchain ごとの scratch path、repository 内 TMPDIR で検証した。
  製品に sandbox 設定や toolchain 固有 flags を追加していない。
- 再実行手順は `Tests/Measurement/crc16/README.md`。実測全 samples、SHA 全行、全テスト、fuzz、build
  のログと before binary / source は `.build/crc16-work/` に保存した（git 管理外）。
  `summary.json`、`micro-{final,real}.jsonl`、`bench-{head,r3}.jsonl`、
  `sha-{r3,lha-r3}.jsonl`、`test-{633,64,x86-direct}.log`、`fuzz.log` が主要記録。

16 MiB の 3 倍 / 8 GB/s、stored の 30% / 120 ms、TIFF lh7 の 15% / 300 ms、
指定 SHA 比較、両 toolchain のテスト、x86_64 build、300 mutants の受入条件を達成した。
上記の既存エラー書庫とハードウェア実機の検証範囲は区別する。

### 7z の編集用 snapshot（2026-09-26）

`@_spi(SevenZipEditLayout)` の `ReaderOptions.recordsSevenZipEditLayout` は既定 false。
有効時だけ既存の解析で FILETIME の UInt64、生の coder flags、FilesInfo の property 順、
header の符号化、開始 header の version と範囲を記録する。名前の byte 配列は公開 entry と共有する。
folder graph は既存の解析結果を使い、`sevenZipEditingSnapshot()` を呼んだ時に SPI 値へ写す。
snapshot は Sendable の値で source を持たず、accessor は読取り・password 要求・取消し検査を行わない。
`sevenZipHeaderIsEncrypted()` は `sevenZipEditingSnapshot()?.header.isEncrypted` と同じ値を、main streams と file の値を作らずに返す。
snapshot が nil になる条件では、これも nil。
`reopen()` は生値の記録を共有し、source の再読や記述子の追加を行わない。

全範囲は 7z 署名を原点とし、SFX の prefix は `baseOffset` に分離する。
option が false、7z 以外、volumeSet のある分割巻、ConcatenatedByteSource では snapshot は nil。
archive properties、additional streams、external data、未知の file property は最初の理由を記録する。
既存の受理条件やエラーは変更せず、二つの空 header は空の snapshot、next header のない 32 byte の
書庫は従来の `malformed("empty 7z next header")` になる。encoded header は複数 folder / pack を保持し、
AES と Copy 以外の coder がある場合だけ `isCompressed` を返す。

`sevenZipDecryptedPackedStream(folder:packedInput:)` は記録 option に依らず使える。
packed input を直接読む 1 入力・1 出力の AES coder に限り、その出力長までの圧縮済み平文を返す。
既存の AES decoder、key cache、cycles 上限、PackInfo CRC 検証を共有する。
鍵は現在の `ArchiveReader.password` から導き、provider は呼ばない。範囲外は `notFound`、
直接 AES に入らない input は `malformed`、password が無ければ `passwordRequired`。
展開と出力 CRC の照合は行わず、誤った password を検出しない。

公開 API とその init は SPI の追加で変えない。
凍結した 33 fixture と変更前の公開値 golden、構造・AES の独立した期待値、release の 10 万件計測は
[検証記録](verification/2026-09-26-sevenzip-edit-layout.md)を参照。

### LHA の raw 配置 SPI（2026-09-26）

GyoshukuKit の LHA 編集は `@_spi(LHARawLayout)` で import したときだけ使える
`ArchiveReader.lhaRawLayout()` と `LHAArchiveLayout` を使う。公開 initializer は持たず、
`archiveLength`・`firstHeaderOffset`・`endOfMembersOffset`・`terminator`・`trailingBytes` と
`memberCount`・`unpublishedMemberCount` を返す。`member(at:)` は書庫の順の位置を取り、
`LHAMemberLayout` の `headerRange`・`dataRange`・`headerLevel`・`method`・`osID`・`crc16`・
`entryIndex` を必要な分だけ作る。範囲外は `KaitoError.notFound("LHA member position \(position)")`。
範囲は SFX を含む source 先頭からの絶対位置。level 1 の header は拡張 header の列を含み、
data は skip size から拡張を除いた長さ、または 0x42 の 64 bit サイズ。OS-9 `K` は実効 header 長を使う。

解析済みの公開 record 配列は reader と返却値で共有する。headerOffset は直前の member の data 終端から
求め、公開 record には OS ID だけを追加する。公開しない member の record と書庫内の位置だけを別配列に
残し、二分探索で公開 entry の index に対応付ける。通常の書庫には entry ごとの対応表を持たせない。
返却値は reader の寿命から独立した Sendable の値で、`reopen()` も同じ配列・終端を読み直さず共有する。
ByteSource・FormatReader の要件、ReaderOptions の項目、reopen 時の記述子数は変えない。

`LHAArchiveTerminator` は `.zeroByte(offset:)`・`.emptyNameDirectoryMember(range)`・`.endOfFile`。
空名の `-lhd-` 終端は member 数に含めず、その後ろは読まない。LArc・匿名 member のある書庫に加え、
作成 OS 指定のない level 0 の最終 member の非空本文が物理 EOF で完結するときも `.endOfFile` を返す。
level 2 の header 長の下位 byte が 0 の tl-S11 は zeroByte で止まる。
`LHATrailingBytes` は zeroByte の後ろだけを分類し、長さ 0 は `.none`、65,536 以下はまとめて読んで
`.zeros(count:)` / `.nonZero(count:)`、それより長ければ読まず `.unchecked(count:)`。
zeroByte 以外では `.notApplicable`。短い read は残りを読み、読み取りの失敗は KaitoError を返す。

LHA 以外、`recoverDamagedArchives`、`volumeSet != nil`、または ConcatenatedByteSource では nil。
recovery では終端・非公開 member の記録を作らない。SPI は password を要求せず、取消しを検査しない。
既存の open の検査・受理条件、全 entry の公開値・formatSpecific・nameEncoding、
LHA の公開 `rawRecord(of:) == nil` は変えない。凍結した Step 0 の全 31 fixture と既存の LHA fixture 3 件を、
`TZ=Asia/Tokyo` の全項目 JSON・内容 SHA-256・エラーで比較する。

SPI は SemVer の公開契約外。ただし GyoshukuKit の 0.x の依存を考慮し、0.x の間は追加だけ
（削除・改名・型の変更をしない）とする。破壊的変更は GyoshukuKit と同時に release する。

### ZIP の生レコード範囲 SPI と local header の先読み（2026-09-25）

GyoshukuKit の ZIP 編集は `@_spi(ZipRawLayout)` で import したときだけ使える
`ArchiveReader.zipRawRecordLayout(at:)` と `ZipRawRecordLayout` を使う。公開 initializer は持たず、
`recordRange` / `payloadRange` / `hasDataDescriptor` / `centralHasZIP64Extra` / `localHasZIP64Extra`、
および両 ZIP64 marker の論理和である `isZIP64` を返す。範囲は SFX を含む source 先頭からの絶対位置。
`.expose` では index が CD 順に一致する。`.merge` / `.hide` は公開 entry の index を内側へ写し、
resource fork は nil。未完の entry、ZIP 以外、native layout のない `.001` 連結も公開 rawRecord と同じ nil。

公開 `rawRecord(of:)` の二つの同一性比較は維持する。SPI は index を直接受けるため比較だけを省き、
同じ local cache と local 順の prefix 検証を使う。署名・暗号 flag・strong encryption・ZIP64 サイズ・
CD / entry の重なり・descriptor の幅と内容・署名ありなしの曖昧さを従来と同じ順で検証し、同じエラーを返す。
password を要求せず、取消し検査を追加しない。既存の open の取消し検査と reopen の契約は維持する。
公開 rawRecord の CRC 文字列は `0x` と小文字 8 桁を直接構築する。

local header の先読みは reader ごとの前方専用窓。初期 32 KiB、成功ごとに倍増し最大 256 KiB、
さらに `maxMetadataSize` 以下に抑える。local 順で次の offset（最後は CD / source length の小さい方）までの
span が `min(4 KiB, 実効容量)` 以下の record だけをまとめる。SFX prefix、CD、長い payload は読まず、
成功した埋めで同じ byte を二度読まない。固定部から始まる単調な検証だけが窓を進め、extra と descriptor は
要求された byte 数だけを返す。最後の record の検証完了後に buffer を解放する。
`ByteSource.read(into:at:)` のみを使い、短い read は繰り返す。throw / 0 以下 / 残りを超える返り値では
この reader の先読みを止め、従来の exact read が返す値・エラーを採る。reopen は方針だけを引き継ぎ、窓と可変 cache は空から始める。

CD 解析ごとの 8 枠 FIFO cache（`BoundedFIFOCache`。hit しても順は変わらない）が `formatSpecific` を COW で共有する。key は実方式、versionMadeBy、flags、
暗号種別、AES strength、symlink の有無。論理 metadata の費用は共有時も全 entry に従来どおり課金する。
rawRecord と AppleDouble が辞書を追加編集しても、共有元の公開値は変わらない。

pathComponents は `PathComponentSplitter`（7z と共有）が作る。連続した UTF-8 storage を一回走査し、直前と同じ directory prefix の配列を再利用する。
prefix は長さと byte 列で比べ、NFC / NFD を同一視する String の等価比較は使わない。
連続 storage がない bridged String は従来の split 式を使う。空の要素を省く規則と path component の上限は維持する。

SPI は SemVer の公開契約外。ただし GyoshukuKit の 0.x の `from:` 依存を考慮し、0.x の間の
`ZipRawLayout` は追加だけ（削除・改名・型の変更をしない）とする。破壊的変更は GyoshukuKit と同時に release し、
依存の下限も上げる。framework の公開 `.swiftinterface` には出ないが、同梱 binary `.swiftmodule` からは
SPI import により到達できる。P1b の追加も同じ group に置き、本 SPI の範囲・検証の意味は変えない。

P1b は layout に `encryption: ZipRawEncryption`、`storedCRC32`、`compressionMethod` を追加する。
暗号は CD の flag と 0x9901、CRC は CD の保存値（AE-2 は 0）、方式は AES extra を解いた実方式。
`zipStoredPayloadStream(at:aesKey:)` は暗号 header / salt / verifier / HMAC を除いた保存 byte を返し、
展開と CRC 照合を行わない。ZipCrypto の照合値は従来どおり local の bit 3 に応じて DOS 時刻か CRC から取る。
誤 password が 1 byte の照合値を偶然通る場合は保存 stream が成功するので、呼出側で展開後の CRC を検証する。
AES の verifier は stream 作成時、HMAC は最終 chunk を返す前に照合する。保存 stream は XZ でも staging しない。

`ZipAESKeyMaterial` は salt（8 / 12 / 16 byte）、強度（1 / 2 / 3）、鍵 2 本と verifier 2 byte の導出結果を持つ。
initializer は強度と長さを検査し、`derive(passwordBytes:salt:strength:)` は既存と同じ
PBKDF2-HMAC-SHA1（1,000 回）を共有する。状態を持たないので導出だけを並行実行できる。
材料を渡した読取は password / provider を使わず、entry の salt・強度を照合し、鍵 cache を参照・更新しない。
`zipStream(at:aesKey:)` は通常の stream と同じ復号・展開・CRC / HMAC・出力予算の検査を行う。
材料の salt・強度が entry と異なる場合、または AES 以外に材料を渡す場合は `malformed`。
両 stream SPI は範囲外に `notFound`、未完の entry・native layout のない `.001`・ZIP 以外・
`.merge` の resource fork に `unsupportedMethod("ZIP stored payload")` を返す。

公開値の凍結、差分 fuzz、I/O と Release の測定は
[検証記録](verification/2026-09-25-zip-raw-layout.md)を参照。

### tar の member 配置・圧縮 tar の区切りの地図・継ぎの検証（2026-09-25）

S12 / P3-K 段階 A は `@_spi(TarEditLayout)` の材料を、S14 / 段階 B は継ぎの出力を検証する
`openSplicedCompressedTar`（K5）を追加する。書き手や公開の判断は含めない。
`ReaderOptions.recordsTarEditLayout` の既定は false。public initializer、entry の全公開値、
検査とエラーは変えず、有効にした tar open だけが配置と地図を記録する。

`TarLayoutStorage` は member ごとに群の先頭・本体 header・格納本文の先頭・詰め物の終わりの
UInt64 四つ（32 B）を持ち、本文長は既存の Record 配列を COW 共有する。局所拡張 x / X / L / K は
次の member の群に含め、g は独立した範囲にする。g の値は以後の member に継続して効き、末尾に追加する
member にも適用されるので、書き手は追加時にもその状態を引き継ぐ。旧 GNU S の拡張 block は header 群、GNU sparse 1.0
の map は本文に含める。群と g が最初の zero block までを隙間なく覆うことを構築時に検査する。
recovery、局所拡張と member の間の g、AppleDouble wrapper、内部の不整合では理由付きで配置を返さない。
open の成否は変えない。`headerGroup(ofMember:)` は必要な群だけを既存の checksum・数値・PAX・sparse・
hard-link 判定と limits で読み直し、保存した境界との食い違いを拒否する。
`trailingBytesAreZero()` は EOF 以後を 1 MiB ずつ読む。名前の NFC / NFD 衝突や `._` の編集方針は GK / KF の責務。

地図は既存の staging の一度の復号から採る。gzip は Z_BLOCK の非最終・byte 境界・空 block の停止を
同期点にし、走る image CRC と圧縮範囲の CRC-32 を保持する。同じ image offset は後の点へ正規化するが、
先頭 (headerLength, 0, 0) は動かさない。停止の上限を越えたら Z_NO_FLUSH に戻す。bzip2 は検証済みの
独立 stream、xz は既存 validator の block / Index / footer を使う。圧縮 CRC は復号器が消費した byte
（並列 bzip2 では worker が全 byte の消費を検証した区間）から計算し、原本を再読しない。
地図の上限は 1,048,576 区間、gzip の停止は 1,048,576 + 出力 byte / 4,096。
staging 成功後、圧縮と image の隙間のない被覆、image 長、gzip trailer、xz Index との整合を検査する。
複数 gzip member、複数 xz stream / padding、上限、不整合は理由付きで地図を返さず、復号は続ける。
第三者の CRC64 xz にも地図を返し、継げるかどうかは GK が判断する。

snapshot は Sendable の値で、元の archive と復号済み image の双方を保持する。reopen は解析・配置・地図・
記述子を共有し、読み直さず、記述子を増やさない。option on の圧縮 tar の reopen は元の圧縮 source の寿命も
延ばす。メモリ staging と unlink 済み一時ファイルのどちらも同じ契約。分割巻、cpio、pbzx、tar 以外は snapshot を作らない。
ByteSource の要件は変えず、FileByteSource の内部 fstat または SPI の ByteSourceFileIdentityProviding から
dev / inode / size / mtime を採る。解析・復号の前後で異なれば同一性と地図を破棄する。
ctime は rename・chmod・xattr でも変わるので採らない。パスを別 inode に替えても保持 fd の同一性は変わらず、
パスとの照合は呼出側が行う。HFS+ / FAT / exFAT の時刻粒度やネットワークの属性 cache ではこの補助検査が弱い。
継ぎの証明は圧縮 CRC に依る。残る危険は区間あたり 2^-32 の偶然の一致であり、故意の改竄を防ぐ認証ではない。

K5 が証明するのは「output の圧縮 byte が合成 image I′ に復号されること」であり、意図した編集かどうかは
KF が member を計画と照合する。base の archive は読まず、`archiveIsUnchanged()` も条件にしない。
reused の各区間を 1 MiB ずつ読んで、base の open で消費した圧縮 byte の CRC-32 と照合する。
同じ inode・長さ・復元した mtime の原本から別の byte を運んでも digest が違えば拒否する。
output の同一性が取得できるときは検証の前後でも比較する。取得できない source は byte の証明だけを使う。
全体の open と同じ detector・圧縮 tar hint・単一 stream の metadata 検査・TarReader・AppleDoubleReader を使い、
新しい出力予算を作る。recovery は拒否し、合計 image が maxEntrySize を超えれば従来と同じ entry size エラーにする。

gzip は base image を一度読み、区間ごとの CRC を地図の累積 CRC の差分と照合して、内部の点のずれも拒否する。
再利用の直前の最大 32 KiB を比較する。
p = 0 の再利用は窓が空なので、先頭への追加にも使える。encoded は raw inflate の Z_BLOCK で検証し、
途中の橋は非最終・byte 境界・空 block、最後は入力をちょうど消費して STREAM_END となることを要求する。
最後が reused なら base の最終 block を含むことも要求する。
全体の CRC と ISIZE の下位 32 bit を trailer と比較し、地図は K2 と同じ正規化を使う。
bzip2 は独立 stream の digest を照合し、encoded だけを既存の直列 decoder に通す。
xz は全体の header・block・LZMA2 枠・Index・footer を既存 validator で歩き、Index CRC を追加で検証する。
reused の block のサイズ列を比較し、CRC32 check なら base image も自己検査する。encoded は対象 block だけの
Index/footer を付けて Apple の既存 decoder で検証する。stream flags の base との一致は reused がある場合だけ要求し、
全体の再符号化では有効な none / CRC32 / CRC64 / SHA-256 を受理する。

encoded の全出力は SingleFileMaterializer の一つの staging にまとめる。過去の合成は葉まで平らにし、
Data の葉は slice の長さではなく保持する Data 全体の長さを一度ずつメモリ予算へ数える。
断片が 1,024 超、葉が 8 超、または今回のメモリ上限を超えれば、一つの新しい staging へ順に写す。
連鎖した合成は写すまで最大 8 葉を意図して保持する。ファイルの葉は unlink 済み fd で、古い葉は以前の image 全体を
保持するが、この有界な保持は漏れではない。取消しは圧縮 digest と image の自己検査の 64 MiB ごと、
encoded と写しは既存 materializer の read ごとに検査する。取消し・I/O・資源・tar 解析のエラーはそのまま、
その他の検証失敗は reason・segmentIndex・underlying を持つ TarSpliceVerificationError として返す。

圧縮 tar / cpio の bzip2 staging、単独 bz2、条件を満たす ZIP / 7z の並列経路では、単一 stream 内でも block ごとに並列化する。
消費側（`Bzip2BlockScanner`）は 1 MiB の読み取り窓と 9 byte の重なりで BZh[1-9] の stream 始点、
bit 単位の block magic 0x314159265359 と EOS magic 0x177245385090（各 8 通りの bit 位置）を一度に探す。
4 byte ごとに、開始位置 4 候補に共通する 2 byte を 64 KiB の表で引き、該当時だけ全桁を照合する。
表の作成時に同じキーから異なる候補が出ないことを検査する。開始位置の 4 byte ごとに高々 1 個なので走査順は bit 順となる。
1 block を 1 run とし、「stream header（同じ level 桁）+ byte 境界へ寄せた block の bit 列 + EOS magic + block CRC
（空 stream は 0）+ 0 詰め」の独立した stream に組み直して worker（libbz2）へ渡す。元の stream の結合 CRC は
block CRC を rotl 1 で畳み EOS で確認する。worker は END と区間全体の消費が一致したときだけ成功し、
順番に出力する。地図の記録は stream 単位のまま: stream の最後の run を出し終えたときに stream 全体の圧縮範囲・出力合計・level・
圧縮 byte の CRC32 を `appendBzip2` で記録するので、単一 stream の地図は直列経路と同一。
偽の magic、失敗した run、結合 CRC の不一致、途中の END、切断、8 MiB の圧縮 / 16 MiB の出力上限は直列経路へ戻る。
libbz2 は bit 位置から再開できないので、復帰は失敗した run を含む stream の byte 境界の始点から従来の decoder を再開し、
その stream から既に返した byte 数（CRC で検証済みの block 出力なので同じ prefix）を読み捨てる。
エラー前に返せる byte 数は入力の分け方で変わりうるが、両方とも同じ復号列の prefix となり、staging は失敗時に全体を捨てる。

投入数 W は要求並列数と、予約予算から走査分（圧縮上限 × 4 + 1 MiB + 10 byte）を引いて
1 job の圧縮・出力上限の和（最大 24 MiB）で割った値の小さい方。W < 2 では直列で処理する。
予約は、走査分と W 個の job の分まで縮めて残りをすぐ返す。
RLE により 1 block の出力は level × 100,000 byte を超え得る。予約上限を変えず、出力は 256 KiB ずつ必要な分だけ確保する。
内部の Diagnostics で worker 数と領域予約を計数する。
待機は 50 ms ごとに既存と同じ CancellationError を検査する。deinit / 取消しは放棄を通知し、worker は
256 KiB の出力ごとに観測する。deinit は worker を待たない。共有状態は reader ごとの lock で守り、global の可変状態は置かない。

圧縮 tar / cpio の xz staging も並列化する（2026-09-29、`ParallelXZDecompressor`）。仕事の表は走査ではなく `XZResourceValidator` が
検証した block の表（`XZStreamLayout`）から作るので、偽の境界も直列への「復帰」もない。job は連続した block の run で、出力の合計が
下記の目標を超えない範囲でまとめる。GyoshukuKit が大きな member の前に置く 512 byte の header だけの block は
こうして隣の block と同じ job になる。worker は run を stream header + block の byte 範囲 + 合成した Index / footer
（`XZSyntheticStream`、継ぎの検証と共有）の独立した stream に組み直した時と同じ結果を返す。LZMA2 だけの chain は KaitoKit の LZMA2 decoder で
期待 size の領域へ直接復号し、失敗した job とほかの filter を含む chain は、組み直した stream を `XZDecompressor`（Compression）で復号して
その結果を採る。size と終端が一致したときだけ成功とする。最後の job が元の Index の CRC32 を確かめる。
job ごとの保持量 = 出力 + 圧縮 byte。job の出力の目標は、最大の block・1 MiB・「16 MiB と、全体の出力 ÷ (要求並列数 × 2) の小さい方」のうち最大の値。
W は要求並列数、job の数、予約 ÷ 保持量 − 2 の最小の値で、予約は (W + 2) × 保持量まで縮める。W < 2、block が 1 つ、
連結 stream のときは直列で復号する（`xz -T1` の出力はここに落ちる）。RISC-V filter を含む stream は常に KaitoKit の decoder の直列で、
それ以外の直列は LZMA2 だけなら KaitoKit の decoder、ほかは Compression（展開後の合計が `maxEntrySize` を超えるか、container の宣言と違う stream も Compression）。
保持する領域は (W + 2) × job の保持量以下。出力は job の順に 256 KiB ずつ返し、worker の失敗はその job の番が来たときに表に出す
（エラー前に返せる byte 数が分け方で変わりうるのは bzip2 と同じ）。枠の走査は開く時の一回だけで、tar の区切りの地図は、
その配置（`XZStreamLayout`）を `replay(into:)` で recorder に渡して `beginXZ` / `appendXZ` / `endXZ` を出し、各 block の圧縮範囲全体を
出力の順に `consumeXZ` へ渡すので、直列経路と byte 単位で同じ地図になる。単独の `.xz` の entry stream もこの decoder を通る。
ZIP method 95 は、暗号化が無く、展開後の長さが分かり、入力の遅延が `.high` でなく、`decodeThreads` が 2 以上の時に使い、それ以外は `XZDecompressor` で復号する。
pbzx の chunk、xar、継ぎの検証も `XZDecompressor`（RISC-V 以外は Compression）。UDIF の XZ chunk は `XZDecompressor.makeSerial` が
同じ規則で直列の decoder を選ぶ。

TarEditLayout は 0.x の間は追加だけとし、削除・改名・型変更が必要なら GK と同時に release して依存下限を上げる。
公開 swiftinterface には出さない。全公開値の frozen golden、各段の回帰・差分 fuzz、TSan / ASan、Release と
負荷付きの計測は [段階 A](verification/2026-09-25-tar-edit-layout.md)・
[段階 B](verification/2026-09-25-tar-splice-verification.md)の検証記録に残す。

## codec の CPU 最適化（2026-11-05）

独立 modern LZ4 frame は、文法と展開後サイズを検証した block を Apple decoder で復号する。block 表の読み取り後、
最大 `workers` lane が独立にサイズを求め、順序どおり結果を回収する。小 block は出力 256 KiB を目標に集約するが、
結果が一つしかないときは集約しない。サイズ検証では失敗を atomic に全 lane へ共有し、呼出側 task の cancellation も
block ごとに確認して未開始の検証を省く。未確定の結果欄は読まず直列経路へ戻す。worker の失敗は block 単位の直列再実行で再現し、
部分出力・失敗時 buffer・checksum の error 順を維持する。計画は圧縮入力の全体を持つので、予約の半分（最大 256 MiB）を超える入力は計画しない。
計画できても、残りの予約で二つの単位を動かせなければ、読んだ計画を捨てて直列で復号する。dependent・legacy・連結 frame・単一 block・解析できない入力は従来の直列経路のまま。

LZS だけ owner が保証する入力の raw pointer と UInt64 reservoir を持つ bit cursor を使う。実消費 bit が足りない
場合は従来どおり overrun とする。lz5 には専用の inline emit を使い、他方式には拡大しない。RAR20 は 10 bit の
short-code 表を持ち、長い符号は canonical tree に戻す。RAR15 の bit 消費と RAR3 global data の skip は、
返り値が不要な peek / read を重ねない。PPMd H / I は、arena 割当や state 移動が起きない範囲だけ検証済みの
context / state を再利用し、suffix・successor・拡大後の配列は検査する。CAB LZX の高速表は 12 bit。

2026-12-14: PPMd H / I のモデルごとに mask 256 byte の直後に頻度用の 256 byte を確保する。
epoch の周回時に消去するのは先頭の mask のみ。arm64 で検査済みの 64…256 state を集計する場合、
16 state ごとに 4 × 64 byte の独立した表引きの OR で mask を求め、除外後の頻度を末尾の端数まで
全件上書きする。同じ state 列の記号選択時のみこれを読み、16 個の和で範囲外の組を飛ばす。
単純な記号探索も同じ閾値で 16 state ずつ先頭一致を探す。小さな context と他の CPU はスカラーのまま。
外部ライブラリの追加、arena の縮小、範囲検査の省略はない。

2026-12-14: LHA 静的 Huffman と ARJ 1…3 の復号では、同一 `read` 中の出力済み部分を辞書として使う。
`copyLZMatch` の呼出側は距離 1…辞書長、長さ 1…出力残量・宣言残量を保証する。辞書長は 2 の冪。
先頭の 1 周期だけを、呼出開始時のリングと出力済み部分から順に読む。残りは生成済みの周期を倍々に複製する。
既に出力済みで重なりのない 2…16 byte は先頭と末尾だけを 2/4/8 byte 幅で転送する。終了・エラー以外は
`appendLZHistory` で末尾の最大 1 周分を 1 回の read ごとに保存し、出力先への参照を持ち越さない。
その都度リングを更新する `copyLZMatchThroughWindow` は、比較試験の基準としてだけ残す。
`consumePeeked` は `peek` 済みの幅以下でのみ使い、実ビット数の検査は消費時に行う。
通常位置の下位ビット数は LHX でも 19 以下。上位 1 bit と重ならないため OR で合成する。

2026-12-14: LArc の LZS は静的 LH 系の先読みを共用し、実際に消費した 9 / 16 / 27 bit のみで切断を判定する。
LZ5 は 0xFF のフラグ群に限り入出力の残りを確認して 8 リテラルをまとめる。辞書は read 境界で更新する。
距離 1 の繰り返し、または同じ出力内の距離 18 以上では、呼び出し側と宣言残量の双方に 18 byte 以上ある時だけ
最大長の 18 byte を先に書く。進行と次回の参照は実長のみで、成功時は余分な部分も必ず正しい出力で上書きされる。
1 MiB の 5 種 × 2 方式で書庫を開いてからの展開を比較し、5.3〜16.6 倍。詳細は KaitoFinder の codec-speed-20261214。

2026-12-15: LH1 も 8 byte sentinel のカーソルと `read` 単位の辞書反映を使う。木の交換は葉から根へ。実ノードは兄弟の偶数スロットだけに親を保存し、合成葉は個別に保持。再構築を挟んだときだけ葉の位置を引き直す。頻度 1〜256 の右端ヒントは古くてもよいが、現在の位置と重みを検証し、そこから同じ重みの最後まで必ず走査する。ヒントを右端と決めつける案は誤復号した。`copyLZMatchFillingBuffer` は LH1 で 16、静的 LH で 32 byte、参照元全体が確定済みの今回出力で、書込先が実バッファと宣言サイズの双方に収まる場合だけ使用。正常復帰では `outputLimit` まで埋めることが前提。出力位置は実際の一致長だけ進める。比較条件・不採用案は隣の KaitoFinder の `Documentation/verification/codec-speed-20261214` 参照。

2026-12-15: ZIP method 1〜6 は 64 KiB 入力の範囲内で 32 bit ずつ補充する。先読みは不足 bit を 0 としても実消費で切断を検出する。Shrink は部分クリア時だけ全親をマークし、空きを昇順で再利用する。直前 code が解放されても prefix の参照は登録するため、文字列が確定した 8 byte 以下の親子だけをキャッシュし、解放時に消す。Reduce は文脈ごとの 32 byte 平坦表、Implode は最長から同長なら symbol 降順で割り当て、反転して 10 bit 表と必要な prefix の二次表を生成する。同じ長さでは間隔が `1 << (16 - length)` で、16 bit を超えない限り重複しない。二次表の位置は `1024 + 256 * 64` 以下なので UInt16 上位 bit をタグに使う。Reduce / Implode の辞書反映と 32 byte 転送の条件は静的 LH と同じだが、開始前の参照はゼロ。実験と不採用案は KaitoFinder の `Documentation/verification/codec-speed-20261214` 参照。

2026-12-15: RAR 1.3 / 1.5 と 2.0 / 2.6 は MSB の非整列 32 bit 先読みと末尾のゼロ補完、read 単位の辞書反映、16 byte の履歴転送を共用する。先読みではなく消費時に切断を検出。RAR15 の長い符号は上位 12 bit、短い符号は状態別の 8 bit で振り分ける。RAR20 は 10 bit の一次表と長い符号用の補助表を使用。音声予測は Int16（絶対値上限 19,397）、誤差累積は UInt16（32 回で最大 40,928）。係数の更新は無補正の dif[5] から始め、補正候補を元の順に厳密な小なりで比較する。実書庫、モード切替、分割読み、末尾、見送った試作は KaitoFinder の codec-speed-20261214 に記録。

2026-12-15: Deflate64 はブロック内で両方の Huffman 表を保持。入力済みの範囲に8 byte残り、符号長（最大15）より残量が少ないときだけ48 bit 補充する。副表の各項目には主表の幅より長い消費長があるため、入力不足は副表の参照後に検出できる。読み出しの開始時点の窓と出力済みの領域を履歴とし、例外時も最後の最大65536 byteを一括反映。長さ65538の一致でも履歴から取る初周期は距離以下で、残りは出力済みの領域から繰り返す。試行別の記録は KaitoFinder の `Documentation/verification/codec-speed-20261214/` を参照。

2026-12-15: RAR4 v29 / RAR5 v0 の LZ では、符号長と literal 域を確認して複数バイトを一括復元する。短い一致は窓・出力端と距離を確認して転送し、距離2・4・8の繰り返しは初周期から展開。Snappy Framing は非圧縮チャンクにも必要な CRC32C を arm64 / x86_64 の CRC 命令と多項式の合成で高速化し、raw の短い一致は履歴と出力余白の両方を検査して転送する。

2026-12-15: WIM の XPRESS Huffman と LZX（CAB、CHM でも使用）は共通の完全木検査と UInt16 符号表を使用。最大10 bitの短表とそれより長い符号の連続領域だけを展開する。7/8 bitの literal が多い木は4符号すべてが対象のときだけ一括消費。XPRESS の生の長さ、LZX の非圧縮ブロックの先頭で先読みが入力境界を変えないようにする。LZX の窓への書き戻しは E8 変換前。試作ごとの採否、差分・破損入力・公開 API の記録は KaitoFinder の `Documentation/verification/codec-speed-20261214/` に収録。

2026-12-15: CAB の Quantum は区間の選択時に累積頻度を同時更新する。区間の上下端には更新前の値を使い、
再スケーリングの時点と2段の正規化は維持する。32 bit が残っていない末尾では短い読み取りに戻す。

StuffIt method 13 は現在の出力を先に参照して重なりを展開し、呼び出しの終わりに 64 KiB 窓へ戻す。
StuffIt X の Cyanide は逆 BWT の要素数が 2²⁴ 以下のときだけ、次の添字と byte を UInt32 にまとめる。
Arsenic には同じ変更を適用しない。BinHex は展開量を run ごとに検査し、最大 16 KiB 単位で転送する。
BinHex・MacBinary・UDF の CRC-16/XMODEM は非反転の専用8表を使い、LHA の反転 CRC とは分ける。
計測方法・棄却案・回帰検査は KaitoFinder の `Documentation/verification/codec-speed-20261214/README.md` を参照。

いずれも CPU と OS の既存 framework だけを使い、Metal / Core ML の本番依存は追加しない。両機の速度、出力・error の
照合、ASan、0.22.0 の全 2,100 tests と 0.22.1 の全 2,102 tests、Compat 34 tests、却下した候補は
[性能・安定性検証](verification/2026-11-05-codec-performance.md) と KaitoAccelLab に記録する。

### 並列 decoder の予約と葉の実行枠（2026-12-30）

並列 decoder は `ReadLimits.parallelDecodeMemory`（省略時は物理 memory の半分）を上限に memory を予約する。
`ParallelDecodeMemoryBudget.active` を共有している時は、その残りだけを受け取る。worker の数が決まったら、その worker が使える量まで予約を
縮め（`shrunk(to:)`）、差をすぐ予算へ戻す。残した分は、仕事が終わるか放棄され、予約の最後の写しが無くなった時に戻る。残す量は四通り。

| decoder | worker の数の上限 | 残す量 |
|---|---|---|
| 独立した単位（zstd・LZ4・lzip・pbzx・7z の LZMA2・WIM。`ParallelIndependentDecompressor`） | (予約 − 保持する入力) ÷ 最大の単位 − 1 | (worker + 1) × 最大の単位 + 保持する入力 |
| XZ の block | 予約 ÷ 最大の job − 2 | (worker + 2) × 最大の job |
| bzip2 の block | (予約 − 走査の領域) ÷ 1 job の上限 | 走査の領域 + worker × 1 job の上限 |
| RAR5 の block pipeline | – | 辞書と入力 + min(32 MiB, 残り) |

worker の数は要求並列数を超えず、独立した単位と XZ では仕事の数も、独立した単位では実行枠の数も超えない。上の三つは worker を二つ動かせなければ、
RAR5 は辞書と入力の分を予約できなければ、直列に復号する。直列の復号はこの予算に数えない。
LZ4・7z の LZMA2・WIM は、単位の表を作る間は受け取った全量を持つ。同じ瞬間に始めた二つ目の reader は残りが無く、直列になる（計測した 21 回のすべて）。
単位が大きく全量に近い予約が要る書庫では、縮めても残りが足りず、二つ目は直列のままになる。

葉は process 全体で一つの `LeafDecodePool` が実行する。Dispatch で同時に動く葉は active な論理 CPU の数までで、葉同士は待たない。
待つ側が自分の thread で実行する葉は、この数に入れない。

- 枠が空いている時だけ Dispatch に渡す。枠を待つ葉は、葉を終えた worker が同じ thread で続けて実行する。
- 結果を待つ側は、自分の葉が枠を待っていれば、すぐ自分の thread で実行する。枠を得てまだ始まっていない葉は一度だけ（50 ms まで）待ち、
  それでも始まっていなければ自分で実行する。待つ thread が CPU の数以上あっても止まらない。
- pool の容量は予算を確保する前に読む。process で最初に容量を読む時は時間がかかり、全量を持ったまま待つと別の decoder に予算が残らないため。

WIM の resource は、chunk が 16 個以上あれば 256 KiB 分の chunk を一つの単位にして並列に展開する。共有の予算を等分した reader だけで
worker が埋まる時（予算の容量 ÷ `parallelDecodeMemory` が worker の数以上）は、単位の数が worker の数以下の resource を直列で展開する。
多数の reader が同時に読むと葉に分けても受渡しの分だけ遅くなり、一方で大きな resource を直列にすると、ほかの reader が
終わった後に一つの core だけで進むため。計測は[読み取りと復号の見直しの記録](verification/2026-12-30-refactoring.md)に置く。
