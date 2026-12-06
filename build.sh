#!/bin/sh
# Builds build/Lidless.app (universal, macOS 13+). Copy it to /Applications yourself when you're happy with it.
set -e
cd "$(dirname "$0")"
VERSION=${VERSION:-0.1.0}
MIN=13.0
APP="build/Lidless.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Library/LaunchAgents"
TMP=$(mktemp -d)
swiftc -O -target arm64-apple-macos$MIN main.swift -o "$TMP/arm64"
swiftc -O -target x86_64-apple-macos$MIN main.swift -o "$TMP/x86_64"
lipo -create "$TMP/arm64" "$TMP/x86_64" -output "$APP/Contents/MacOS/Lidless"
rm -rf "$TMP"
cp com.appxtream.lidless.watchdog.plist "$APP/Contents/Library/LaunchAgents/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>Lidless</string>
  <key>CFBundleIdentifier</key><string>com.appxtream.lidless</string>
  <key>CFBundleName</key><string>Lidless</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>$MIN</string>
</dict></plist>
PLIST
codesign -fs - "$APP"
echo "Built $APP"
