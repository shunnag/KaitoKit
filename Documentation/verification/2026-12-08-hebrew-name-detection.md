# ヘブライ語単名と Windows-1251 の競合

2026年12月8日、KaitoKit `0ba69c4` と2種類の候補を同じ公開記事名で比較した。非ASCIIが4字以上の固定評価594件では、言語ヒントなしで562件から568件（95.62%）、既定の日本語ヒントでは561件から567件（95.45%）に改善した。95.6%を満たすには568件の正解が必要で、日本語ヒントでは1件不足する。6件の増加は符号化ごとに数えた行数で、異なる元記事6件を意味しない。

## 単語境界を含む文字対モデル

バイト E0〜FA は Windows-1255 でヘブライ語の27字、Windows-1251 でキリル小文字として読める。両者が通常の採点に残り、Windows-1251 が先頭、得点差が0.4以下の場合に限り、各単語の先頭と末尾を含む文字のつながりを比較する。4字以上連続するヘブライ文字を必要とし、残りの文字は ASCII と同じ27字だけを許す。既存の256スカラー上限を超える名前、Windows-1251の登録言語を明示した呼び出し、書庫全体をまとめて判定する経路にはこの比較を適用しない。

学習元は NLTK が public domain と表示する国連世界人権宣言の Unicode 版である。ヘブライ語訳と、キリル文字が500字以上かつ字母中80%を超える次の25翻訳を使用した。各翻訳の先頭・末尾を含む unigram と bigram を数え、unigram の加算平滑化と重み3のバックオフで条件付き確率を求めた。実行時の表に宣言本文や記事名は含まれない。[NLTK の資料と利用条件](https://raw.githubusercontent.com/nltk/nltk_data/gh-pages/packages/corpora/udhr2.xml)・[公開コーパス](https://raw.githubusercontent.com/nltk/nltk_data/gh-pages/packages/corpora/udhr2.zip)

`rus ukr bul bel mkd srp_cyrl abk alt azj_cyrl bos_cyrl cjs eve evn kaz khk kir kjh oss sah tat tgk tuk_cyrl tyv uzn_cyrl ykg`

各文字対の自然対数尤度比に4を掛けて整数に丸め、±32に収める。語境界ごとに寄与を合計し、25言語のどれと比較しても合計19以上の場合にヘブライ語を採る。これは学習モデル上の約100対1を目安にした閾値で、一般の書庫で95%以上正しく読めるという意味ではない。開発時の6言語候補は長名48行を救ったが、未学習のカザフ語・モンゴル語などの普通のキリル単語でも高得点になった。固定評価を開く前に25言語・閾値19に決めた。固定評価を調整には使用していない。

## 日付表記を併用した候補

別に開発した Unicode CLDR のヘブライ語の日付表記 `d בMMMM` を、上記モデルへそのまま組み合わせた。1〜31の日番号、ASCII 空白、ヘブライ文字 bet、登録月名の語末を確認して加点する。西暦12か月とヘブライ暦12か月を扱う。日番号が長い数や単語の末尾に含まれる場合、月名が別の単語の先頭に当たる場合を除く。CLDR の利用条件は Unicode-3.0 で、KaitoKit の Unicode データ表記が適用される。[CLDR ヘブライ語ロケール](https://github.com/unicode-org/cldr/blob/main/common/main/he.xml)・[Unicode データ利用条件](https://www.unicode.org/license.txt)

## 正解数

各分割は Wikipedia 記事名から作った。元記事名に対する SHA-256 で分割し、派生名は同じ側に置く。39言語の開発入力は単名137,555件・書庫136,120組、固定入力は単名60,289件・書庫132,472組。対象codecで正解が往復できない行を除き、正解のUnicodeスカラーで非ASCII数が4以上なら長名とした。`cf_comparison_text` と `decoded_fields` に従って出力文字列を比較した。書庫は全メンバー一致で正解となる。

| ヘブライ語 | ヒント | 基準 | 文字対モデル | モデル＋日付 |
|---|---|---:|---:|---:|
| 開発長名 1,375件 | なし | 1,278 (92.95%) | 1,318 (95.85%) | 1,322 (96.15%) |
| 開発長名 1,375件 | ja | 1,272 (92.51%) | 1,312 (95.42%) | 1,316 (95.71%) |
| 固定長名 594件 | なし | 562 (94.61%) | 568 (95.62%) | 568 (95.62%) |
| 固定長名 594件 | ja | 561 (94.44%) | 567 (95.45%) | 567 (95.45%) |
| 開発短名 429件 | なし／ja | 28 (6.53%) | 28 (6.53%) | 28 (6.53%) |
| 固定短名 216件 | なし／ja | 16 (7.41%) | 16 (7.41%) | 16 (7.41%) |
| 開発書庫 2,100組 | なし | 1,991 (94.81%) | 同左 | 1,992 (94.86%) |
| 開発書庫 2,100組 | ja | 1,990 (94.76%) | 同左 | 1,991 (94.81%) |
| 固定書庫 2,100組 | なし／ja | 1,994 (94.95%) | 同左 | 1,994 (94.95%) |

日付併用の前後比較では、ヘブライ語全件と全言語中で条件に該当し得るバイト列を実CLIで判定した。ヘブライ文字4字連続を含む対象バイト列と、4つの対応codecで日番号・空白・betとなり得る列を抽出した。開発単名2,107件・書庫3,288組、固定単名971件・書庫3,045組の範囲で、言語なし・ja のいずれにも正解から誤答へ変わった行は0件。判定を変えたのは表のヘブライ語のみだった。短名に別の自然な読みがある場合や、明示した文字種以外の長名にはこの判定からの保証はない。

## 実行コスト

Apple Silicon の macOS 上で本体と同じ Swift ソースを `swiftc -O -wmo` でコンパイルし、既定の ja を使用した。開発分割から単名2,400件・書庫600組を半数ずつヘブライ語と他言語から抽出した。各条件で1回ウォームアップし、その後3つの実行ファイルの全6順列を交差させた。CPUは同じプロセスの user + system、経過時間は単調時計、値は各バッチの中央値を行数で割った値。抽出には Python の `random.Random(1208)` を種類ごとに初期化し、言語コード順・同一言語は入力順の行から `sample` でヘブライ語、次に他言語を選び、結合した行を `shuffle` した。単名は `kaito detect-encoding --language ja names.tsv`、書庫は `kaito detect-encoding --archive --language ja archives.tsv` に対応する。ほかのプロセスが実行中のため経過時間にはばらつきがある。

| 種類 | 基準 CPU／経過 | モデル CPU／経過 | モデル＋日付 CPU／経過 |
|---|---:|---:|---:|
| 単名（µs/件） | 174.65／303.20 | 170.11／226.05 | 167.30／202.18 |
| 書庫（µs/組） | 1,510.81／1,718.23 | 1,510.88／1,657.49 | 1,503.59／1,670.91 |

単名のCPUのバッチ範囲は基準380–471 ms、モデル381–461 ms、併用367–426 ms。書庫は864–943、882–956、886–928 msだった。この測定ではCPU負荷の増加を検出しなかった。実装には25 × 29 × 29 = 21,025バイトの定数表を使用し、データを格納した Swift ソースは30,817バイト。測定用コマンドのサイズは基準563,912、モデル606,664、併用602,744バイトで、配布フレームワーク全体のサイズは測定していない。

## 再現

KaitoKit ルートで実行する。`ARTICLE_RAW` は既存ベンチと同じ39言語の公開記事名ファイルを配置した入力ディレクトリ、`KAITO_BEFORE` は `0ba69c4`、`KAITO_MODEL` は文字対モデルのみ、`KAITO_COMBINED` は日付を併用した Release の kaito 実行ファイルを指定する。この生成元の記事スナップショットはリポジトリには同梱しない。[記事分割と既存測定手順](2026-12-08-name-encoding-language-hints.md)

```sh
scratch=$(mktemp -d)
tools=Tests/Measurement/name-encoding
curl -fsSL https://raw.githubusercontent.com/nltk/nltk_data/gh-pages/packages/corpora/udhr2.zip -o "$scratch/udhr2.zip"
python3 Scripts/generate/hebrew-name-language-model.py "$scratch/udhr2.zip" > "$scratch/model.swift"
cmp "$scratch/model.swift" Sources/KaitoKit/Text/NameEncodingHebrewLanguageModelData.swift
for split in tune eval
do
    python3 "$tools/make-name-corpus.py" --split "$split" --raw-dir "$ARTICLE_RAW" --out-dir "$scratch/$split"
    for version in BEFORE MODEL COMBINED
    do
        case "$version" in
            BEFORE) binary="$KAITO_BEFORE" ;;
            MODEL) binary="$KAITO_MODEL" ;;
            COMBINED) binary="$KAITO_COMBINED" ;;
        esac
        python3 "$tools/measure-name-detection.py" "$binary" --corpus "$scratch/$split" --out-dir "$scratch/$split-$version"
    done
done
swift test --filter 'NameEncodingHebrewLanguageModelTests|NameEncodingHebrewDateTests'
```

個別の文字コード判定器で既存のテキスト試験と新しい回帰試験を実行し、108件が通過した。これには実書庫の reader 統合試験は含まない。

完全な計測では生成した全行が対象となる。`report.json` の `single_by_length` から言語 he、非ASCII 4字以上、`kaito_none` と `kaito_ja` をそれぞれ選び、各codecの分子と分母を加算する。書庫には `archive_by_language` を用いる。

| 入力 | SHA-256 |
|---|---|
| UDHR2 zip | `0796c314b09a930c989c6f9d93d226af9af13feccd88496e196c743dd266c7f3` |
| 生成した Swift モデル | `c847b4957cec1c55ea7841c6947d27d8708b3a0c9a5f167f57da68b2e32dd707` |
| 開発 names.tsv | `efc420ff42e8a8782afb656968a8c43c6e11b131332e5bdf13751832b1950755` |
| 開発 archives.tsv | `5b6b977602cba5f073087622f87cbfdf89efc4cfbb28ece74cdcb740b55d6c65` |
| 固定 names.tsv | `56d976259337c6d21adc6218455da75ebdbc3833de4ef4c903e26821eef8316e` |
| 固定 archives.tsv | `b9193c8e9783202c613eab5a44261809a82b3469ea33e63e211c0235d652e754` |
