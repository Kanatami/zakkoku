#!/bin/zsh
# 日本語入力を Google 日本語入力に戻す。有効な入力ソースは ABC と「ひらがな (Google)」の2つになる。
set -e
D=${0:A:h}
# tisreg は初回にビルドする（実行ファイルはリポジトリに入れていない）
[ -x "$D/tisreg" ] || swiftc -O -o "$D/tisreg" "$D/tisreg.swift"
G=com.google.inputmethod.Japanese
defaults write com.apple.inputsources AppleEnabledThirdPartyInputSources -array \
  "<dict><key>Bundle ID</key><string>$G</string><key>InputSourceKind</key><string>Keyboard Input Method</string></dict>" \
  "<dict><key>Bundle ID</key><string>$G</string><key>Input Mode</key><string>com.apple.inputmethod.Japanese</string><key>InputSourceKind</key><string>Input Mode</string></dict>"
sleep 1
"$D/tisreg" enable com.apple.keylayout.US > /dev/null; sleep 1; "$D/tisreg" disable com.apple.keylayout.US > /dev/null; sleep 1
# Ctrl+Space（前の入力ソース）が1回目から効くように、日本語 → ABC の順に一度選んでおく
"$D/tisreg" select $G.base > /dev/null; sleep 0.5; "$D/tisreg" select com.apple.keylayout.ABC > /dev/null; sleep 0.5
"$D/tisreg" current
