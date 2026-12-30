#!/bin/zsh
# Builds NotchPlayer.app (with embedded NotchMRHelper.app) into ./build
set -euo pipefail
cd "$(dirname "$0")"
OUT=build; APP=$OUT/NotchPlayer.app; HELPER=$APP/Contents/Helpers/NotchMRHelper.app
FLAGS=(-O -swift-version 5 -target arm64-apple-macos14.0)
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$HELPER/Contents/MacOS"
cp AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

swiftc "${FLAGS[@]}" Helper/main.swift -o "$HELPER/Contents/MacOS/NotchMRHelper"
cat > "$HELPER/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.apple.controlcenter.notchmrhelper</string>
<key>CFBundleExecutable</key><string>NotchMRHelper</string>
<key>CFBundleName</key><string>NotchMRHelper</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>
P
codesign -f -s - -i com.apple.controlcenter.notchmrhelper "$HELPER"

# MediaCoreUI draws Apple Music's moving background. It's private, so Interfaces/ describes the parts
# used, and it's linked weakly: the app still starts on a macOS that doesn't have them.
swiftc "${FLAGS[@]}" -I Interfaces -F "$(xcrun --show-sdk-path)/System/Library/PrivateFrameworks" \
  -Xlinker -weak_framework -Xlinker MediaCoreUI App/*.swift -o "$APP/Contents/MacOS/NotchPlayer"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.notchplayer.app</string>
<key>CFBundleExecutable</key><string>NotchPlayer</string>
<key>CFBundleName</key><string>NotchPlayer</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
<key>NSAudioCaptureUsageDescription</key><string>NotchPlayer listens to Apple Music's output so the waveform moves with the music. Nothing is recorded or saved.</string>
<key>NSAppleEventsUsageDescription</key><string>NotchPlayer uses this to favourite the current Apple Music track.</string>
</dict></plist>
P
# Sign with the "KittiDon Local Signing" certificate when this Mac has one, so macOS keeps NotchPlayer's
# permissions across rebuilds: an ad-hoc signature changes with every build. Without it, sign ad-hoc.
SIGN="-"
security find-identity -p codesigning 2>/dev/null | grep -q '"KittiDon Local Signing"' && SIGN="KittiDon Local Signing"
# The helper inside stays ad-hoc: it needs no permissions.
codesign -f -s "$SIGN" -i dev.notchplayer.app "$APP"
echo "Built $APP"

# Keep the installed copy in /Applications up to date (if installed).
if [[ -d /Applications/NotchPlayer.app ]]; then
  pkill -x NotchPlayer 2>/dev/null || true
  ditto "$APP" /Applications/NotchPlayer.app
  touch /Applications/NotchPlayer.app   # macOS caches icons by the bundle's date; ditto keeps the old one
  echo "Updated /Applications/NotchPlayer.app (relaunch with: open /Applications/NotchPlayer.app)"
fi
