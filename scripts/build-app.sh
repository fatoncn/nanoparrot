#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
bin="$(swift build -c release --show-bin-path)"
app=dist/NanoParrot.app
mkdir -p "$app/Contents/MacOS"
install -m 755 "$bin/NanoParrot" "$app/Contents/MacOS/NanoParrot"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>NanoParrot</string>
    <key>CFBundleDisplayName</key><string>NanoParrot</string>
    <key>CFBundleIdentifier</key><string>com.fatoncn.nanoparrot</string>
    <key>CFBundleExecutable</key><string>NanoParrot</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
codesign --force --deep -s - "$app"
codesign --verify --deep --strict "$app"
echo "Built $app"
