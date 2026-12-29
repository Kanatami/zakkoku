# Zakkoku

macOS 用の日本語入力です。[Genmai](https://github.com/subdiox/genmai-ime) 1.3.0 をもとに、ライブ変換や英語の自動判別などを足しました。
変換は Mac の中だけで行い、打った文字を外部へ送りません。

名前は雑穀から取りました。アプリの名前、bundle ID、設定の場所が元の Genmai と違うので、入れても元の Genmai を上書きしません。

変換エンジンは [Mozc](https://github.com/google/mozc) を Swift へ移植したものです。文全体の変換には、Neural Engine で動く
[genmai-90M](https://huggingface.co/subdiox/genmai-90M) を使います。

## 元の Genmai に足した機能

| 機能 | 内容 |
|:---|:---|
| ライブ変換 | 打っている文を、その場で変換して表示します |
| 打ち間違いの修正 | キーを1つ打ち間違えた読みを、正しい読みとして変換します |
| 英語の自動判別 | 入力ソースを切り替えずに打った英単語を、英字のまま残します。初めは切です |
| 選び直しの学習 | 選び直した変換を覚え、次から優先します |
| スペースで予測候補を選択 | 変換候補の2番目以降に、直前まで出ていた予測候補を並べます |
| ローマ字の打ち直し | 英字入力のまま打ったローマ字を、日本語に変換し直します |
| 履歴と単語の取り込み | Google 日本語入力と macOS 標準の日本語入力が覚えた語と、macOS に登録した単語を取り込みます |
| 入力の記録 | 打ったキー、消した字、確定した文を Mac の中に保存します |

## 使い方

| キー | 動作 |
|:---|:---|
| Return | 表示されている変換を確定 |
| Esc | かなの表示に戻す。もう一度押すと入力を取り消す |
| スペース | 打ったとおりの読みを変換し、候補を表示 |
| Tab、↓ | 予測候補を選択 |
| Ctrl+Shift+R | カーソル直前または選択範囲のローマ字を日本語に変換 |

### 英語の自動判別

入力メニューの「英語を自動で見分ける」を選ぶと始まります。ひらがな入力のまま `dockerdeugokasu` と打つと
「dockerで動かす」と表示します。

| キー | 動作 |
|:---|:---|
| Shift+スペース | 読み方を切り替える。日本語になった英単語を英語に、英語になった日本語をかなに変える |
| スペース | 英単語の直後では、表示のとおりに確定して空白を入れる。かなの直後では、最後の英単語までを確定し、残りのかなを変換する |
| Delete | 英単語の直後では、1文字だけ消す |

- `data`、`name` のようにローマ字としても読める語は、打っている間は日本語として扱います。打つのを 0.25 秒止めるか
  確定すると、英語かどうかを決めます。
- Shift+スペースで切り替えて確定すると、その語を覚え、次からは切り替えなくても同じ読み方になります。
  覚えた内容は `~/Library/Application Support/Zakkoku/mixed_input.json` に保存します。
- 「し」を `si` と打つか `shi` と打つかなど、かなの打ち方を確定のたびに数えます。使わない綴りは、英語とみなしやすくなります。
- `python3`、`/usr/local` のように、英単語に付いた数字と記号は打ったまま残します。日本語に付いた句読点とかっこは
  「、」「。」「（）」になります。
- 英語と判定した入力には、予測候補の窓を出しません。
- 大文字を打つと、その入力は確定するまで元の Genmai の動きになります。

次の誤りがあります。Shift+スペースで直します。

- `make`、`name`、`token` のように日本語の語としても読める英単語は、覚えるまで日本語になります。
- 初めて打つ名前のうち、一部がローマ字として読めるものは、読める部分が日本語になります。
- 打ち間違いを含む日本語は、間違えた部分が英語になることがあります。

### 打ち間違いの修正

「はぴょうした」と打つと「発表した」と表示します。次の場合は直りません。

- 最後の1文字を打ち間違えて、そのまま確定したとき
- 末尾に英字が残っているとき
- 隣り合う2か所以上を打ち間違えたとき
- 読みが40文字を超えるとき

## インストール

Apple シリコンの Mac と Xcode 26 以降が必要です。元の Genmai は macOS 15 以降に対応しています。
Zakkoku の動作は macOS 27 で確認しています。

1. リポジトリを取得し、アプリを作ります。辞書は自動でダウンロードされます。

   ```sh
   git clone https://github.com/Kanatami/zakkoku.git
   cd zakkoku
   git submodule update --init --depth 1
   Tools/make_ime_bundle.sh
   ```

2. アプリを入れ替えて起動します。

   ```sh
   pkill -x ZakkokuIME
   rm -rf ~/Library/Input\ Methods/Zakkoku.app
   cp -R build/Zakkoku.app ~/Library/Input\ Methods/
   open -g ~/Library/Input\ Methods/Zakkoku.app
   ```

3. 入力ソースを ABC と Zakkoku の「ひらがな」に切り替えます。Google 日本語入力へ戻すときは `use-google.sh` を使います。

   ```sh
   Tools/input-source/use-zakkoku.sh
   ```

4. Zakkoku の設定の「AI」で「ダウンロード」を押し、モデルを入れます。続けて「入力中に自動で変換する（ライブ変換）」をオンにします。

### 元の Genmai から移る

元の Genmai の履歴、登録した単語、設定、モデルは `~/Library/Application Support/Genmai/` にあります。
Zakkoku を初めて起動する前に、次のコマンドで写すと引き継げます。

```sh
pkill -x GenmaiIME
ditto ~/Library/Application\ Support/Genmai ~/Library/Application\ Support/Zakkoku
```

写したあと、システム設定の入力ソースから元の Genmai を外します。

## 設定

設定画面にない項目は `~/Library/Application Support/Zakkoku/ai_conversion.json` に書きます。
`live_conversion`、`mixed_input`、`typo_correction` は、入力メニューからも切り替えられます。

| 項目 | 既定値 | 内容 |
|:---|:---|:---|
| `live_conversion` | `false` | ライブ変換 |
| `learn_choices` | `true` | 選び直しの学習 |
| `typo_correction` | `true` | 打ち間違いの修正 |
| `mixed_input` | `false` | 英語の自動判別。`live_conversion` が `true` のときに働く |
| `suggestions_in_conversion` | `true` | スペースで予測候補を選択 |
| `typing_log` | `false` | Zakkoku で打った内容の記録 |
| `typo_delay_ms` | `50` | 打鍵が止まってから打ち間違いを探し始めるまでの時間 |
| `live_commit_wait_ms` | `600` | Return を押したときに変換結果を待つ時間の上限 |

## 履歴と単語の取り込み

次の内容を Zakkoku に足せます。Zakkoku にある内容は変えず、繰り返しても重複しません。

- Google 日本語入力の予測変換の履歴
- macOS 標準の日本語入力が覚えた語句、人名、選んだ変換、2語のつながり
- macOS に登録した単語（ユーザ辞書）

手順、確認のしかた、戻し方は [AGENTS.md](AGENTS.md#履歴と単語の取り込み) にあります。AI に作業を頼むときも、このファイルを読ませてください。

## 入力の記録

記録は2種類あり、`~/Library/Application Support/Zakkoku/typing-log/` に日ごとに保存します。

- `ime-日付.jsonl`: Zakkoku で打ったキー、かなの変化、表示、候補、確定、取り消し。`typing_log` を `true` にすると始まります。
- `keys-日付.jsonl`: ABC を含む、Mac 全体で打ったキー。次の手順で記録アプリを入れると始まります。

```sh
Tools/typing-recorder/install.sh
open ~/Applications/ZakkokuTypingRecorder.app --args --request
```

2つ目のコマンドのあと、システム設定の「プライバシーとセキュリティ」→「入力監視」で ZakkokuTypingRecorder をオンにします。

| コマンド | 動作 |
|:---|:---|
| `Tools/typing-recorder/show.py --fixes` | 今日の打ち直し、取り消し、確定を時刻順に表示 |
| `Tools/typing-recorder/install.sh --stop` | Mac 全体の記録を停止 |
| `Tools/typing-recorder/install.sh --start` | 記録を再開 |
| `Tools/typing-recorder/install.sh --remove` | 記録アプリを削除。記録は残る |

> [!CAUTION]
> 記録は暗号化していません。macOS のパスワード欄は記録されませんが、普通の入力欄やターミナルで打ったパスワードや
> API キーは残ることがあります。記録したファイルをこのリポジトリに入れないでください。

## 測定結果

M2 Pro で、1文字 120 ミリ秒の速さで打つ操作を再現して測りました。問題集は
[AJIMEE](https://github.com/azooKey/AJIMEE-Bench) と
[HardBench](https://github.com/fangquinlan/KanaKanji-HardBench) です。どちらも元の Genmai の開発に使われています。

| 測ったもの | 正解 |
|:---|---:|
| AJIMEE、最後の文字の 0.7 秒後に確定 | 192 / 200 |
| HardBench、最後の文字の直後に確定 | 305 / 400 |
| 打ち間違いを1か所入れた文、直後に確定 | 53 / 100 |
| 同じ文、修正をオフにした場合 | 0 / 100 |

消費電力は測っていません。測定の詳細と採用しなかった案は [CLAUDE.md](CLAUDE.md) にあります。

## 開発

- `live-conversion` が Zakkoku、`main` が元の Genmai のブランチです。
- プログラムの中の名前（`GenmaiClient` などのモジュール、`genmai-cli`、`genmai.data`、環境変数 `GENMAI_*`）は、
  元の Genmai の変更を取り込めるように、変えていません。
- ビルド、テスト、評価の手順は [DEVELOPMENT.md](DEVELOPMENT.md) にあります。
- iOS 用のキーボードも入っていますが、Zakkoku では動作を確認していません。

## ライセンス

元の Genmai と同じ [BSD 3-Clause License](LICENSE) です。元の Genmai は subdiox 氏、Mozc は Google の著作物です。
Zakkoku は、どちらの公式な配布物でもありません。

辞書は IPAdic、[日本語用法辞書](https://github.com/hiroyuki-komatsu/japanese-usage-dictionary)、日本郵便、
[SudachiDict](https://github.com/WorksApplications/SudachiDict) のデータを含みます。モデルは CC BY-SA 4.0 で別に配布されています。

英語の自動判別が使う英単語の表 `Data/mixed/english_words.tsv` は、[wordfreq](https://github.com/rspeer/wordfreq) の
データと [Homebrew](https://github.com/Homebrew/homebrew-core) の公開名から作りました。利用条件は CC BY-SA 4.0 です。
出典は [Data/mixed/NOTICE.md](Data/mixed/NOTICE.md) にあります。
詳しくは [第三者の著作物の表示](DEVELOPMENT.md#third-party-notices)にあります。
