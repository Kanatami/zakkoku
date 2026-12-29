# Zakkoku

macOS 用の日本語入力。[Genmai](https://github.com/subdiox/genmai-ime) 1.3.0 をもとに、ライブ変換や英語の自動判別を足した。
変換はすべて Mac の中で行い、打った文字は外へ送らない。

- 変換エンジンは [Mozc](https://github.com/google/mozc) を Swift へ移植したもの。文全体の変換には、Neural Engine で動く
  [genmai-90M](https://huggingface.co/subdiox/genmai-90M) を使う
- 名前は雑穀から。アプリ名、bundle ID、設定の場所が Genmai と別なので、入れても Genmai を上書きしない

## Genmai に足した機能

| 機能 | 内容 |
|:---|:---|
| ライブ変換 | 打っている文を、その場で変換して表示 |
| 打ち間違いの修正 | キーを1つ打ち間違えた読みを、正しい読みとして変換 |
| 英語の自動判別 | 入力ソースを切り替えずに打った英単語を、英字のまま残す。初めは切 |
| 選び直しの学習 | 選び直した変換を覚えて、次から優先 |
| スペースで予測候補を選択 | 変換候補の2番目以降に、直前まで出ていた予測候補を並べる |
| ローマ字の打ち直し | 英字入力のまま打ったローマ字を、日本語に変換し直す |
| 履歴と単語の取り込み | Google 日本語入力と macOS 標準の日本語入力が覚えた語、macOS に登録した単語 |
| 入力の記録 | 打ったキー、消した字、確定した文を Mac の中に保存 |

## 使い方

| キー | 動作 |
|:---|:---|
| Return | 表示されている変換を確定 |
| Esc | かなの表示に戻す。もう一度押すと入力を取り消す |
| スペース | 打ったとおりの読みを変換し、候補を表示 |
| Tab、↓ | 予測候補を選択 |
| Ctrl+Shift+R | カーソル直前または選択範囲のローマ字を日本語に変換 |

### 英語の自動判別

入力メニューの「英語を自動で見分ける」で有効になる。ひらがな入力のまま `dockerdeugokasu` と打てば「dockerで動かす」。

| キー | 動作 |
|:---|:---|
| Shift+スペース | 読み方を切り替える。日本語になった英単語を英語に、英語になった日本語をかなに |
| スペース | 英単語の直後なら、表示のとおりに確定して空白を入れる。かなの直後なら、最後の英単語までを確定して残りのかなを変換 |
| Delete | 英単語の直後なら、1文字だけ消す |

- `data`、`name` のようにローマ字としても読める語は、打っている間は日本語扱い。0.25 秒手を止めるか確定した時点で、英語かどうかを決める
- Shift+スペースで切り替えて確定した語は覚えるので、次からは切り替えなくてよい。保存先は
  `~/Library/Application Support/Zakkoku/mixed_input.json`
- 「し」を `si` と打つか `shi` と打つかといった打ち方の癖も数えていて、使わない綴りほど英語とみなす
- `python3`、`/usr/local` のように英単語に付いた数字と記号は、打ったまま残る。日本語に付いた句読点とかっこは「、」「。」「（）」
- 英語と判定した入力には、予測候補の窓を出さない
- 大文字を打った入力は、確定するまで Genmai と同じ動き

わかっている誤り。どれも Shift+スペースで直せる。

- `make`、`name`、`token` のように日本語としても読める英単語は、覚えるまで日本語になる
- 初めて打つ名前の一部がローマ字として読めると、そこだけ日本語になる
- 打ち間違いを含む日本語は、間違えた部分が英語になることがある

### 打ち間違いの修正

「はぴょうした」と打つと「発表した」になる。次の場合は直らない。

- 最後の1文字を打ち間違えて、そのまま確定したとき
- 末尾に英字が残っているとき
- 隣り合う2か所以上を打ち間違えたとき
- 読みが40文字を超えるとき

## インストール

Apple シリコンの Mac が必要。動作を確かめたのは macOS 27 だけ（Genmai は macOS 15 以降に対応）。

### インストーラーで入れる

1. [リリース](https://github.com/Kanatami/zakkoku/releases/latest)の `Zakkoku.pkg` を取得して開く。Apple の署名と公証を
   受けていないので、ブラウザで落としたものは macOS に止められる。ターミナルで取得すれば、そのまま開ける

   ```sh
   curl -LO https://github.com/Kanatami/zakkoku/releases/latest/download/Zakkoku.pkg
   open Zakkoku.pkg
   ```

   ブラウザで落とした場合は、`xattr -d com.apple.quarantine ~/Downloads/Zakkoku.pkg` のあとで開く

2. システム設定の「キーボード」→「入力ソース」で、日本語の「ひらがな (Zakkoku)」を足す。macOS 27 で足せないときは、
   このリポジトリを取得して `Tools/input-source/use-zakkoku.sh` を実行する（Xcode のコマンドラインツールが要る）

3. Zakkoku の設定の「AI」で「ダウンロード」を押してモデルを入れ、「入力中に自動で変換する（ライブ変換）」をオンにする

### ソースから作る

Xcode 26 以降が必要。

1. リポジトリを取得してアプリを作る。辞書は自動でダウンロードされる

   ```sh
   git clone https://github.com/Kanatami/zakkoku.git
   cd zakkoku
   git submodule update --init --depth 1
   Tools/make_ime_bundle.sh
   ```

2. アプリを入れ替えて起動

   ```sh
   pkill -x ZakkokuIME
   rm -rf ~/Library/Input\ Methods/Zakkoku.app
   cp -R build/Zakkoku.app ~/Library/Input\ Methods/
   open -g ~/Library/Input\ Methods/Zakkoku.app
   ```

3. 入力ソースを ABC と Zakkoku の「ひらがな」に切り替える。Google 日本語入力へ戻すときは `use-google.sh`

   ```sh
   Tools/input-source/use-zakkoku.sh
   ```

4. モデルとライブ変換の設定は、インストーラーの手順 3 と同じ

### Genmai から移る

Genmai の履歴、登録した単語、設定、モデルは `~/Library/Application Support/Genmai/` にある。
Zakkoku を初めて起動する前に写せば、そのまま引き継げる。

```sh
pkill -x GenmaiIME
ditto ~/Library/Application\ Support/Genmai ~/Library/Application\ Support/Zakkoku
```

写したら、システム設定の入力ソースから Genmai を外す。

## 設定

設定画面にない項目は `~/Library/Application Support/Zakkoku/ai_conversion.json` に書く。
`live_conversion`、`mixed_input`、`typo_correction` は入力メニューからも切り替えられる。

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

ほかの日本語入力が覚えた内容を Zakkoku に足せる。Zakkoku にある内容は変わらず、繰り返しても重複しない。

- Google 日本語入力の予測変換の履歴
- macOS 標準の日本語入力が覚えた語句、人名、選んだ変換、2語のつながり
- macOS に登録した単語（ユーザ辞書）

手順、確認のしかた、戻し方は [AGENTS.md](AGENTS.md#履歴と単語の取り込み) に書いた。AI に作業を頼むときも、このファイルを読ませるとよい。

## 入力の記録

記録は2種類。どちらも `~/Library/Application Support/Zakkoku/typing-log/` に日ごとに保存する。

- `ime-日付.jsonl`: Zakkoku で打ったキー、かなの変化、表示、候補、確定、取り消し。`typing_log` を `true` にすると始まる
- `keys-日付.jsonl`: ABC を含む、Mac 全体で打ったキー。下の手順で記録アプリを入れると始まる

```sh
Tools/typing-recorder/install.sh
open ~/Applications/ZakkokuTypingRecorder.app --args --request
```

2つ目のコマンドのあと、システム設定の「プライバシーとセキュリティ」→「入力監視」で ZakkokuTypingRecorder をオンにする。

| コマンド | 動作 |
|:---|:---|
| `Tools/typing-recorder/show.py --fixes` | 今日の打ち直し、取り消し、確定を時刻順に表示 |
| `Tools/typing-recorder/install.sh --stop` | Mac 全体の記録を停止 |
| `Tools/typing-recorder/install.sh --start` | 記録を再開 |
| `Tools/typing-recorder/install.sh --remove` | 記録アプリを削除。記録は残る |

> [!CAUTION]
> 記録は暗号化していない。macOS のパスワード欄は記録されないが、普通の入力欄やターミナルで打ったパスワードや
> API キーは残ることがある。記録したファイルをリポジトリに入れないこと。

## 測定結果

M2 Pro で、1文字 120 ミリ秒の速さで打つ操作を再現して測った。問題集は
[AJIMEE](https://github.com/azooKey/AJIMEE-Bench) と
[HardBench](https://github.com/fangquinlan/KanaKanji-HardBench) で、どちらも Genmai の開発に使われているもの。

| 測ったもの | 正解 |
|:---|---:|
| AJIMEE、最後の文字の 0.7 秒後に確定 | 192 / 200 |
| HardBench、最後の文字の直後に確定 | 305 / 400 |
| 打ち間違いを1か所入れた文、直後に確定 | 53 / 100 |
| 同じ文、修正をオフにした場合 | 0 / 100 |

消費電力は測っていない。測定の詳細と採用しなかった案は [CLAUDE.md](CLAUDE.md) にある。

## 開発

- `live-conversion` が Zakkoku、`main` が Genmai のブランチ
- プログラムの中の名前（`GenmaiClient` などのモジュール、`genmai-cli`、`genmai.data`、環境変数 `GENMAI_*`）は Genmai のまま。
  Genmai の変更を取り込みやすくするため
- ビルド、テスト、評価の手順は [DEVELOPMENT.md](DEVELOPMENT.md)
- iOS 用のキーボードも入っているが、Zakkoku では動作を確かめていない

## ライセンス

Genmai と同じ [BSD 3-Clause License](LICENSE)。Genmai は subdiox 氏、Mozc は Google の著作物で、
Zakkoku はどちらの公式な配布物でもない。

- 辞書は IPAdic、[日本語用法辞書](https://github.com/hiroyuki-komatsu/japanese-usage-dictionary)、日本郵便、
  [SudachiDict](https://github.com/WorksApplications/SudachiDict) のデータを含む
- モデルは CC BY-SA 4.0 で、別に配布されている
- 英単語の表 `Data/mixed/english_words.tsv` は、[wordfreq](https://github.com/rspeer/wordfreq) のデータと
  [Homebrew](https://github.com/Homebrew/homebrew-core) の公開名から作った。利用条件は CC BY-SA 4.0 で、
  出典は [Data/mixed/NOTICE.md](Data/mixed/NOTICE.md)

第三者の著作物の表示は [DEVELOPMENT.md](DEVELOPMENT.md#third-party-notices) にまとめてある。
