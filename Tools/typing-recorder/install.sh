#!/bin/zsh
# Builds ZakkokuTypingRecorder.app into ~/Applications and starts it at login (launchd).
# Building again changes the ad hoc signature: macOS then wants the Input Monitoring permission again.
#   install.sh            build, install, start
#   install.sh --stop     stop recording (until --start)
#   install.sh --start    start again
#   install.sh --remove   stop and remove the application (the logs stay)
set -eu
HERE=${0:A:h}
LABEL=io.github.kanatami.zakkoku.typing-recorder
APP="$HOME/Applications/ZakkokuTypingRecorder.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
DOMAIN="gui/$(id -u)"

stop() { launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true }
start() { launchctl enable "$DOMAIN/$LABEL"; launchctl bootstrap "$DOMAIN" "$PLIST" }

case "${1:-}" in
  --stop) stop; launchctl disable "$DOMAIN/$LABEL"; echo "stopped"; exit 0 ;;
  --start) stop; sleep 1; start; echo "started"; exit 0 ;;
  --remove) stop; rm -rf "$APP" "$PLIST"; echo "removed (the logs stay)"; exit 0 ;;
esac

stop
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "${PLIST:h}"
swiftc -O -swift-version 6 -o "$APP/Contents/MacOS/ZakkokuTypingRecorder" "$HERE/main.swift"
cat > "$APP/Contents/Info.plist" <<PLIST_END
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleName</key><string>ZakkokuTypingRecorder</string>
  <key>CFBundleExecutable</key><string>ZakkokuTypingRecorder</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST_END
codesign --force --sign - "$APP"
cat > "$PLIST" <<PLIST_END
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/ZakkokuTypingRecorder</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>15</integer>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
</dict></plist>
PLIST_END
start
echo "installed: $APP"
echo "permission: open \"$APP\" --args --request   (then turn it on in Input Monitoring)"
