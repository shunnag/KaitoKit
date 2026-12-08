# 名前の言語ヒントと無ヒントの独立測定

`b0852e2` と `71a2053` の公開 CLI の判定を比較した。後者は入力言語の別名・表記を正規化し、単語中の分数やベトナム語候補の綴りを考慮する。書庫はすべての構成員の復号文字列が正解と完全一致した場合に数える。長い単名は非 ASCII scalar が4個以上、短名は1〜3個。正解側の指定符号化で往復できない行は測定器の共通分母から除く。

## 記事名の開発分割

公開記事から生成した `tune` 分割の単名137,555行、書庫136,120組を使用した。行ごとに旧版と比較すると、無ヒントは単名54件・書庫190件、標本に合致する言語タグは単名200件・書庫189件で誤答が正答に変わった。この2条件で正答から誤答への変化は0件。

| 対象 | 分母 | 71a2053 無ヒント | 71a2053 標本言語 |
|---|---:|---:|---:|
| ヘブライ語、長い単名 | 1,375 | 1,256 (91.35%) | 1,353 (98.40%) |
| 簡体字、長い単名 | 1,631 | 1,496 (91.72%) | 1,624 (99.57%) |
| ドイツ語、書庫 k≥10 | 1,500 | 1,446 | 1,452 |
| スペイン語、書庫 k≥10 | 1,500 | 1,447 | 1,479 |
| フランス語、書庫 k≥10 | 1,500 | 1,459 | 1,490 |
| イタリア語、書庫 k≥10 | 1,500 | 1,356 | 1,386 |

この分割のヘブライ語・簡体字の長い単名は両版同数。無ヒントの k≥10 ではヘブライ語900/900、簡体字300/300、ロシア語1,800/1,800だった。同じ書庫内に符号化を共有する複数の名前があると、単名にはない証拠を使える。タグを外部から得られる場合の成績は無ヒントの評価と分ける。

## Unicode CLDR の地域表示名

入力言語ごとの地域名を Unicode CLDR の `common/main` から取り、同じ言語・同じ符号化から重複なしで10名を選んだ。標本は記事名とは別の38言語の公開表示名で、固有名の割合と綴りは実際の書庫と異なりうる。製品も同じ CLDR の標準字母を使うが、地域表示名を学習データに含めていない。各 XML と生成ファイルの SHA-256 は生成時の `summary.json` に保存する。[Unicode CLDR](https://github.com/unicode-org/cldr/tree/main/common/main)・[ライセンス](https://github.com/unicode-org/cldr/blob/main/LICENSE)

| ヒント | 単名の正答（分母22,762） | k=10書庫の正答（分母3,693） |
|---|---:|---:|
| なし | 18,268 → 18,270 | 3,501 → 3,506 |
| 標本言語 | 20,281 → 20,298 | 3,577 → 3,585 |
| ja 一律 | 16,286 → 16,286 | 3,485 → 3,490 |
| zh 一律 | 16,846 → 16,848 | 3,500 → 3,505 |

## 判別できる証拠と残差

開発分割には同じバイト列が複数の異なる正解文字列を持つ690組・3,327行がある。最頻の正解を毎回選んでも無ヒントでは少なくとも1,089行で誤る。標本言語を入力に加えても353組・1,046行で正解が分かれ、下限は360行。これは当該分割の重複頻度で重み付けした下限で、分割で観測されない衝突もあり得る。例えば `8E 80` は CP862 で `מא`、CP932 で `死` になる。両者は正しく往復できる。

無ヒントの開発分割でヘブライ語の長い単名の誤答119件中118件は、正解も誤答も非 ASCII の同一文字種の文字を4字以上含む。簡体字は135件中118件。文字種の一貫性だけでは多くの誤答が残る。再現用 JSON は同じ種類・別の種類・片方だけ・どちらでもない、の内訳を返す。Unicode の文字名で扱える文字を分類し、ASCII や結合記号を対象外とする。

以前に保存した固定評価分割の `b0852e2` の出力では、無ヒントの長い単名はヘブライ語562/594（94.61%）、簡体字694/743（93.41%）。短名では各16/216（7.41%）・177/298（59.40%）。ヘブライ語の比較用 ja 固定では561/594。既存の比較水準（ヘブライ語95.6%、簡体字95%）に届いていない。今回の規則の開発には固定評価分割を使用していない。

## 再現

両版の release ビルドの `kaito` への絶対パスを `KAITO_BEFORE`、`KAITO_AFTER` に指定する。記事名の取得元と分割方法は生成器と既存の測定手順を参照する。[測定手順](../../Tests/Measurement/name-encoding/README.md)

```sh
tools=Tests/Measurement/name-encoding
scratch=$(mktemp -d)
python3 "$tools/make-name-corpus.py" --split tune --raw-dir inbox/name-corpus/raw --out-dir "$scratch/tune"
python3 "$tools/make-region-name-corpus.py" --cldr inbox/cldr --out-dir "$scratch/regions"
for sample in tune regions
do
    python3 "$tools/measure-name-detection.py" "$KAITO_BEFORE" --matching-language --corpus "$scratch/$sample" --out-dir "$scratch/before-$sample"
    python3 "$tools/measure-name-detection.py" "$KAITO_AFTER" --matching-language --corpus "$scratch/$sample" --out-dir "$scratch/after-$sample" --baseline "$scratch/before-$sample/report.json"
done
```

`report.json` の `totals`、`single_by_length`、`archive_by_encoding_k` から同じ条件の分子・分母を合算できる。`single_script_competition` は4字以上の誤答の文字種、`single_byte_gold_collisions` は重複入力についての誤答数の下限を示す。
