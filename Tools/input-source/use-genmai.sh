#!/bin/zsh
# 日本語入力を Genmai（ライブ変換つき）にする。有効な入力ソースは ABC と Genmai の「ひらがな」の2つになる。
# 戻すときは use-google.sh。
# macOS 27 はシステム設定からも API からも他社製の入力モードの有効化を受け付けないので、設定を直接書いて、
# US 配列を一度出し入れして読み直させる。
set -e
D=${0:A:h}
# tisreg は初回にビルドする（実行ファイルはリポジトリに入れていない）
[ -x "$D/tisreg" ] || swiftc -O -o "$D/tisreg" "$D/tisreg.swift"
G=io.github.subdiox.genmai.inputmethod.Japanese
[ -d "$HOME/Library/Input Methods/Genmai.app" ] || { echo "Genmai.app が ~/Library/Input Methods にありません"; exit 1; }
"$D/tisreg" register "$HOME/Library/Input Methods/Genmai.app"
defaults write com.apple.inputsources AppleEnabledThirdPartyInputSources -array \
  "<dict><key>Bundle ID</key><string>$G</string><key>InputSourceKind</key><string>Keyboard Input Method</string></dict>" \
  "<dict><key>Bundle ID</key><string>$G</string><key>Input Mode</key><string>com.apple.inputmethod.Japanese</string><key>InputSourceKind</key><string>Input Mode</string></dict>"
sleep 1
"$D/tisreg" enable com.apple.keylayout.US > /dev/null; sleep 1; "$D/tisreg" disable com.apple.keylayout.US > /dev/null; sleep 1
# Ctrl+Space（前の入力ソース）が1回目から効くように、日本語 → ABC の順に一度選んでおく
"$D/tisreg" select $G.base > /dev/null; sleep 0.5; "$D/tisreg" select com.apple.keylayout.ABC > /dev/null; sleep 0.5
"$D/tisreg" current
