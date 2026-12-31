# アプリへの組み込み

[README のクイックスタート](../README.md#クイックスタート) に続く、展開順序・並列処理・名前・資源上限の説明です。
形式別の挙動は [対応表](formats.md)、API の移行例は [移行ガイド](migration-from-xadmaster.md) にあります。

## 組み込みの注意

表示順が書庫順と異なる場合や逆方向に読む場合は、`ReaderOptions.solidHistoryBudget` に複数の reader で共有する
`ParallelDecodeMemoryBudget` を渡すと、7z・RAR4・RAR5 の非暗号 solid 群で最近復号した範囲を再利用します。
既定は無効です。1 群あたり最大 4 MiB、プロセス全体で合計 16 MiB までをメモリに保持し、共有予算や
`maxInMemorySize` がそれより小さければそちらに従います。予算を確保できない場合は従来の再展開を使います。
ストリームを閉じて reader を解放すると予算が戻ります。暗号化した親から取り出した子書庫には、呼び出し側でも
このオプションを渡さないでください。独立した decoder 辞書・並列展開の予算は従来どおりです。

`ArchiveReader` と `EntryStream` は thread-safe ではありません。一つの instance の操作は actor や
serial queue で直列化し、並列展開には `reopen()` で作った独立 reader を使ってください。同じ
`solidGroup >= 0` の entry は同じ worker へ割り当て、`solidGroup == -1` は entry 単位で並列化できます。
`reopen()` は多くの形式で解析済みの一覧を共有し、一覧を読み直しません。StuffIt、StuffIt X、RAR 1.3、単一 file の圧縮、
中身が ISO 9660 / UDF の DMG は source から開き直します。一覧を共有する形式の `reopen()` は、圧縮した Apple Archive を除き、
source を読みません。最初の open の後に file が切り詰められたり読めなくなったりした場合、エラーは `reopen()` ではなく、その範囲を
読んだときに出ます。内容だけの書き換えは検出されないことがあります。展開済みの内容を共有する RPM と BinHex は、変わった file を
読み直しません。

CHM のページと画像や CSS を順に読む場合は、同じ reader を使うと最近展開した LZX 区間を再利用できます。
`reopen()` は一覧とリセットテーブルを共有し、展開結果のキャッシュは空の状態から始まります。
このキャッシュは `solidHistoryBudget` の指定にかかわらず reader ごとに有効です。
[保持量と読み取り例](verification/2026-12-19-chm.md) も参照してください。

`ReadLimits` は `maxEntrySize`、`maxTotalUncompressedSize`、`maxInMemorySize`、
`inMemorySingleFileLimit`、`stagingFreeSpaceReserve`、`maxSevenZipHeaderKDFWork`、
`maxSevenZipEntryKDFWork`、`maxStuffItXKDFWork`、`maxRAR5EntryKDFWork`、entry/metadata/path/dictionary/volume 上限などをまとめます。利用する corpus と
端末の memory budget に合わせて open 前に設定してください。`read(_:)` より大きい entry は
`EntryStream` で処理し、最後の 0 または error まで読み切って CRC と stream footer を確定します。
`stagingFreeSpaceReserve` は一時 volume の空き容量下限（既定 1 GiB）です。disk staging の開始前と
256 MiB 書き込みごとに確認し、下回れば `limitExceeded("staging free space")` を返します。
`maxSevenZipHeaderKDFWork` は 7z の open 中に行う header KDF の SHA-256 round 総数を制限します
（既定 `4 * (1 << 24)`）。cache hit と direct key は消費せず、entry の予算とは独立です。
`maxSevenZipEntryKDFWork` は reader と password の組ごとの entry KDF を `16 * (1 << 24)`（268,435,456）SHA-256 rounds に制限します（cache miss のみ。direct key は無料）。
`maxStuffItXKDFWork` は reader と password の組ごとの catalog / entry / 補助 stream の鍵・verifier KDF を `1 << 22` MD5 圧縮回数に制限します。
7z は cyclesPower 19 で512種の salt 分、最大 cyclesPower 24 で16回分です。7zz と GyoshukuKit で実測した暗号化 7z は saltSize 0 で、導出は一度で済みます。第三者 writer の corpus はなく、この性質をすべての writer に一般化できません（`Tests/Fixtures/NOTICE`）。
StuffIt X は約4 KiBの一導出が目安です。padding・verifier も数えるので password `x` の実境界は4,032 byteで、4,096 byteは超過します。
多数の導出が必要なら open 前に上限を上げます。7z / RAR5 は KDF の chunk ごと、StuffIt X は round ごとに Task の取消しを検査します。取消した導出だけを返金し、誤 password などの失敗は返金しません。
仕事量が残予算と等しい場合は受理し、超えた場合だけ拒否します。
超過時はそれぞれ `limitExceeded("7z entry KDF work")` / `limitExceeded("StuffIt X KDF work")`。
RAR5 entry の予算は下記「RAR5 の KDF とサイズ不明 entry」のとおり独立です。いずれの予算も別の password を設定すると全額戻ります。同じ password の再設定・`stream()` の繰返し・読取失敗では戻りません。
既定では `reopen()` / `open()` も全額の独立した予算を持ちます。複数 password を自動試行する host は自分で試行回数を縛る責務があり、
全体の露出は試行回数 × reader 数に比例します。7z の鍵 cache は最大 64 件の FIFO です。

同じ本に主読取・先読み・スプール用の reader を持つ場合は、原本を開く前に
`options.keyDerivationScope = ArchiveKeyDerivationScope(limits: options.limits)` を設定します。
`reopen()` は自動的に同じ scope を継承します。新規に `open()` する場合も同じ scope を渡します。
7z と RAR5 のヘッダ・項目で完了した鍵導出を、本の存続中に形式ごとに累積します。上限には各形式の
entry 用の設定値を使用します。パスワードの変更や読取係の作り直しでこの累積値は戻りません。
同一パスワード・salt・反復数の結果はメモリ内の FIFO に保持し、同時要求でも導出は1回です。
独立した本を開くときは新しい scope を作ります。

XZ / bzip2 は単独 stream と圧縮 tar の staging で自動並列復号します。
`ReaderOptions.decodeThreads` は既定 `nil`。active logical CPU 数と物理メモリの GiB 数（最低 1）の
小さい方を要求し、固定の core 数上限はありません。既定の `decodePowerPolicy = .reduceInLowPowerMode`
は Low Power Mode で、active CPU の半数（切上げ）と最低性能 level の logical CPU 数（複数 level の場合）
の小さい方へ減らします。`.reduceInLowPowerModeOrThermalPressure` は serious / critical の温度でも減らし、
`.alwaysUseAllCores` は電力・温度による削減をしません。open 時に一度解決し、`reopen()` も同じ値を使います。
明示値は `ReaderOptions.decodeThreadsRange = 1...1024` に init・代入時とも丸め、電力方針は適用しません。
UI 表示には `ReaderOptions.automaticDecodeThreads(powerPolicy:)` で表示時点の自動値を取得できます。

`ReadLimits.parallelDecodeMemory` は並列復号の保持 byte 予算で、既定 `nil` は物理メモリの 50% です。
decoder ごとに job と作業領域の予約を予算内に抑え、並列化できなければ直列へ戻ります。
辞書は `maxDictionarySize` で別に制限します。process 共通の `LeafDecodePool` は、非同期実行枠を
active logical CPU 数までにします。結果を待つ consumer は、実行枠の無い job をすぐに、枠を得ても始まらない job を一度待った後に自身で実行します。スレッド数によらず出力は同一で、
エラーは stream 順に返します。

複数readerの予算を一つにまとめる場合は、`ParallelDecodeMemoryBudget.$active.withValue(budget)` の範囲内でreaderを作成・使用します。taskと子taskのdecoderが同じbudgetを共有し、既存の `ReadLimits` のlayoutやinitializerは変わりません。decoderごとに `parallelDecodeMemory` を上限として予約し、不足分だけ並列度を下げ、枯渇時は既存の直列経路を使います。予約を待つことはありません。workerの数が決まると、decoderはqueue・実行中・未消費の出力に使う分だけを持ち続け、残りをすぐ予算へ返します。後から始めたdecoderも並列になりやすく、その分のCPUとmemoryの使用は増えます。ただし7z・LZ4・WIMは復号の計画中に全量を持つため、同時に始めた二つの一方は、ほぼ直列になります（計測した21回のすべて）。blockの大きい7zのように一つ目が予算のほとんどを使う書庫では、後続も直列のままです。各readerに取り分を残すには、decoderごとの `parallelDecodeMemory` を同時実行数に応じて配分してください。`reopen()` も同じscope内で使います。scope外では従来のreader / decoderごとの動作です。この予算は `parallelDecodeMemory` が対象とする領域に限り、metadata・直列decode・process全体のRSSを制限するものではありません。

`Data(contentsOf:options:.mappedIfSafe)` は、呼出中に内容が変わらないローカルの単一 file で使います。
RAR multi-volume は sibling file を解決できる `ArchiveReader.open(url:)` を使い、nested archive のように
既に memory 上にある bytes は `open(data:)` を使います。SFX prefix scan は URL open で有効、Data と
任意 `ByteSource` では `ReaderOptions.scanForSFXInData` が既定 `false` です。

大きな書庫を受け付けるホストは、`ReadLimits` の絶対上限と `ReaderOptions.expansionLimit` を併用できます。総展開量には「最低許容量」と「実入力長 × 指定倍率」の大きい方を適用し、`maxTotalUncompressedSize` で頭打ちにします。RAR の分割巻も合算します。圧縮 tar / cpio や RPM payload の一時展開も入力長で制限します。サイズ未申告の entry は実際に返すデータを数えます。

`ExtractionOptions.destinationFreeSpaceReserve` に残すバイト数を指定すると、`extract` は開いた展開先のファイルシステムで単一ファイル上限と空き容量を照合し、書き込み中も残量を確認します。独自の書き込み処理では `ExtractionVolume` で同じ情報を取得できます。値を報告しないファイルシステムでは OS の書き込みエラーを扱ってください。

展開先 root は処理中に caller が排他的に所有し、別 thread/process から名前や directory を変更しないで
ください。書庫全体を展開する順序は[下記](#書庫全体の展開順序)の `extractionOrder()` で得られます。

> **Integration notes**
>
> Large-archive hosts can combine absolute read limits with `ReaderOptions.expansionLimit`.
> The aggregate ceiling is the greater of the minimum allowance and input length times the ratio,
> capped by the absolute limit. Compressed-container staging also checks the relative allowance.
> Set `ExtractionOptions.destinationFreeSpaceReserve` to check the destination filesystem's reported
> maximum file size and available space. Custom writers can query these via `ExtractionVolume`.
>
> `ArchiveReader` and `EntryStream` are not thread-safe. Serialize the operations of one instance
> with an actor or a serial queue, and use independent readers created by `reopen()` for parallel
> extraction. Assign entries sharing the same `solidGroup >= 0` to the same worker; entries with
> `solidGroup == -1` can be parallelized one entry at a time. For most formats `reopen()` shares the
> parsed entry list and does not read it again; StuffIt, StuffIt X, RAR 1.3, single-file compression
> and DMG images holding ISO 9660 / UDF are parsed again from the source. When the list is shared,
> `reopen()` does not read the source, except for compressed Apple Archives. Truncation or an I/O error
> that appears after the first open surfaces at the read that touches it, not in `reopen()`; a file whose
> bytes were only rewritten may not be detected. RPM and BinHex share their expanded contents and never
> re-read a changed file.
>
> `ReadLimits` collects `maxEntrySize`, `maxTotalUncompressedSize`, `maxInMemorySize`,
> `inMemorySingleFileLimit`, `stagingFreeSpaceReserve`, `maxSevenZipHeaderKDFWork`,
> `maxSevenZipEntryKDFWork`, `maxStuffItXKDFWork`, `maxRAR5EntryKDFWork`, and the entry,
> metadata, path, dictionary and volume limits. Configure
> it before opening, to match your corpus and the device's memory budget. Handle entries larger than
> `read(_:)` allows with `EntryStream`, reading through to the final 0 or error so that the CRC and
> the stream footer are finalized.
> `stagingFreeSpaceReserve` defaults to 1 GiB of available temporary-volume space. It is checked
> before disk staging and every 256 MiB written; falling below it throws
> `limitExceeded("staging free space")`. `maxSevenZipHeaderKDFWork` limits the aggregate SHA-256
> rounds used by 7z header KDFs during open, defaulting to `4 * (1 << 24)`. Cache hits and direct
> keys consume no rounds. `maxSevenZipEntryKDFWork` separately limits entry-time derivations per
> reader/password pair to `16 * (1 << 24)` (268,435,456) SHA-256 rounds on cache misses:
> 512 distinct salts at cycle power 19, or 16 derivations at cycle power 24.
> The FIFO key cache retains at most 64 keys. `maxStuffItXKDFWork` limits key and verifier derivations
> across catalogs, entries and auxiliary streams per reader/password pair to `1 << 22` MD5 compressions.
> RAR5 entry derivations have a separate budget described below. Setting a different password
> replenishes these budgets; setting the same password, repeated
> `stream()` calls and failed reads do not. `reopen()` and `open()` start with full independent budgets.
> Hosts that automatically try multiple passwords must bound their own attempts; total exposure
> scales with the attempt count times the number of readers. Work equal to the remaining budget is accepted.
> The StuffIt X default allows approximately 4 KiB of key material. With password `x`, the exact
> boundary is 4,032 bytes; padding and verifier work put 4,096 bytes over budget.
> Task cancellation is checked per KDF chunk in 7z / RAR5 and per round in StuffIt X.
> Only cancelled derivations are refunded; wrong passwords and other failures remain charged.
>
> XZ / bzip2 standalone streams and compressed-tar staging decode in parallel by default.
> `ReaderOptions.decodeThreads == nil` resolves once at open from active logical CPUs and whole
> GiB of physical memory, with no fixed core-count cap. The default `DecodePowerPolicy.reduceInLowPowerMode`
> reduces the request in Low Power Mode to the smaller of half the active CPUs (rounded up) and
> the lowest performance level's logical count when multiple levels exist. The thermal-pressure
> policy also reduces at serious / critical; `alwaysUseAllCores` skips power / thermal reduction.
> Explicit counts are clamped to `ReaderOptions.decodeThreadsRange` (`1...1024`) and ignore the
> power policy. `reopen()` preserves the snapshot. Use `automaticDecodeThreads(powerPolicy:)` for UI display.
> `ReadLimits.parallelDecodeMemory == nil` allows 50% of physical memory per decoder; in-flight
> jobs and scratch reservations are budgeted, with serial fallback when parallel work does not fit.
> `maxDictionarySize` separately limits dictionaries. The shared pool dispatches at most one job per active logical CPU.
> A consumer that waits for a result runs its own job at once if the job has no pool slot, and after one
> short wait if the job has a slot but has not started. Output bytes and stream-order errors are
> independent of thread count.
> To share a byte budget across readers, create and use them inside
> `ParallelDecodeMemoryBudget.$active.withValue(budget)`. Readers and decoders in the same task
> tree share the budget without changing the layout or initializer of `ReadLimits`. Each decoder
> reserves up to its own `parallelDecodeMemory` allowance, reduces parallelism for a partial
> grant, and uses the existing serial path when exhausted. Once its worker count is known, a decoder
> keeps only what its queued, running and unread output can use and returns the rest at once, so a
> decoder that starts later is more likely to run in parallel, at the cost of more CPU time and memory.
> 7z, LZ4 and WIM hold the whole grant while they plan, so one of two readers that start at the same
> moment decodes serially in practice (in all 21 measured runs). A second reader also stays serial when
> the first needs most of the budget (large 7z blocks). Divide each decoder's allowance for the intended concurrency to leave every reader
> a share. Use `reopen()` in the same scope. Outside the scope, per-decoder behavior is preserved.
> This is not an RSS, metadata, or serial-decoding limit.
>
> Use `Data(contentsOf:options:.mappedIfSafe)` only for a local single file whose contents do not
> change during the call. Use `ArchiveReader.open(url:)` for multi-volume RAR so that sibling files
> can be resolved, and `open(data:)` for bytes already in memory, such as a nested archive. The SFX
> prefix scan is enabled for URL opens; for `Data` and custom `ByteSource` inputs,
> `ReaderOptions.scanForSFXInData` defaults to `false`.
>
> The caller owns the destination root exclusively while extraction is in progress; do not rename or
> restructure it from another thread or process. `extractionOrder()` gives the order for extracting a
> whole archive.

## Sandbox とファイルアクセス

Sandbox アプリでは、入力・出力および分割巻の兄弟ファイルを開けるアクセス権を呼出側で確保してください。
security-scoped URL を使う場合は、reader / stream の利用が終わるまでアクセスの有効期間を管理します。
KaitoKit の URL open はファイルを開く処理であり、アプリのアクセス権の取得を代行しません。
圧縮書庫の staging には、一時 volume の容量も必要です。

## 書庫全体の展開順序

```swift
import Foundation
import KaitoKit

let archive = try ArchiveReader.open(url: URL(fileURLWithPath: "/tmp/book.tar"))
for entry in archive.entries {
    print(entry.index, entry.uncompressedSize ?? 0, entry.name)
    if entry.kind == .file {
        let contents = try archive.read(entry)
        print("read \(contents.count) bytes")
    }
}

let destination = URL(fileURLWithPath: "/tmp/unpacked", isDirectory: true)
for index in archive.extractionOrder() {
    _ = try archive.extract(archive.entries[index], to: destination)
}
```

`extractionOrder()` は、書庫全体を一件ずつ展開するときの `entries` の添字を安全な順で返します。書庫順の項目、
参照先が後にある hard link、resource fork、ディレクトリ（深い順）の順で、`kaito extract` も同じ順序を使います。
ディレクトリは子を展開した後に処理するので、書庫内の最終パーミッションと更新日時を保持できます。
本文を持たない hard link は、同じ `ArchiveReader` で同じ出力ルートへ参照先を先に
展開した場合だけ作成されます。この provenance は出力ルートを切り替えるか `reopen()`
するとリセットされます。
本文付き hard link が既に展開済みの参照先を更新する場合は、同じボリュームに元の内容を退避し、同じ inode に書き込みます。クローン非対応のファイルシステムでは元データのコピー分も空き容量が必要です。失敗時は元の内容・権限・更新日時を復元します。媒体障害などで復元も失敗した場合は、リンクの親ディレクトリに `.kaitokit-link-backup-…` を残します。

resource fork（`.file` かつ末尾が `..namedfork/rsrc`）は、data fork と hard link の後、
directory の前に置きます。data fork の不可分置換は既存 resource fork も失うため、この順序が必要です。
単発の `extract` は対象 data ファイルがなければ空の通常ファイルを作り、resource fork を付けます。
`overwriteExisting: false` は既存の非空 resource fork に `EEXIST` を返します。
展開中の出力ルートは呼出側が排他的に所有し、別スレッドや別プロセスから変更しないでください。

`ArchiveReader` はスレッドセーフではありません。並列展開では `reopen()` で同じ
`ByteSource` を共有する独立 reader を作ってください。既存 XADMaster 利用コード向けには
`KaitoKitCompat` の `KaitoArchive` と `XADArchive` typealias もあります。
自動判定が必要な未宣言名を持つ書庫では、`nameEncoding` から書庫全体に選択された
文字コードを取得できます。自動判定時にすべての名前が形式で宣言済みまたは
厳密に有効な UTF-8 なら `nil` です。

> **Extraction order**
>
> `extractionOrder()` returns the indices of `entries` in a safe order for extracting the whole archive:
> archive order, then hard links whose target comes later, resource forks, and directories deepest first.
> `kaito extract` uses the same order. Directories follow their children, which preserves the final
> permissions and modification dates recorded in the archive.
> A hard link with no body of its own is created only when the same `ArchiveReader` has already
> extracted its target into the same output root. That provenance is reset when you switch output
> roots or call `reopen()`.
> Updating a materialized target through a body-bearing hard link preserves its inode. KaitoKit saves the old data on the same volume first. Filesystems without cloning need space for a copy of the original data. If rollback also fails, the link’s parent directory retains a backup named `.kaitokit-link-backup-…`.
> Resource forks (`.file` with the final components `..namedfork/rsrc`) come after data and hard
> links and before directories, because atomic data-file replacement discards any existing resource fork.
> A single resource extraction creates an empty regular data file if missing. With
> `overwriteExisting: false`, an existing nonempty resource fork fails with `EEXIST`.
> The caller owns the output root exclusively during extraction; do not modify it from another
> thread or process.
>
> `ArchiveReader` is not thread-safe. For parallel extraction, use `reopen()` to create independent
> readers that share the same `ByteSource`. For existing XADMaster call sites, `KaitoKitCompat`
> provides `KaitoArchive` and an `XADArchive` typealias.
> For archives whose names are undeclared and need automatic detection, `nameEncoding` reports the
> character encoding chosen for the whole archive. It is `nil` when every name is either declared by
> the format or strictly valid UTF-8.

## 進捗とキャンセル

`ArchiveReader.extract(_:to:options:)` に進捗 callback や cancellation token はありません。
[README の例](../README.md#クイックスタート) は entry 間で task の cancellation を確認します。
byte 単位の進捗とキャンセルは `EntryStream` の read loop で実装できます。次の例は通常の
data file の本文を、呼出側が選んで開いた出力へ書きます。パス・metadata・リンク・resource fork
の復元には、上記の順序で `extract` を使ってください。

```swift
import Foundation
import KaitoKit

func copyDataFile(
    _ reader: ArchiveReader, entry: ArchiveEntry, to output: FileHandle,
    progress: (UInt64, UInt64?) -> Void
) throws {
    precondition(entry.kind == .file &&
        !entry.pathComponents.suffix(2).elementsEqual(["..namedfork", "rsrc"]))
    let stream = try reader.stream(entry)
    var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
    var written: UInt64 = 0
    while true {
        try Task.checkCancellation()
        let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
        if count == 0 { break }
        try output.write(contentsOf: Data(buffer[..<count]))
        written += UInt64(count)
        progress(written, entry.uncompressedSize)
    }
}
```

出力 handle の作成・close と、失敗やキャンセル時の部分出力の削除は呼出側で管理します。
最後まで読む前の byte は、entry 全体の checksum / 認証の成功を意味しません。

## 名前の文字コードと圧縮 tar の staging

名前は ZIP/RAR4/LHA/tar/gzip FNAME の undecorated bytes に対して、書庫全体の多言語符号化判定を行い、format が宣言する Unicode 名を優先します。単一 file 形式の FNAME がない場合は
source file の拡張子を除いた名前を entry 名にします。
厳密 UTF-8 を最優先にし、legacy 候補は CoreFoundation に基づく復号表、文字集合、文字体系・綴りの規則で比較します。
`likelyLanguage` は BCP-47 の主要 subtag、中国語の文字体系、`sr-Latn` を解釈し、証拠量で減衰する事前確率として使います。

| 言語 | 自動判定の候補 |
|---|---|
| 日本語 | CP932、EUC-JP |
| 中国語（簡体字） | GB18030（GBK / GB2312 を包含） |
| 中国語（繁体字） | CP950、Big5-HKSCS（CP950 で復号不能の場合） |
| 韓国語 | CP949（EUC-KR を包含） |
| タイ語 / ベトナム語 | CP874・MacThai / CP1258、VISCII、TCVN3 |
| uk / ru / bg / sr / mk / be | CP1251、KOI8-U/R、CP866、ISO-8859-5、MacCyrillic、CP855、MacUkrainian |
| es / pt / fr / de / it / en / da / nb / sv / fi / is / nl | CP1252、ISO-8859-15、MacRoman、CP850、CP865、CP861、MacIcelandic、ISO-8859-10、CP437 |
| pl / cs / hu / ro / hr / sl / sk / sr-Latn | CP1250、ISO-8859-2、MacCE、ISO-8859-16、MacRomanian、CP852、MacCroatian |
| ギリシア語 | CP1253、ISO-8859-7、CP737、CP869、MacGreek |
| トルコ語 | CP1254、ISO-8859-9、CP857、MacTurkish |
| ヘブライ語 | CP1255、ISO-8859-8、CP862、MacHebrew |
| アラビア語 / ペルシア語 | CP1256、ISO-8859-6、CP864、MacArabic、MacFarsi |
| リトアニア語 / ラトビア語 / エストニア語 | CP1257、ISO-8859-4、ISO-8859-13、CP775 |

CP861・VISCII・TCVN3・Windows-1256 の名前は KaitoKit の対応表で復号します。TCVN3 を明示する場合は ReaderOptions の encodingPolicy に .tcvn3 を渡します。ArchiveReader.nameCodec と EncodingDetector.detect の nameEncoding は、Foundation に識別子のない TCVN3 も表します。Foundation 用の nameEncoding（reader）と encoding（単名判定）はこの場合 nil です。ISO-2022-JP は自動判定の対象外です。
ペルシア語の ک を含む Windows-1256 の8文字も、実際の書庫名に反映されます。MacArabic / MacFarsi の CF が挿入する方向制御は採点から除きますが、reader の出力には残ります。
既定の `likelyLanguage: "ja"` では、単独の韓国語・中国語の短名（8音節未満）が日本語に解決されることがあります。他アプリは対象の言語に合わせた `likelyLanguage` を渡してください。

54 legacy候補・CLDRの40集合（測定39言語と補助の英語）を使用します（Unicode License v3、[NOTICE](../NOTICE)）。漢字だけの短名、文字配置が重なる欧州系 code page、他の文字体系への交差復号には曖昧性・規則不足が残ります。候補に含まれることは正解率の保証ではありません。CP864 と生成codecのないMac系候補には統計評価の不足もあります。4方式の測定値、旧49群との比較、精度の残差、テスト結果と性能の測定値は[Task C-Bの検証記録](verification/2026-09-14-name-encoding-languages.md)を参照してください。
`kaito detect-encoding --check-orthography <tsv>` は正解 text に言語別の位置規則を適用し、違反位置を出力します。

圧縮 tar の展開結果は `ReadLimits.inMemorySingleFileLimit` 以下なら memory、それより大きければ
直ちに unlink した一時 file descriptor に保持します。どちらも同じ `TarReader` API を公開します。
`reopen()` はこの展開済み source を共有し、再展開・一時 file の再作成を行いません。
staging は chunk ごとに task の cancellation を確認します。

> **Names and compressed tar staging**
>
> Names are resolved by archive-wide multilingual encoding detection over the undecorated bytes
> of ZIP, RAR4, LHA, tar and gzip FNAME, preferring any Unicode name the format declares. When a
> single-file format carries no FNAME, the entry name is the source file name with its extension
> removed.
>
> Set `ReaderOptions.encodingPolicy` to `.tcvn3` to select VN3 explicitly.
> `ArchiveReader.nameCodec` and `EncodingDetector.detect` expose a typed codec for
> VN3. Its Foundation identifier is nil.
>
> The expansion of a compressed tar is held in memory when it is at or below
> `ReadLimits.inMemorySingleFileLimit`, and otherwise in an immediately unlinked temporary file
> descriptor. Both paths expose the same `TarReader` API.
> `reopen()` shares that staged source without decoding or creating another temporary file.
> Staging checks task cancellation at each chunk.

## PasswordProvider

必要時に password を取得するには、`ReaderOptions(passwordProvider:)` に provider を渡します。
`PasswordProvider` は `Sendable` で、`password(for:)` は同期の throwing 呼出しです。
`nil` を返すと提供を辞退します。次の例では 7z にだけ password を提供します。

```swift
import Foundation
import KaitoKit

struct ArchivePasswordProvider: PasswordProvider {
    let lookup: @Sendable (ArchiveFormat) throws -> String?

    func password(for format: ArchiveFormat) throws -> String? {
        try lookup(format)
    }
}

let options = ReaderOptions(passwordProvider: ArchivePasswordProvider { format in
    format == .sevenZip ? "secret" : nil
})
let archive = try ArchiveReader.open(
    url: URL(fileURLWithPath: "/tmp/private.7z"), options: options
)
```

> **Password provider**
>
> A provider is `Sendable` and called synchronously; return `nil` to decline.
> Pass it through `ReaderOptions(passwordProvider:)`. The example supplies a password only for 7z.

## RAR5 の KDF とサイズ不明 entry

RAR5 archive header の KDF は、個々の `count` を
`ReaderOptions.maxRAR5KDFCountPower` (既定かつ上限 24) で制限します。さらに、header encryption
を使う全 volume を通した実際の派生処理を `ReadLimits.maxRAR5HeaderKDFWork` で累積します。
work は HMAC-SHA256 iteration 単位で、各 context を `2^count + 32` と数えます。既定値は
`4 * (2^24 + 32)`、つまり最大コストの `count = 24` context 4 件分です。同じ
`(password, salt, count)` context を複数 volume が
再利用すると key cache が使われ、一度だけ加算されます。異なる context は volume をまたいで
累積されます。

entry の導出は別の `ReadLimits.maxRAR5EntryKDFWork` で reader と password の組ごとに累積します。
既定 `16 * ((1 << 24) + 32)`（268,435,968）は最大 `count = 24` の16回分で、header の既定の4倍です。
通常・solid の各経路で cache miss の直前に `2^count + 32` を課金し、cache hit は無料です。
FIFO cache は最大16鍵で、退去後の再導出も課金します。超過は `limitExceeded("RAR5 entry KDF work")` です。
別の UTF-8 byte 列の password を設定したときだけ全額戻り、同じ password の再設定・読取失敗では戻りません。
既定では `reopen()` / `open()` は独立した満額の予算を持ち、複数 password の試行回数は host が縛ります。
導出は4,096 HMAC ごとに取消しを検査し、`CancellationError` で中断した導出だけを返金します。

RAR5 のサイズ不明 entry は `uncompressedSize == nil` のまま、復号器の終端まで逐次
streaming します。`read(_:)` も宣言サイズを仮定せず、設定された上限内で段階的にバッファを
増やします。codec の辞書サイズ上限は `ReadLimits.maxDictionarySize` で設定し、既定値は
1 GiB です。

> **RAR5 key derivation and unknown sizes**
>
> The KDF for RAR5 archive headers bounds each individual `count` with
> `ReaderOptions.maxRAR5KDFCountPower`, whose default and maximum are both 24. On top of that,
> `ReadLimits.maxRAR5HeaderKDFWork` accumulates the derivations actually performed across every
> volume that uses header encryption. Work is measured in HMAC-SHA256 iterations, counting each
> context as `2^count + 32`. The default is `4 * (2^24 + 32)`, that is four contexts at the most
> expensive `count = 24`. When several volumes reuse the same `(password, salt, count)` context the
> key cache is used and the work is charged once. Different contexts accumulate across volumes.
>
> Entry derivations use a separate `ReadLimits.maxRAR5EntryKDFWork` budget per reader/password pair.
> Its default, `16 * ((1 << 24) + 32)` (268,435,968), permits sixteen derivations at count 24,
> four times the unchanged header default. Both independent and solid entries charge `2^count + 32`
> immediately before a cache miss. Cache hits are free; the FIFO cache holds sixteen keys and
> eviction followed by derivation is charged again. Exhaustion throws `limitExceeded("RAR5 entry KDF work")`.
> A different UTF-8 password replenishes the budget; the same password and failed reads do not.
> By default, each reader has an independent budget. Hosts can also share one book scope across opens.
> Cancellation is checked every 4,096 HMACs; only derivations stopped by `CancellationError` are refunded.
>
> A RAR5 entry of unknown size keeps `uncompressedSize == nil` and is streamed incrementally to the
> decoder's end marker. `read(_:)` likewise assumes no declared size and grows its buffer in stages
> within the configured limits. The codec dictionary size limit is set by
> `ReadLimits.maxDictionarySize` and defaults to 1 GiB.
