#!/bin/bash
# Build the standalone test application without the user's installed Tandem.
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
case "${1:-}" in ""|--self-test) ;; *) echo "Usage: bash Tests/display-check.sh [--self-test]" >&2; exit 2 ;; esac
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
app="build/Tandem Display Check.app"
bin="$app/Contents/MacOS/DisplayCheck"
arch="$(uname -m)"
archive="build/DisplayCheck-$arch.zip"
mkdir -p "$d/home/.codex" "$app/Contents/MacOS" "$app/Contents/Resources"
# Reuse wire types only. The process-backed RPC is never compiled into this tool.
sed '/^@MainActor final class RPC/,$d' Sources/RPC.swift > "$d/Wire.swift"
swiftc -O -whole-module-optimization -swift-version 6 -target "$arch-apple-macos14.0" \
  "${VIEW_SOURCES[@]}" "${MAC_CHAT_SOURCES[@]}" Sources/DisplaySampling.swift \
  "$d/Wire.swift" Tests/DisplayCheck.swift -o "$bin"
cp Assets/Tandem.icns "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>DisplayCheck</string>
<key>CFBundleIconFile</key><string>Tandem.icns</string>
<key>CFBundleName</key><string>Tandem Display Check</string>
<key>CFBundleDisplayName</key><string>Tandem Display Check</string>
<key>CFBundleIdentifier</key><string>local.tandem.displaycheck</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>0.16.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
if [[ ${1:-} == --self-test ]]; then
  swiftc -swift-version 6 -target "$arch-apple-macos14.0" -whole-module-optimization \
    Sources/DisplaySampling.swift Tests/DisplaySamplingTest.swift -o "$d/sampling"
  HOME="$d/home" CFFIXED_USER_HOME="$d/home" CODEX_HOME="$d/home/.codex" "$d/sampling"
  HOME="$d/home" CFFIXED_USER_HOME="$d/home" CODEX_HOME="$d/home/.codex" "$bin" --self-test
fi
ditto -c -k --keepParent "$app" "$d/DisplayCheck.zip"
ditto -x -k "$d/DisplayCheck.zip" "$d/unpacked"
unpacked="$d/unpacked/Tandem Display Check.app"
test -x "$unpacked/Contents/MacOS/DisplayCheck"
codesign --verify --strict "$unpacked"
mv "$d/DisplayCheck.zip" "$archive"
shasum -a 256 "$archive"
