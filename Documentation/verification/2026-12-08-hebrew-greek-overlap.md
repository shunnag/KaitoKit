# ヘブライ語単名のギリシャ文字への誤判定

追加の文字対モデルは採用を見送った。既定の日本語ヒントの公開記事名開発分割では、ヘブライ語長名1,375行のうち5行がギリシャ文字に誤判定された。同一名を違う符号化で数えると重複し、元の名前は3件。4行が Windows-1253、1行が DOS CP737 だった。言語ヒントなしでも同じだった。固定評価については今回、個別出力・正答数とも参照していない。

既存の UDHR2 モデルと同じ語境界・量子化・得点差0.4・閾値19を用い、ヘブライ語訳とギリシャ語訳 (`ell_monotonic`) の文字対を直接比較した。ギリシャ語の大文字やアクセント省略で不当に不利にならないよう、学習と判定の双方で casefold と分解後の結合記号除去を行った。DOS 側の1行には十分な証拠がなかった。Windows 側に限ると、追加モデルは29 × 29 = 841バイトで、開発の既定ja・無ヒントはともに2行（元名1件）増え、正解の取りこぼしは0件だった。[NLTK UDHR2・public domain](https://raw.githubusercontent.com/nltk/nltk_data/gh-pages/packages/corpora/udhr2.xml)

正解を守れる範囲を、出典の異なる CLDR と Tatoeba で調べた。CLDR には両言語の表示名とその語を使い、アクセント省略形を別に作成した。Tatoeba のギリシャ語43,256文とヘブライ語213,054文から語を抽出し、正書法を正規化した語全体の SHA-256 第1バイトを5で割った余りが0のものを学習から除いた。2回以上出現し、UDHRの語彙、開発記事・CLDRの入力と重ならない未知語を試験に使用した。Tatoeba のギリシャ語ではアクセント省略を含む試験と、原表記そのままの試験を区別した。Tatoeba の表を使う実験では、両資料が別々に同じ閾値を満たすときだけ順位を変更した。[CLDR のギリシャ語](https://github.com/unicode-org/cldr/blob/main/common/main/el.xml)・[ヘブライ語](https://github.com/unicode-org/cldr/blob/main/common/main/he.xml)・[Tatoeba データと CC BY 2.0 FR](https://tatoeba.org/en/downloads)

| 既定jaでWindows-1253が先頭の比較対象 | UDHRのみ | UDHRとTatoebaがともに支持 |
|---|---:|---:|
| 開発記事のヘブライ語誤答4行 | 2改善 | 0改善 |
| CLDR ヘブライ語表示文字列の誤答64行 | 44改善 | 41改善 |
| CLDR ヘブライ語切出語の誤答91行 | 60改善 | 53改善 |
| CLDR ギリシャ語表示文字列の正解39行 | 0損失 | 0損失 |
| CLDR ギリシャ語アクセント省略の正解2,088行 | 2損失 | 1損失 |
| Tatoeba ヘブライ語未知語の誤答163行 | 109改善 | 94改善 |
| Tatoeba ギリシャ語アクセント省略の未知語の正解1,393行 | 4損失 | 0損失 |
| Tatoeba ギリシャ語未知語の原表記の正解8行 | 0損失 | 0損失 |

分母は現在の判定器で実際に対象文字コードが勝つ入力に限る。CLDR の表示名とその切出語は重複し得るため合算しない。大文字化したギリシャ語を DOS 側に広げる補助試験では、既正解455行の変化が0件だった。2資料を使う案は1,682バイトの表と追加の学習元・帰属の管理を要する。未知のヘブライ語の回復は確認できたが、記事名で改善した唯一の元名には他資料の裏付けがなく、ギリシャ語の既正解をすべて維持する条件も満たさなかった。固定評価の不足1件を改善できるという根拠は得られなかった。

### 資料の再現

対象codecのバイト窓は Windows-1255 と Windows-1253 で E0〜FA、DOS CP862 と CP737 で80〜9A。名前に許す他の文字はASCIIのみとし、最低1語は4文字連続することを要求した。開発記事については、対応可能な全言語のバイト列に対し、実際のKaitoKit候補文字列と順位を測定した。CLDRの端末要素の文字列は長さ150までで重複を除去。上の候補表を同じ入力に適用して正解文字列の変化を数えた。使用した SHA-256 は以下のとおり。

| 資料 | SHA-256 |
|---|---|
| NLTK UDHR2 | `0796c314b09a930c989c6f9d93d226af9af13feccd88496e196c743dd266c7f3` |
| CLDR he.xml | `751c06b1d548f2f12db869efb96a8c01feadf9961740f8c2e1922240ca52bfad` |
| CLDR el.xml | `b9b4a664a07ca53e841973f3931c05ae2bf8f5681ce7ff9f1b5ca559c218c334` |
| [Tatoeba heb](https://downloads.tatoeba.org/exports/per_language/heb/heb_sentences.tsv.bz2) | `58e50a86e896c17af7259cf5722d40d28f19a4db5d30cf493608f06cb892305e` |
| [Tatoeba ell](https://downloads.tatoeba.org/exports/per_language/ell/ell_sentences.tsv.bz2) | `ed6c5c4c6f5ffd5aefc11ba8f3be7e23e9abdc3aa0281af36c6d7bb85427ed3c` |
