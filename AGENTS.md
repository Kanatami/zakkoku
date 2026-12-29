# AGENTS.md — AI 向けの引き継ぎ

macOS の日本語入力 Zakkoku です。Genmai 1.3.0 をもとに、ライブ変換や英語の自動判別などを足しています。

| 知りたいこと | 読むもの |
|:---|:---|
| 何ができるか、入れ方、設定の項目 | [README.md](README.md) |
| 仕組み、測定値、採用しなかった案 | [CLAUDE.md](CLAUDE.md)（コードを変える前に必ず読む） |
| ビルド、テスト、変換精度の評価 | [DEVELOPMENT.md](DEVELOPMENT.md) |
| 履歴と単語の取り込み | このファイル |

## 守ること

- `live-conversion` が Zakkoku、`main` が元の Genmai です。`upstream`（元の作者のリポジトリ）へは push しません。
- 履歴、単語、入力の記録の中身を、リポジトリ、テスト、コミットのメッセージに入れません。報告には件数だけを書きます。
- Zakkoku を止めると、利用者の文字入力が数秒止まります。止める前に了承を取り、キー入力が 10 秒以上ない時に行います。
- 元の Genmai の新しい版は、`upstream/main` を合流して取り込みます。プログラムの中の名前（`GenmaiClient` などのモジュール、`genmai-cli`、`genmai.data`）は、合流しやすいように変えていません。

## データの場所

`~/Library/Application Support/Zakkoku/` にあります。

| ファイル | 中身 | 別の Mac で読めるか |
|:---|:---|:---|
| `.history.db`、`.encrypt_key.db` | 予測変換の履歴と、その鍵。必ず2つ一緒に扱う | 読めない |
| `user_dictionary.db` | 登録した単語 | 読める |
| `ai_choices.json` | 選び直しの学習 | 読める |
| `mixed_input.json` | 英語の自動判別が覚えた語と、かなの打ち方の回数 | 読める |
| `segment.db`、`boundary.db` | 従来の変換の学習 | 未確認 |
| `ai_conversion.json` | AI 変換とライブ変換の設定 | 読める |
| `typing-log/` | 入力の記録 | 読める |

## 履歴と単語の取り込み

Google 日本語入力と macOS 標準の日本語入力が覚えた内容を、Zakkoku に足します。Zakkoku にある内容は変えません。
繰り返しても重複しないので、あとから増えた分だけを足すときも同じ手順です。

| 取り込み元 | 場所 | 入る先 |
|:---|:---|:---|
| Google の予測変換の履歴 | `~/Library/Application Support/Google/JapaneseInput/.history.db` | 履歴 |
| macOS が覚えた語句、人名、選んだ変換、2語のつながり | `~/Library/Dictionaries/JapaneseInputMethod/` | 履歴 |
| macOS に登録した単語（ユーザ辞書） | `~/Library/KeyboardServices/TextReplacements.db` | 登録した単語 |

履歴は、入力中の予測候補に使います。漢字を含み、読みが2〜12文字の語は、AI の変換にも候補として渡されます。

登録した単語は、AI の変換結果より優先されます。短い読みを「名詞」で登録すると、普段の文の一部まで登録した語に
変わります。15語を全部「名詞」にした測定では、548文のうち48文が悪化しました。そのため `export_macos_words.py` は、
読みに応じて品詞を分けます。

| 読み | 品詞 | 登録した語が出る場面 |
|:---|:---|:---|
| 1文字 | 書き出さない | 出ない |
| 4文字以上で、語の本来の読みとみなせるもの | 名詞 | 文の途中でも出る |
| それ以外（略語） | 短縮よみ | その読みだけを打ったとき |

1文字の読みを登録すると、ライブ変換では「と」だけを打って確定したときも登録した語になります。必要な語は、
2文字以上の読みに変えて登録するよう利用者に勧めます。

### 前提

- 取り込み元の日本語入力を使っていた Mac で、同じユーザーのまま実行します。Google の履歴は、その Mac とユーザーでしか
  復号できません。
- Zakkoku を一度起動して、上の「データの場所」のフォルダができていること。
- Xcode 26 以降があること。

### 手順

リポジトリの一番上のフォルダで、順に実行します。

1. 道具を作り、macOS の分をテキストに書き出します。この間は Zakkoku を使えます。

   ```sh
   W="$HOME/genmai-import"; mkdir -p "$W"; chmod 700 "$W"
   swift build -c release --product genmai-cli
   Tools/export_apple_ime_learning.py > "$W/apple-words.tsv"
   Tools/export_macos_words.py > "$W/macos-words.tsv"
   ```

2. 書き込まずに件数を確かめます。

   ```sh
   W="$HOME/genmai-import"; C=.build/release/genmai-cli
   $C import-history --mozc-profile "$HOME/Library/Application Support/Google/JapaneseInput" \
     --tsv "$W/apple-words.tsv" --dry-run
   $C import-words --dictionary "macOS の単語登録" --dry-run "$W/macos-words.tsv"
   ```

   | 表示 | 意味 |
   |:---|:---|
   | `to add` | 新しく足す件数 |
   | `already there` | Zakkoku にあるため、そのまま残す件数 |
   | `not imported` | 重複、空、句読点終わりなどで足さない件数 |
   | `connections to add` | 新しく足す2語のつながりの数 |

3. 利用者の了承を取ってから、Zakkoku を止め、写しを取り、書き込みます。1つのコマンドとして続けて実行します。

   ```sh
   W="$HOME/genmai-import"; C=.build/release/genmai-cli; P="$HOME/Library/Application Support/Zakkoku"
   pkill -x ZakkokuIME; sleep 1
   rsync -a --exclude models --exclude typing-log "$P/" "$W/backup-$(date +%Y%m%d-%H%M%S)/"
   $C import-history --mozc-profile "$HOME/Library/Application Support/Google/JapaneseInput" \
     --tsv "$W/apple-words.tsv"
   $C import-words --dictionary "macOS の単語登録" "$W/macos-words.tsv"
   pgrep -x ZakkokuIME > /dev/null && echo "書き込みの途中で Zakkoku が起動した"
   open -g "$HOME/Library/Input Methods/Zakkoku.app"
   ```

   「途中で Zakkoku が起動した」と出たら、この手順をもう一度行います。起動中の Zakkoku は、次に保存するときに、
   起動時に読んだ古い履歴で上書きします。

4. 手順 2 をもう一度実行します。`to add 0` と `connections to add 0` になれば完了です。
   `pgrep -x ZakkokuIME` で、Zakkoku が動いていることも確かめます。

5. 書き出したテキストを消します。写しは、利用者が問題なく使えると確かめるまで残します。

   ```sh
   rm "$HOME/genmai-import/"*.tsv
   ```

### 取り込み前に戻す

`BK` に、戻したい写しのフォルダを入れます。取り込んだあとに Zakkoku が覚えた履歴と、登録した単語も取り込み前に戻ります。

```sh
BK="$HOME/genmai-import/backup-日時"; P="$HOME/Library/Application Support/Zakkoku"
pkill -x ZakkokuIME; sleep 1
cp -pf "$BK/.history.db" "$BK/.encrypt_key.db" "$P/"
if [ -f "$BK/user_dictionary.db" ]; then cp -p "$BK/user_dictionary.db" "$P/"; else rm -f "$P/user_dictionary.db"; fi
open -g "$HOME/Library/Input Methods/Zakkoku.app"
```

### うまくいかないとき

| 表示や症状 | 原因と対処 |
|:---|:---|
| `nothing read from …` | 別の Mac か別のユーザーの履歴。元の Mac で実行する |
| `cannot copy the history of …` | Google 日本語入力の履歴がない。`--mozc-profile` を外し、macOS の分だけ取り込む |
| `the user dictionary is open in the dictionary tool` | Zakkoku の辞書ツールを閉じて、やり直す |
| macOS の分が 0 件 | macOS の日本語入力を使っていないか、macOS の更新で保存の形式が変わった。フォルダの中身を確かめる |
| 登録した単語が変換に出ない | Zakkoku を起動し直す。登録した単語は起動時に読まれる |

### 取り込まないもの

- Google の `segment.db` と `boundary.db`（変換の選び方と文節の区切り方の学習）。
- macOS の「選んだ変換」のうち、ひらがなのままの語。読みが1文字の語。
- macOS の登録単語のうち、読みがかなでないものと、読みが1文字のもの。書き出すときに、除いた件数が表示されます。
- 2語のつながりのうち、1語目が履歴にないもの。

### ほかの日本語入力から

- **Mozc**: `--mozc-profile` に Mozc のフォルダを指定します。Google 日本語入力と同じ形式ですが、試していません。
- **ATOK、MS-IME、Google で登録した単語**: それぞれの辞書ツールでテキストに書き出し、`import-words` に渡します。
  形式は自動で判別します。実際のファイルでは試していません。
- **それ以外の履歴**: `読み<TAB>語` を1行に1つ書いたテキストを、`import-history --tsv` に渡します。
  3列目に最後に使った日時（1970年からの秒数）、4列目に直前に打った語を足せます。

### 別の Mac へ移すとき

Zakkoku と Google の履歴は、別の Mac では復号できません。履歴を書き出す道具もまだありません。
次のものは移せます。

- 手順 1 で書き出した2つのテキスト。新しい Mac で `import-history --tsv` と `import-words` に渡します。
- `user_dictionary.db`、`ai_choices.json`、`mixed_input.json`、`ai_conversion.json`。Zakkoku を止めてから、同じ場所へ写します。
