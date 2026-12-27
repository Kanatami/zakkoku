# 日本語と英語の見分けの測定（実験）

`genmai-cli mixed-eval` は、入力ソースを切り替えずに打ったローマ字を、日本語の区間と英語の区間に分けます。
IME にはまだ組み込んでいません。考え方は [tugime](https://github.com/miyaoka/tugime) を参考にしています。

- `mksets.py <問題集のフォルダ> <出力先> loanwords.txt`: 日本語だけの文と、カタカナ語を英単語に置き換えた文を作ります。
- `mklog.py <作業フォルダ>`: 入力の記録から問題を作ります。作った問題には打った内容が入るので、リポジトリに入れません。
- 英単語の頻度表は、tugime の `Sources/TugimeCore/Resources/english-frequency.tsv` を使います。
  出典は wordfreq の日本語データで、利用条件は CC BY-SA 4.0 です。このリポジトリには入れていません。
