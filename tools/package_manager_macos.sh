#!/bin/bash
set -euo pipefail
repository="$(cd "$(dirname "$0")/.." && pwd)"
app_title='达芬奇插件管理'
output="${1:-$repository/dist/达芬奇插件管理.dmg}"
build="$(mktemp -d)"
trap 'rm -rf -- "$build"' EXIT
volume="$build/volume"
app="$volume/$app_title.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources/dist" "$(dirname "$output")"
cp "$repository/manager/Info.plist" "$app/Contents/"
cp "$repository/dist/plugin-index.json" "$app/Contents/Resources/dist/"
for name in DaFenQi-macOS.zip smart-beat-macos.zip srt-to-plain-text.zip srt-subtitle-style-presets.zip subtitle-search-macos.zip custom-effects-macos.zip; do
    cp "$repository/dist/$name" "$app/Contents/Resources/dist/"
done
/usr/bin/swiftc -target arm64-apple-macos13.0 -swift-version 5 -O -module-cache-path "$build/module-cache" \
    "$repository/manager/PluginStore.swift" "$repository/manager/SelfUpdate.swift" \
    "$repository/manager/Manager.swift" -o "$app/Contents/MacOS/dafenqi-manager"
/usr/bin/swiftc -target arm64-apple-macos13.0 -swift-version 5 -O -module-cache-path "$build/module-cache" \
    "$repository/manager/PluginStore.swift" "$repository/manager/SelfUpdate.swift" \
    "$repository/manager/SelfUpdateInstaller.swift" -o "$app/Contents/Helpers/install-manager-update"
/usr/bin/swiftc -module-cache-path "$build/module-cache" "$repository/manager/Icon.swift" -o "$build/make-icon"
"$build/make-icon" "$build/AppIcon.png"
iconset="$build/AppIcon.iconset"
mkdir -p "$iconset"
for size in 16 32 128 256 512; do
    /usr/bin/sips -z "$size" "$size" "$build/AppIcon.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    /usr/bin/sips -z "$((size * 2))" "$((size * 2))" "$build/AppIcon.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
/usr/bin/codesign --force --sign - "$app/Contents/Helpers/install-manager-update"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict "$app"
ln -s /Applications "$volume/Applications"
# Use the generated layout so Finder's defaults on the build Mac cannot affect the DMG.
cp "$repository/manager/FinderLayout.dsstore" "$volume/.DS_Store"
/usr/bin/hdiutil create -ov -format UDZO -volname "$app_title" -srcfolder "$volume" "$output"
/usr/bin/python3 - "$app/Contents/Info.plist" "$output" <<'PY'
import hashlib
import json
from pathlib import Path
import plistlib
import sys

info, package = map(Path, sys.argv[1:])
metadata = plistlib.loads(info.read_bytes())
release = {
    "schema": 1,
    "version": metadata["CFBundleShortVersionString"],
    "build": int(metadata["CFBundleVersion"]),
    "sha256": hashlib.sha256(package.read_bytes()).hexdigest(),
}
package.with_name("manager-index.json").write_text(json.dumps(release, indent=2) + "\n", encoding="utf-8")
PY
/usr/bin/python3 "$repository/tools/build_update_catalog.py" "$(dirname "$output")/manager-index.json" \
    "$repository/dist/plugin-index.json"
