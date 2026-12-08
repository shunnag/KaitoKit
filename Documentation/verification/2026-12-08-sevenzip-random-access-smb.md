# SMB 上の solid 7z で中央のページを直接読む（2026-12-08）

KaitoKit v0.24.0 を基点に、閲覧側が明示的に単一エントリを指定する `ArchiveReader.streamForRandomAccess(_:)` を検証した。辞書リセットが複数ある試料では warm の中央ジャンプが JPEG 63.28 → 11.18 ms、TIFF 31.40 → 13.08 ms。リセットが一つの対照は約2.3秒のままだった。

### 隣の2ページ目に進む場合の追加検証

最初のページから物理的に連続する2ページ目を表示する場合、動作中の直列デコーダーを継続し、索引の事前走査を3ページ目まで遅らせた。離れたページへの移動は要求時に走査する。対象は明示的なランダム読み取り API。確定した索引、チェックサム検証、通常の展開 API の扱いは従来どおり。模擬時計で隣接・ジャンプ時の実際の走査回数を検査した。

同じ3書庫を使い、cold は基準 9efe2c4 と交互に各8組（クライアント常駐 0）、warm は v0.15.0 と各4組（全体が常駐）とした。読み取ったページはすべて生成元の SHA-256 と一致した。全試行のハッシュ、常駐ページ数、時間は[測定値 CSV](2026-12-08-sevenzip-adjacent-preview.csv)に収録した。各時間・速度は版別中央値。最大差は同じ反復の2ページ目で計算した。

| 書庫 | cold 2ページ目 ms 基準 → 修正後 | 最大ペア差 ms | warm 中央移動 ms v0.15 → 修正後 | 12枚目以降 MB/s v0.15 → 修正後 |
|---|---:|---:|---:|---:|
| JPEG・複数リセット | 29.45 → 23.50 | −1.61 | 49.95 → 15.32 | 1,911 → 2,113 |
| TIFF・複数リセット | 17.02 → 12.64 | +3.37 | 41.36 → 26.65 | 2,357 → 2,506 |
| JPEG・単一リセット | 29.03 → 23.09 | +159.95 | 3,062 → 2,984 | 29.78 → 32.10 |

単一リセットの1組は目標の +150 ms を超えた。追加の16組では、同じ基準実行体を各組で2回、修正後の実行体を1回、読み取り時間を個別計測する実行体を1回、順序を巡回させて起動した。修正後と各組の最初の基準との差は中央値 −9.22 ms、最大 +78.77 ms。基準の2回目と1回目の差は −73.18〜+34.76 ms。各版・各試行に新規のサーバー側 APFS クローンを使用した。

受け入れは同条件のペア差の中央値が +150 ms 以内かで判定し、最大差・実測最大値・超過件数を併記する。通常APIの40組すべてで生成元のSHAと一致し、3形式とも中央値で合格した。追加試行の基準版2回目と計測器付き実行体はこの40組に含めていない。

| cold 2ページ目 | 対応組数 | ペア差中央値 | 最大ペア差 | 修正後の最長時間 | +150 ms超過 |
|---|---:|---:|---:|---:|---:|
| JPEG・複数リセット | 8 | −4.92 ms | −1.61 ms | 27.37 ms | 0 |
| TIFF・複数リセット | 8 | −3.70 ms | +3.37 ms | 21.60 ms | 0 |
| JPEG・単一リセット | 24 | −8.60 ms | +159.95 ms | 190.20 ms | 1 |

続いて単一リセットのファイル読み取りを256 KiBと1 MiBで12組比較した。入力2 MiBに対する要求数は8回から2回へ減ったが、1枚目の中央値は51.29 msから137.75 ms、2枚目は40.41 msから45.72 msへ増えた。256 KiB側で最も遅い2枚目は433.98 msで、そのうち432.26 msが1回のファイル読み取りにかかった。この結果からアプリの読み取りサイズは変更しなかった。先の +159.95 ms の試行では個別読み取りを記録しておらず、その待ち時間の内訳は不明。

### 対象と検証範囲

LZMA2 単独の未暗号化フォルダーで、対象エントリの CRC があり、フォルダー全体に必須の CRC がなく、完全に走査した索引の独立リセットと並列単位が対応する場合に限って利用した。途中に単独で再開できない索引点がある場合、必要なメモリを確保できない場合、フィルタ・暗号がある場合には通常経路を使う。必須のパック CRC は対象を返す前に照合し、エントリの終端・長さ・CRC・出力上限は共通の EntryStream が検査する。通常の `read(_:)`・`stream(_:)` と全展開にも回帰テストを実施した。ストリームの完全性を確定するには対象エントリを最後まで読む。 仕様の参照箇所は 7-Zip SDK の DOC/7zFormat.txt の PackInfo、CodersInfo、SubStreamsInfo。

### 条件と中央値

クライアントは Apple Silicon、macOS 27.3、Swift 6.4.4。サーバーは Mac mini M4、APFS 上の SMB 共有。10Gbase-T の接続で、既定の ReaderOptions を使用した。warm は直前にクライアントの全 VM ページを常駐させ、cold はサーバーで APFS クローンを作り、新しい inode がクライアントに1ページも常駐していないことを確認した。サーバー側のページキャッシュは維持した。全試行で非ローカルボリュームを確認した。

同じ書庫で各版を交互に4組、新規プロセスで実行した。warm jump は先頭→中央の二つ目の読取り時間。steady は別プロセスでの全ページ順読みにおける12枚目以降の経過時間で、SHA更新を含む。cold2 は先頭→2枚目の2回目の読取り時間。v0.15.0、v0.24.0、候補の warm を比較し、cold の基準には 9efe2c4 を使用した。以下は96試行の結果。

| 書庫 | warm jump ms v0.15 / v0.24 / 候補 | 候補対 v0.15 / v0.24 | warm 初回 ms v0.24 / 候補 | steady MB/s v0.15 / v0.24 / 候補 | cold 2枚目 ms 9efe / 候補 | 最大ペア差 |
|---|---:|---:|---:|---:|---:|---:|
| big-jpeg | 31.42 / 63.28 / 11.18 | −64.4% / −82.3% | 1.61 / 1.69 | 2,375 / 2,515 / 2,522 | 33.57 / 53.78 | +22.98 ms |
| big-tiff | 17.40 / 31.40 / 13.08 | −24.8% / −58.3% | 4.85 / 4.79 | 2,451 / 2,612 / 2,580 | 15.81 / 56.38 | +183.68 ms |
| mid-mt1 | 2,369 / 2,311 / 2,306 | −2.7% / −0.2% | 1.88 / 1.62 | 40.73 / 41.64 / 41.85 | 32.31 / 51.92 | +21.67 ms |

全書庫とも直接 jump は旧版比で改善し、定常速度は±20%の範囲内。厳密に対称な±20%を jump に当てると JPEG・TIFF は高速側へ外れる。cold 2枚目の中央値はいずれも +150 ms 以内。個々の12組では11組が範囲内であり、TIFF 4組目の +183.68 ms が上限を超えた。この系列の候補実行体は read(_:) の末尾から新 API に転送した。その後、公開 read(_:) は元に戻し、ベンチマークから明示 API を呼ぶ形で以下を再測定した。

### 明示 API の追加試行

最初の要求を中央にする試行、先頭→中央→末尾まで順に読む試行、先頭→中央の2枚だけの試行を各書庫4組、新規プロセスで実行した。36件すべての SHA-256 が合成元画像と一致した。

| 書庫 | 最初に中央を要求 ms | 先頭の直後に中央を要求 ms | 先頭→中央→末尾を照合した枚数（1試行） |
|---|---:|---:|---:|
| big-jpeg | 12.07 | 10.20 | 101 |
| big-tiff | 16.85 | 14.33 | 51 |
| mid-mt1 | 2,241.43 | 2,280.22 | 51 |

TIFF cold 2枚目は、試験用M4のコンパイル・単体テストを止め、3版の実行順序を組ごとに回して8組（計24試行）を追加した。新規クローンの常駐ゼロ、非ローカル、SHA一致を全件確認した。以下の9efeとの差は同じ組内での差である。

| 版 | 2枚目 ms 中央値［最小, 最大］ | 9efe2c4との差 ms 中央値［最小, 最大］ |
|---|---:|---:|
| 9efe2c4 | 13.86［12.54, 15.02］ | 0 |
| v0.24.0 | 49.16［46.90, 75.43］ | +35.78［+31.88, +62.23］ |
| 明示 API | 49.05［47.78, 52.61］ | +35.52［+34.27, +38.50］ |

追試8組の最大差は +38.50 ms。初回の +183.68 ms の原因は特定できず、最初の記録も保管した。

最終コードをリリース設定でビルドし直して各書庫4組を追加したところ、先頭の直後に中央を要求したときの中央値は JPEG 10.15 ms、TIFF 12.25 ms、単一リセット 2,198 ms。12試行すべてで常駐と SHA-256 を確認した。最初の96試行・追加60試行を合わせ、性能と正しさを確認した試行は計168件。

### 関連する回帰テスト

7z、全展開、単一ファイル形式の並列復号、LZ4 フレーム、並列復号のメモリ予算をまとめて302件実行。うち300件成功、2件は外部の LHA・7z 大規模コーパス指定を必要とするためスキップ、失敗0。単一エントリの8件では、独立点からの読取り、対象・フォルダー・パック CRC、対象 CRC がない場合、暗号・フィルタ、キャンセル、メモリ上限、次に標準 API で開いたときの全体検証を含めた。

```zsh
swift test -j 2 --filter 'SevenZip|Extractor|SingleFileParallelDecode|LZ4Frame|ParallelDecodeMemoryBudget'
```

### CPU・時間の内訳

出荷版を計装して各書庫4回ずつ測った。CPU はプロセス内の全スレッドの合計。各作業時間は一部が重なる。各値は中央値。

| 書庫 | 索引準備 ms | 前方読み捨て量 | 読み捨て経過 / CPU ms | 並列worker待ち / 最初の単位 ms | 出力複写 ms |
|---|---:|---:|---:|---:|---:|
| big-jpeg | 8.98 | 201.5 MB | 82.1 / 646.2 | 32.17 / 37.19 | 5.2 |
| big-tiff | 0.42 | 192.25 MB | 39.63 / 369.89 | 21.22 / 10.54 | 5.19 |

2秒のスタック採取で JPEG の pread が1,663サンプル、memmove が112。TIFF は decodeLZMANewMatchRun が4,224、pread が39。前半の独立単位で全 chunk が無圧縮のものはどちらも0。前方全体のデコードを維持し出力バッファへの複写を省いた別候補では、JPEG のジャンプは 121.9 → 113.0 ms、TIFF は 54.7 → 49.4 ms にとどまった（この系列の旧版 61.0 / 40.3 ms）。


### 再現手順

合成素材は cooViewer の公開ツールを利用する。参照版は f853d9e の `Scripts/bench/makecorpus.swift` と `Scripts/bench/lzma2walk.c`。生成器の SHA-256 は `944a8011256c1a3e3bb851dae82c4892856a7b9e53bf826d80bd9cb33c268d0b`。生成と cold クローンの作成はサーバー、計測は SMB をマウントしたクライアントで行う。

#### 1. 合成画像と書庫を用意する

サーバーで下記を zsh で実行する。SRC は指定した cooViewer のチェックアウト、BENCH_SHARE は既存の試験専用共有のサーバー側絶対パス。作成する新規ディレクトリをクライアントからも同じ共有上で参照する。

```zsh
set -eu
: "${SRC:?cooViewer checkout}" "${BENCH_SHARE:?dedicated shared directory}"
series=$(mktemp -d "$BENCH_SHARE/sevenzip-random.XXXXXX")
work=$(mktemp -d)
swiftc -O "$SRC/Scripts/bench/makecorpus.swift" -o "$work/makecorpus"
cc -O2 "$SRC/Scripts/bench/lzma2walk.c" -o "$work/lzma2walk"
"$work/makecorpus" "$work/pages"
mkdir "$work/tiff"
for src in "$work"/pages/pages-png/*.png; do
    sips -s format tiff -s formatOptions none "$src" --out "$work/tiff/${src:t:r}.tif" >/dev/null
done
(cd "$work/pages/pages-jpeg" && 7zz a -t7z -m0=lzma2:c=8m -mx5 -mmt=8 -ms=on "$series/big-jpeg.7z" *.jpg)
(cd "$work/tiff" && 7zz a -t7z -m0=lzma2:c=8m -mx5 -mmt=8 -ms=on "$series/big-tiff.7z" *.tif)
(cd "$work/pages/pages-jpeg" && 7zz a -t7z -m0=lzma2 -mx5 -mmt=1 -ms=on "$series/mid-mt1.7z" page0??.jpg)
for archive in "$series"/*.7z; do "$work/lzma2walk" "$archive"; done
```

今回の結果は JPEG 200枚・402,936,845 B・49リセット、TIFF 100枚・15,638,353 B・46リセット、単一スレッド対照は JPEG 100枚・200,685,603 B・1リセット。JPEGは8,252 chunk のうち7,572が無圧縮、TIFFは326 chunk の全てがLZMAだった。macOS の sips が TIFF の指定に対して警告を出したため、元TIFFの Compression タグ259が1であることを確認した。正解ハッシュは書庫を復号する前にソース画像から生成する。以下をサーバーで実行し、得た expected.json をクライアントから参照する。

```zsh
python3 - "$work" > "$series/expected.json" <<'PYTHON'
import hashlib, json, sys
from pathlib import Path
root = Path(sys.argv[1])
jpeg = sorted((root / "pages/pages-jpeg").glob("page*.jpg"))
tiff = sorted((root / "tiff").glob("page*.tif"))
assert len(jpeg) == 200 and len(tiff) == 100
result = {}
for name, files in [("big-jpeg", jpeg), ("big-tiff", tiff), ("mid-mt1", jpeg[:100])]:
    mid = len(files) // 2
    sequences = {"jump": [0, mid], "cold2": [0, 1], "linear": range(len(files)),
                 "initialJump": [mid], "jumpAndRest": [0, *range(mid, len(files))]}
    result[name] = {}
    for mode, indices in sequences.items():
        digest = hashlib.sha256()
        for index in indices:
            digest.update(files[index].read_bytes())
        result[name][mode] = digest.hexdigest()
print(json.dumps(result))
PYTHON
```

#### 2. 各版の計測実行体を用意する

各版を独立した Package ディレクトリ直下の `KaitoKit/` に置く（v0.15.0、9efe2c4、v0.24.0、候補）。各 Package の `Package.swift` は以下。後掲の Swift コードを `Sources/Probe/main.swift` として保存する。

```swift
// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Probe",
    platforms: [.macOS("26.0")],
    dependencies: [.package(path: "KaitoKit")],
    targets: [.executableTarget(
        name: "Probe", dependencies: [.product(name: "KaitoKit", package: "KaitoKit")]
    )]
)
```

旧版・出荷版は `swift build -c release --product Probe`、候補は `swift build -c release --product Probe -Xswiftc -DRANDOM_ENTRY` でビルドする。各計測は `Probe MODE LABEL ARCHIVE` を1回起動して JSON 1行を得る。

#### 3. 常駐状態と正解を確認する

クライアントで末尾の resident.c を `cc -O2 resident.c -o resident` としてビルドする。warm では各試行の直前に下記を実行。cold では各書庫・各版・各反復に対してサーバー側の `cp -c "$original" "$new"` で未使用の名前の APFS クローンを作り、warm 用のタッチ処理を省く。クライアントで resident を確認し、warm は全体、cold は0ページのときだけ続ける。

```zsh
python3 - "$archive" <<'PYTHON'
import mmap, sys
with open(sys.argv[1], "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as pages:
    _ = pages[::mmap.PAGESIZE]
PYTHON
./resident "$archive"
```

各書庫で warm は jump と linear を独立して、4反復それぞれ v0.15→v0.24→候補の順に実行する。cold2 は9efe→候補の各4組。明示APIの追加試験は initialJump、jumpAndRest、jump を各4反復。TIFF cold2 を8組追加するときは9efe・v0.24・候補の順番を1組ごとに巡回させる。各JSONの isLocalVolume が false、sha256 が expected.json の書庫・モードの値と一致することを必須とする。jump / cold2 は samples[1].milliseconds、初回中央は samples[0].milliseconds、steady は steadyElapsedMBps の版別中央値を求める。

<details>
<summary>計測用 main.swift</summary>

```swift
import CryptoKit
import Foundation
import KaitoKit

struct Sample: Codable {
    let page: Int
    let milliseconds: Double
    let bytes: Int
}
struct Outcome: Codable {
    let version: String
    let mode: String
    let archive: String
    let isLocalVolume: Bool?
    let openMilliseconds: Double
    let samples: [Sample]
    let steadyElapsedMBps: Double?
    let steadyMBps: Double?
    let sha256: String
}
func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func elapsed(_ start: UInt64) -> Double { Double(now() - start) / 1_000_000 }
func trial() throws {
    let args = CommandLine.arguments
    guard args.count == 4 else { throw CocoaError(.fileReadInvalidFileName) }
    let mode = args[1]
    let url = URL(fileURLWithPath: args[3])
    let local = try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal
    let t0 = now()
    let reader = try ArchiveReader.open(url: url)
    let openTime = elapsed(t0)
    let files = reader.entries.filter { $0.kind != .directory }
    guard files.count >= 14 else { throw CocoaError(.fileReadCorruptFile) }
    let indices: [Int]
    switch mode {
    case "initialJump": indices = [files.count / 2]
    case "jumpAndRest": indices = [0] + Array((files.count / 2)..<files.count)
    case "cold2": indices = [0, 1]
    case "jump": indices = [0, files.count / 2]
    case "linear": indices = Array(files.indices)
    default: throw CocoaError(.fileReadInvalidFileName)
    }
    var hash = SHA256()
    var samples: [Sample] = []
    var steadyStart: UInt64?
    for i in indices {
        let start = now()
        if mode == "linear" && i == 11 { steadyStart = start }
        #if RANDOM_ENTRY
        let data = try reader.streamForRandomAccess(files[i]).readAll()
        #else
        let data = try reader.read(files[i])
        #endif
        let ms = elapsed(start)
        samples.append(Sample(page: i + 1, milliseconds: ms, bytes: data.count))
        hash.update(data: data)
    }
    let steadyElapsed = steadyStart.map(elapsed)
    let steady = mode == "linear" ? samples.filter { $0.page >= 12 } : []
    let ms = steady.reduce(0) { $0 + $1.milliseconds }
    let bytes = steady.reduce(0) { $0 + $1.bytes }
    let outcome = Outcome(version: args[2], mode: mode, archive: url.lastPathComponent, isLocalVolume: local,
                          openMilliseconds: openTime, samples: samples,
                          steadyElapsedMBps: steadyElapsed.map { Double(bytes) / ($0 * 1000) },
                          steadyMBps: ms > 0 ? Double(bytes) / (ms * 1000) : nil,
                          sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
    print(String(decoding: try JSONEncoder().encode(outcome), as: UTF8.self))
}
try trial()

```

</details>

<details>
<summary>macOS の常駐確認用 resident.c</summary>

```c
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
int main(int n, char **v) {
 if (n!=2) return 1;
 int fd=open(v[1],O_RDONLY);
 struct stat s;
 if(fd<0 || fstat(fd,&s)<0 || !s.st_size) return 1;
 size_t pages=(s.st_size+getpagesize()-1)/getpagesize();
 void *p=mmap(0,s.st_size,PROT_NONE,MAP_PRIVATE,fd,0);
 char *bits=calloc(pages,1);
 if(p==MAP_FAILED || mincore(p,s.st_size,bits)<0) return 1;
 size_t resident=0;
 for(size_t i=0;i<pages;i++) if(bits[i]&MINCORE_INCORE) resident++;
 printf("%zu/%zu\n",resident,pages);
}

```

</details>
