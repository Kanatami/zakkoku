# english_words.tsv の出典

日本語と英語の自動判別が使う英単語の表です。1行に、語と頻度を書いています。頻度は、10億語あたりの出現数の常用対数です。

| 部分 | 出典 | 利用条件 |
|:---|:---|:---|
| 2行目からの 42,373語 | [wordfreq](https://github.com/rspeer/wordfreq) の日本語データから、英字の語を抜き出したもの。[tugime](https://github.com/miyaoka/tugime) の `english-frequency.tsv` を使用 | CC BY-SA 4.0 |
| そのあとの 15,559語。頻度はすべて 2.50 | [Homebrew](https://github.com/Homebrew/homebrew-core) の formula と cask の名前のうち、上の表にないもの | BSD 2-Clause |

wordfreq は Robyn Speer 氏の作で、データの元になった資料の一覧は wordfreq の README の「License」にあります。tugime は miyaoka 氏の作で、MIT License です。

このファイルも CC BY-SA 4.0 で配布します。作り直すときは、`Tools/mixed-eval/README.md` の手順に従います。
