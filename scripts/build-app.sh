#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

universal=false
for arg in "$@"; do
    case "$arg" in
        --universal) universal=true ;;
        *)
            echo "Usage: $0 [--universal]" >&2
            exit 1
            ;;
    esac
done

if [[ -n "${NANOPARROT_VERSION+x}" ]]; then
    if [[ "$NANOPARROT_VERSION" == *$'\n'* || "$NANOPARROT_VERSION" == *$'\r'* ]]; then
        echo "Invalid multi-line NANOPARROT_VERSION" >&2
        exit 1
    fi
    raw_version="$NANOPARROT_VERSION"
else
    line_count="$(awk 'END { print NR }' VERSION)"
    if [[ "$line_count" -ne 1 ]]; then
        echo "Invalid VERSION: expected single line, got ${line_count} lines" >&2
        exit 1
    fi
    raw_version=""
    IFS= read -r raw_version < VERSION || [[ -n "$raw_version" ]]
    raw_version="${raw_version%$'\r'}"
fi

version="${raw_version#v}"
if [[ ! "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z]+(\.[0-9A-Za-z]+)*)?$ ]]; then
    echo "Invalid version: $raw_version" >&2
    exit 1
fi
base_version="${version%%-*}"
display_version_entry=""
if [[ "$version" == *-* ]]; then
    display_version_entry=$'\n    <key>NanoParrotDisplayVersion</key><string>'"${version}"'</string>'
fi

if $universal; then
    swift build -c release --arch arm64 --arch x86_64
    bin="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
else
    swift build -c release
    bin="$(swift build -c release --show-bin-path)"
fi

app=dist/NanoParrot.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin/NanoParrot" "$app/Contents/MacOS/NanoParrot"
swift scripts/generate-icon.swift --icns "$app/Contents/Resources/AppIcon.icns"

if $universal; then
    archs="$(lipo -archs "$app/Contents/MacOS/NanoParrot")"
    if [[ "$archs" != *arm64* || "$archs" != *x86_64* ]]; then
        echo "Expected universal binary (arm64 + x86_64), got: $archs" >&2
        exit 1
    fi
fi

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>NanoParrot</string>
    <key>CFBundleDisplayName</key><string>NanoParrot</string>
    <key>CFBundleIdentifier</key><string>com.fatoncn.nanoparrot</string>
    <key>CFBundleExecutable</key><string>NanoParrot</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${base_version}</string>
    <key>CFBundleVersion</key><string>${base_version}</string>${display_version_entry}
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

plutil -lint "$app/Contents/Info.plist" >/dev/null
codesign --force --deep -s - "$app"
codesign --verify --deep --strict "$app"
echo "Built $app (v${version})"

if $universal; then
    zip_name="NanoParrot-v${version}-macos-universal.zip"
    rm -f "dist/${zip_name}" "dist/${zip_name}.sha256"
    ditto -c -k --sequesterRsrc --keepParent "$app" "dist/${zip_name}"
    (cd dist && shasum -a 256 "$zip_name" > "${zip_name}.sha256")
    echo "Packaged dist/${zip_name} and dist/${zip_name}.sha256"
fi
