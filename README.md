# Genmai ライブ変換版

macOS 用の日本語入力 [Genmai](https://github.com/subdiox/genmai-ime) 1.2.3 に、ライブ変換などを足した個人用の改良版です。
変換は Mac の中だけで行い、打った文字を外部へ送りません。

変換エンジンは [Mozc](https://github.com/google/mozc) を Swift へ移植したものです。文全体の変換には、Neural Engine で動く
[genmai-90M](https://huggingface.co/subdiox/genmai-90M) を使います。

## 元の Genmai に足した機能

| 機能 | 内容 |
|:---|:---|
| ライブ変換 | 打っている文を、その場で変換して表示します |
| 打ち間違いの修正 | キーを1つ打ち間違えた読みを、正しい読みとして変換します |
| 選び直しの学習 | 選び直した変換を覚え、次から優先します |
| スペースで予測候補を選択 | 変換候補の2番目以降に、直前まで出ていた予測候補を並べます |
| ローマ字の打ち直し | 英字入力のまま打ったローマ字を、日本語に変換し直します |
| 履歴の取り込み | Google 日本語入力と macOS 標準の日本語入力が覚えた語を取り込みます |
| 入力の記録 | 打ったキー、消した字、確定した文を Mac の中に保存します |

## 使い方

| キー | 動作 |
|:---|:---|
| Return | 表示されている変換を確定 |
| Esc | かなの表示に戻す。もう一度押すと入力を取り消す |
| スペース | 打ったとおりの読みを変換し、候補を表示 |
| Tab、↓ | 予測候補を選択 |
| Ctrl+Shift+R | カーソル直前または選択範囲のローマ字を日本語に変換 |

### 打ち間違いの修正

「はぴょうした」と打つと「発表した」と表示します。次の場合は直りません。

- 最後の1文字を打ち間違えて、そのまま確定したとき
- 末尾に英字が残っているとき
- 隣り合う2か所以上を打ち間違えたとき
- 読みが40文字を超えるとき

## インストール

Apple シリコンの Mac と Xcode 26 以降が必要です。元の Genmai は macOS 15 以降に対応しています。
この改良版の動作は macOS 27 で確認しています。

1. リポジトリを取得し、アプリを作ります。辞書は自動でダウンロードされます。

   ```sh
   git clone https://github.com/Kanatami/genmai-ime.git
   cd genmai-ime
   git submodule update --init --depth 1
   Tools/make_ime_bundle.sh
   ```

2. アプリを入れ替えて起動します。

   ```sh
   pkill -x GenmaiIME
   rm -rf ~/Library/Input\ Methods/Genmai.app
   cp -R build/Genmai.app ~/Library/Input\ Methods/
   open -g ~/Library/Input\ Methods/Genmai.app
   ```

3. 入力ソースを ABC と Genmai の「ひらがな」に切り替えます。Google 日本語入力へ戻すときは `use-google.sh` を使います。

   ```sh
   Tools/input-source/use-genmai.sh
   ```

4. Genmai の設定の「AI」で「ダウンロード」を押し、モデルを入れます。続けて「入力中に自動で変換する（ライブ変換）」をオンにします。

> [!WARNING]
> アップデートの知らせから元の Genmai の新しい版を入れると、この改良版は上書きされ、足した機能が使えなくなります。

## 設定

設定画面にない項目は `~/Library/Application Support/Genmai/ai_conversion.json` に書きます。

| 項目 | 既定値 | 内容 |
|:---|:---|:---|
| `live_conversion` | `false` | ライブ変換 |
| `learn_choices` | `true` | 選び直しの学習 |
| `typo_correction` | `true` | 打ち間違いの修正 |
| `suggestions_in_conversion` | `true` | スペースで予測候補を選択 |
| `typing_log` | `false` | Genmai で打った内容の記録 |
| `refine_delay_ms` | `50` | 打鍵が止まってから精密な変換を始めるまでの時間 |
| `live_commit_wait_ms` | `600` | Return を押したときに変換結果を待つ時間の上限 |

## 履歴の取り込み

Genmai を止めてから取り込みます。繰り返しても重複しません。`--dry-run` を付けると、書き込まずに件数だけを表示します。

```sh
swift build -c release --product genmai-cli
Tools/export_apple_ime_learning.py > /tmp/apple-words.tsv
pkill -x GenmaiIME
.build/release/genmai-cli import-history \
  --mozc-profile "$HOME/Library/Application Support/Google/JapaneseInput" \
  --tsv /tmp/apple-words.tsv
rm /tmp/apple-words.tsv
open -g ~/Library/Input\ Methods/Genmai.app
```

## 入力の記録

記録は2種類あり、`~/Library/Application Support/Genmai/typing-log/` に日ごとに保存します。

- `ime-日付.jsonl`: Genmai で打ったキー、かなの変化、表示、候補、確定、取り消し。`typing_log` を `true` にすると始まります。
- `keys-日付.jsonl`: ABC を含む、Mac 全体で打ったキー。次の手順で記録アプリを入れると始まります。

```sh
Tools/typing-recorder/install.sh
open ~/Applications/GenmaiTypingRecorder.app --args --request
```

2つ目のコマンドのあと、システム設定の「プライバシーとセキュリティ」→「入力監視」で GenmaiTypingRecorder をオンにします。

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

AJIMEE と HardBench は、打ち間違いの修正を足す前の値です。正しく打った100文では、修正のオンとオフで結果は同じでした。
消費電力は測っていません。測定の詳細と採用しなかった案は [CLAUDE.md](CLAUDE.md) にあります。

## 開発

- `live-conversion` が改良版、`main` が元の Genmai のブランチです。
- ビルド、テスト、評価の手順は [DEVELOPMENT.md](DEVELOPMENT.md) にあります。
- iOS 用のキーボードも元のまま入っていますが、この改良版では動作を確認していません。

## ライセンス

元の Genmai と同じ [BSD 3-Clause License](LICENSE) です。元の Genmai は subdiox 氏、Mozc は Google の著作物です。
この改良版は、どちらの公式な配布物でもありません。

辞書は IPAdic、[日本語用法辞書](https://github.com/hiroyuki-komatsu/japanese-usage-dictionary)、日本郵便、
[SudachiDict](https://github.com/WorksApplications/SudachiDict) のデータを含みます。モデルは CC BY-SA 4.0 で別に配布されています。
詳しくは [第三者の著作物の表示](DEVELOPMENT.md#third-party-notices)にあります。
