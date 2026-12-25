#!/bin/bash
set -eu
cd "$(dirname "$0")"
if [[ $# == 0 ]]; then exec ./dev.sh; fi
source Dev/rust.sh
out="${1:-build}/Tandem.app"
mkdir -p "$out/Contents/MacOS"
swiftc -swift-version 6 -parse-as-library -O ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} \
  Sources/*.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$out/Contents/MacOS/Tandem"
cat > "$out/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Tandem</string>
<key>CFBundleName</key><string>Tandem</string>
<key>CFBundleIdentifier</key><string>local.tandem.viewer</string>
<key>CFBundleVersion</key><string>17</string>
<key>CFBundleShortVersionString</key><string>0.13.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
codesign --force --sign - "$out"
