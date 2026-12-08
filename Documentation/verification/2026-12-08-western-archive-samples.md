# 西欧4言語の固定評価と実配布書庫

## 記事名から生成した書庫

開発分割で規則を固定した `6c4d784` の判定器を、既存の通常の `eval` 分割に適用した。1書庫に含まれるすべての名前の復号文字列が正解と一致した場合を正答とした。入力は k=10、30、100 の各100組 × 5符号化で1言語1,500組。歴史表と同じ符号化構成では Windows-1252、ISO-8859-15、MacRoman、CP850 の4種で1,200組になる。現行の5種目はCP437。下表は同じ固定分割の行を集計した結果で、以前の判定器の出力は含まない。

| 言語 | 現行1,500・無ヒント | 現行・既定 ja | 現行・入力言語 | 4符号化1,200・無ヒント | 4符号化・既定 ja | 4符号化・入力言語 |
|---|---:|---:|---:|---:|---:|---:|
| ドイツ語 | 1,483 (98.87%) | 1,483 | 1,485 (99.00%) | 1,183 (98.58%) | 1,183 | 1,185 (98.75%) |
| スペイン語 | 1,461 (97.40%) | 1,461 | 1,500 (100%) | 1,164 (97.00%) | 1,164 | 1,200 (100%) |
| フランス語 | 1,490 (99.33%) | 1,490 | 1,500 (100%) | 1,190 (99.17%) | 1,190 | 1,200 (100%) |
| イタリア語 | 1,475 (98.33%) | 1,475 | 1,493 (99.53%) | 1,176 (98.00%) | 1,176 | 1,193 (99.42%) |

無ヒントと既定 ja で99%に達したのは両方の集計でフランス語だけだった。入力言語を外部から正しく指定できる条件では、現行集計で4言語が達し、4符号化ではドイツ語が届かなかった。実書庫ではファイル名の言語があらかじめ判明するとは限らない。

同じ入力を作るには、測定用の公開資料を取得した状態で以下を実行する。通常の生成器が出力する `names.tsv` のSHA-256は `56d976259337c6d21adc6218455da75ebdbc3833de4ef4c903e26821eef8316e`、`archives.tsv` は `b9193c8e9783202c613eab5a44261809a82b3469ea33e63e211c0235d652e754`。各方針について `archive_by_encoding_k` の対象言語・符号化で k≥10 の正答数と分母を合計する。[コーパス生成器](../../Tests/Measurement/name-encoding/make-name-corpus.py)・[測定器](../../Tests/Measurement/name-encoding/measure-name-detection.py)

```sh
tools=Tests/Measurement/name-encoding
python3 "$tools/make-name-corpus.py" --split eval --raw-dir "$raw" --out-dir "$scratch/eval"
python3 "$tools/measure-name-detection.py" "$kaito" --corpus "$scratch/eval" --out-dir "$scratch/results" --matching-language
```

## 配布元の一覧を持つ実書庫

Aminetで公開中の旧Amiga用LHAを、配布時の内容のまま検証した。最初の41書庫は文書、教材、翻訳、音楽などから選んだ。32件は列挙したメンバ名がすべてASCII、1件（Frenchies）はこの版で列挙に失敗し、8件に非ASCIIの名前があった。続いて配布元の内容索引をイタリア語のアクセント付き語で検索し、4候補の配布元一覧を確認した。1999年のDatAGIにイタリア語のファイル名を4件確認できた。いずれも便宜標本で、無作為抽出は行っていない。[Aminetの内容検索](https://aminet.net/search?type=advanced)

実際の原本のSHA-256を確認し、AmigaDOSのLatin-1で名前バイトを読み、パス区切りを正規化した全件を配布元の文字列表と突き合わせた。通常の `kaito list --raw` と、全メンバの生バイトを入力した `kaito detect-encoding --archive` でも全件を確認した。書庫判定の3条件は無ヒント、既定ja、下表の言語。結果は9書庫すべて一致した。9書庫すべてで選ばれたWindows-1252は、使用されたバイトではLatin-1と同じ文字を返すため、この観測から符号化ラベルを一意に決めることはできない。[AmigaOS拡張開発資料のdos.library](https://developer.amigaos3.net/autodocs/dos.library/)

| 配布時の一覧 | メンバ名の言語 | 全項目数 | 異なる非ASCIIパス | 異なる非ASCII末尾名 |
|---|---|---:|---:|---:|
| [BibelGuide01](https://aminet.net/package/docs/hyper/BibelGuide01) | 独 | 77 | 6 | 6 |
| [DITO_Espanol](https://aminet.net/package/misc/edu/DITO_Espanol) | 独 | 146 | 27 | 27 |
| [DITOitalian](https://aminet.net/package/misc/edu/DITOitalian) | 独 | 17 | 3 | 3 |
| [datagi21pd](https://aminet.net/package/biz/dbase/datagi21pd) | 伊 | 132 | 4 | 4 |
| [FoundFranM](https://aminet.net/package/docs/misc/FoundFranM) | 仏 | 110 | 110 | 0 |
| [JarreGuideDemo](https://aminet.net/package/docs/hyper/JarreGuideDemo) | 仏 | 20 | 3 | 3 |
| [ManualDOS3espa](https://aminet.net/package/docs/misc/ManualDOS3espa) | 西 | 8 | 5 | 5 |
| [Vocabulum](https://aminet.net/package/misc/edu/Vocabulum) | 独 | 113 | 18 | 18 |
| [X-FAG230d](https://aminet.net/package/docs/hyper/X-FAG230d) | 仏 | 13 | 13 | 6 |
| 計 | 4言語 | 636 | 189 | 72 |

非ASCIIパス数が10以上は4書庫。FoundFranMでは同じ非ASCIIのルートディレクトリを110パスが共有する。異なる非ASCII末尾名が10以上あるのはドイツ語の2書庫だけで、末尾名には本体と対の `.info` も含む。スペイン語とイタリア語の教材DITOでは、非ASCIIの項目名はドイツ語である。スペイン語の実例には `Fé de errores`、イタリア語には `AG_Bari_Città` と `Modalità_di_registrazione` がある。今回の4言語各99%の実配布達成率は判定できない。ほかの配布環境とコードページの頻度も未測定である。

配布原本を取得してこの比較を再現するコマンドを示す。スクリプト内の各原本のSHA-256と配布元の公開一覧を使う。初回に取得したファイルを使う2回目以降は `--fetch` を省略できる。[配布書庫の検証スクリプト](../../Tests/Measurement/name-encoding/verify-western-distributions.py)

```sh
python3 "$tools/verify-western-distributions.py" "$kaito" "$scratch/aminet" --fetch
```

現代のイタリア語配布物として、ロンバルディア州の建築届出資料「Specifiche tecniche di interoperabilità」（2026年1月）も確認した。原本SHA-256は `89d6823bad91d770430a787550642704dcac47c1e003422eec59cc80b4ce94ac`。ZIPの65項目のうち非ASCIIを含む唯一のファイル名 `09-Guida_compilazione_domanda_interoperabilità.v.1.pdf` はUTF-8フラグ付きで、旧符号化の自動判定を測る表から除外した。[州の配布案内](https://www.regione.lombardia.it/ambiente-e-territorio/infrastruttura-dati-territoriali-idt/moduli-edilizi-unificati-e-interoperabilita)・[原本ZIP](https://www.regione.lombardia.it/content/dam/rl/canali-tematici-servizi/06-ambiente-e-territorio/13-infrastruttura-dati-territoriali-idt/moduli-edilizi-unificati/allegati/specifiche-tecniche-interoperabilita-e-condizioni-utilizzo-moduli-edilizi-unificati-gennaio-2026.zip)
