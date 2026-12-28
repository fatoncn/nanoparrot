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
codesign --force --deep --options runtime -s - "$app"

check_codesign_runtime() {
    local target="$1"
    local arch="${2:-}"
    local info entitlements
    if [[ -n "$arch" ]]; then
        info="$(codesign -dv --arch="$arch" "$target" 2>&1)"
        entitlements="$(codesign -d --entitlements :- --arch="$arch" "$target" 2>&1 || true)"
    else
        info="$(codesign -dv "$target" 2>&1)"
        entitlements="$(codesign -d --entitlements :- "$target" 2>&1 || true)"
    fi
    if ! printf '%s\n' "$info" | grep -Eq 'flags=.*runtime'; then
        echo "Missing hardened runtime flag on ${target} (${arch:-default})" >&2
        printf '%s\n' "$info" >&2
        exit 1
    fi
    if printf '%s\n' "$entitlements" | grep -q 'get-task-allow'; then
        echo "Unexpected get-task-allow entitlement on ${target} (${arch:-default})" >&2
        exit 1
    fi
}

if $universal; then
    codesign --verify --deep --strict --all-architectures "$app"
    check_codesign_runtime "$app" arm64
    check_codesign_runtime "$app" x86_64
else
    codesign --verify --deep --strict "$app"
    check_codesign_runtime "$app"
fi

echo "Built $app (v${version})"

if $universal; then
    zip_name="NanoParrot-v${version}-macos-universal.zip"
    pkg_name="NanoParrot-v${version}-macos-universal.pkg"
    rm -f "dist/${zip_name}" "dist/${zip_name}.sha256" "dist/${pkg_name}"

    ditto -c -k --sequesterRsrc --keepParent "$app" "dist/${zip_name}"
    (cd dist && shasum -a 256 "$zip_name" > "${zip_name}.sha256")

    pkg_work="$(mktemp -d)"
    trap 'rm -rf "${pkg_work:-}"' EXIT

    mkdir -p "$pkg_work/root" "$pkg_work/scripts"
    ditto "$app" "$pkg_work/root/NanoParrot.app"

    pkgbuild --analyze --root "$pkg_work/root" "$pkg_work/components.plist" >/dev/null
    plutil -replace 0.BundleIsRelocatable -bool NO "$pkg_work/components.plist"
    plutil -replace 0.BundleHasStrictIdentifier -bool YES "$pkg_work/components.plist"
    plutil -replace 0.BundleIsVersionChecked -bool YES "$pkg_work/components.plist"
    plutil -replace 0.BundleOverwriteAction -string upgrade "$pkg_work/components.plist"

    cat > "$pkg_work/scripts/preinstall" <<'PREINSTALL'
#!/bin/sh
set -u
APP_EXEC="/Applications/NanoParrot.app/Contents/MacOS/NanoParrot"
log() { echo "NanoParrot preinstall: $*"; }
[ "${3:-/}" = "/" ] || { log "not the running system, skip"; exit 0; }
user=$(/usr/bin/stat -f '%Su' /dev/console 2>/dev/null) || user=
case "$user" in ''|root|loginwindow|_*) log "no desktop user"; exit 0 ;; esac
uid=$(/usr/bin/id -u "$user" 2>/dev/null) || uid=
case "$uid" in ''|*[!0-9]*) log "no uid"; exit 0 ;; esac
[ "$uid" -ge 500 ] || { log "system account"; exit 0; }
pids=""
for p in $(/usr/bin/pgrep -x -u "$uid" NanoParrot 2>/dev/null); do
  if [ "$(/bin/ps -ww -o comm= -p "$p" 2>/dev/null)" = "$APP_EXEC" ]; then
    /bin/kill -TERM "$p" 2>/dev/null || true
    pids="$pids $p"
  fi
done
if [ -n "$pids" ]; then
  i=0
  while [ "$i" -lt 50 ]; do
    alive=0
    for p in $pids; do
      if /bin/kill -0 "$p" 2>/dev/null; then
        alive=1
        break
      fi
    done
    [ "$alive" -eq 0 ] && break
    /bin/sleep 0.1
    i=$((i + 1))
  done
fi
exit 0
PREINSTALL

    cat > "$pkg_work/scripts/postinstall" <<'POSTINSTALL'
#!/bin/sh
set -u
APP="/Applications/NanoParrot.app"
APP_EXEC="/Applications/NanoParrot.app/Contents/MacOS/NanoParrot"
log() { echo "NanoParrot postinstall: $*"; }
[ "${3:-/}" = "/" ] || { log "not the running system, skip"; exit 0; }
user=$(/usr/bin/stat -f '%Su' /dev/console 2>/dev/null) || user=
case "$user" in ''|root|loginwindow|_*) log "no desktop user"; exit 0 ;; esac
uid=$(/usr/bin/id -u "$user" 2>/dev/null) || uid=
case "$uid" in ''|*[!0-9]*) log "no uid"; exit 0 ;; esac
[ "$uid" -ge 500 ] || { log "system account"; exit 0; }
home=$(/usr/bin/dscl -plist /Search -read "/Users/$user" NFSHomeDirectory 2>/dev/null |
  /usr/bin/plutil -extract 'dsAttrTypeStandard:NFSHomeDirectory.0' raw -o - - 2>/dev/null) || home=
case "$home" in /*) ;; *) log "no home"; exit 0 ;; esac
[ -d "$home" ] && [ "$(/usr/bin/stat -f '%u' "$home" 2>/dev/null)" = "$uid" ] || { log "home missing or not owned by user"; exit 0; }
/usr/sbin/chown -R "$uid" "$APP" || log "chown failed"
for p in $(/usr/bin/pgrep -x -u "$uid" NanoParrot 2>/dev/null); do
  if [ "$(/bin/ps -ww -o comm= -p "$p" 2>/dev/null)" = "$APP_EXEC" ]; then
    log "previous instance (pid $p) still running, skipping background reopen"
    exit 0
  fi
done
/bin/launchctl asuser "$uid" /usr/bin/sudo -u "$user" -H /usr/bin/open -g "$APP" || log "open failed"
exit 0
POSTINSTALL

    chmod 0755 "$pkg_work/scripts/preinstall" "$pkg_work/scripts/postinstall"

    pkgbuild \
        --root "$pkg_work/root" \
        --component-plist "$pkg_work/components.plist" \
        --scripts "$pkg_work/scripts" \
        --identifier "com.fatoncn.nanoparrot" \
        --version "${base_version}" \
        --install-location "/Applications" \
        "$pkg_work/component-raw.pkg" >/dev/null

    if pkgutil --payload-files "$pkg_work/component-raw.pkg" | grep -q '/\._'; then
        pkgutil --expand "$pkg_work/component-raw.pkg" "$pkg_work/expanded"
        lsbom "$pkg_work/expanded/Bom" | grep -v '/\._' > "$pkg_work/bom-list.txt"
        mkbom -i "$pkg_work/bom-list.txt" "$pkg_work/expanded/Bom.new"
        mv "$pkg_work/expanded/Bom.new" "$pkg_work/expanded/Bom"

        (cd "$pkg_work/root" && find . ! -name '._*' | LC_ALL=C sort | cpio -o --format odc --owner 0:0 2>/dev/null | gzip -c) > "$pkg_work/expanded/Payload"

        file_count="$(wc -l < "$pkg_work/bom-list.txt" | tr -d ' ')"
        /usr/bin/perl -0777 -i -pe "s/numberOfFiles=\"\\d+\"/numberOfFiles=\"${file_count}\"/g" "$pkg_work/expanded/PackageInfo"

        pkgutil --flatten "$pkg_work/expanded" "$pkg_work/component.pkg"
    else
        cp "$pkg_work/component-raw.pkg" "$pkg_work/component.pkg"
    fi

    cat > "$pkg_work/distribution.xml" <<DISTXML
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>NanoParrot v${version}</title>
    <options customize="never" require-scripts="false" rootVolumeOnly="true" hostArchitectures="arm64,x86_64"/>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <volume-check>
        <allowed-os-versions>
            <os-version min="14.0"/>
        </allowed-os-versions>
    </volume-check>
    <choices-outline>
        <line choice="default">
            <line choice="com.fatoncn.nanoparrot"/>
        </line>
    </choices-outline>
    <choice id="default"/>
    <choice id="com.fatoncn.nanoparrot" visible="false">
        <pkg-ref id="com.fatoncn.nanoparrot"/>
    </choice>
    <pkg-ref id="com.fatoncn.nanoparrot" version="${base_version}" onConclusion="none">component.pkg</pkg-ref>
</installer-gui-script>
DISTXML

    productbuild \
        --distribution "$pkg_work/distribution.xml" \
        --package-path "$pkg_work" \
        "dist/${pkg_name}" >/dev/null

    if pkgutil --payload-files "dist/${pkg_name}" | grep -q '/\._'; then
        echo "Unexpected AppleDouble (._*) entries found in dist/${pkg_name}" >&2
        pkgutil --payload-files "dist/${pkg_name}" | grep '/\._' >&2
        exit 1
    fi

    pkgutil --expand-full "dist/${pkg_name}" "$pkg_work/verify-pkg"
    expanded_app="$pkg_work/verify-pkg/component.pkg/Payload/NanoParrot.app"
    codesign --verify --deep --strict --all-architectures "$expanded_app"
    check_codesign_runtime "$expanded_app" arm64
    check_codesign_runtime "$expanded_app" x86_64

    echo "Packaged dist/${zip_name}, dist/${zip_name}.sha256, and dist/${pkg_name}"
fi
