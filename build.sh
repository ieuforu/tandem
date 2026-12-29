#!/bin/bash
set -eu
cd "$(dirname "$0")"
if [[ $# == 0 ]]; then exec ./dev.sh; fi
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
source Dev/rust.sh
out="${1:-build}/Tandem.app"
mkdir -p "$out/Contents/MacOS" "$out/Contents/Resources"
cp Assets/Tandem.icns Assets/OpenAI-Blossom.svg "$out/Contents/Resources/"
swiftc -target "$(uname -m)-apple-macos${MACOSX_DEPLOYMENT_TARGET}" -swift-version 6 -parse-as-library -O ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} \
  Sources/*.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$out/Contents/MacOS/Tandem"
cat > "$out/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Tandem</string>
<key>CFBundleIconFile</key><string>Tandem.icns</string>
<key>CFBundleName</key><string>Tandem</string>
<key>CFBundleIdentifier</key><string>local.tandem.viewer</string>
<key>CFBundleVersion</key><string>21</string>
<key>CFBundleShortVersionString</key><string>0.16.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleDocumentTypes</key><array><dict>
<key>CFBundleTypeName</key><string>Folder</string>
<key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSHandlerRank</key><string>Alternate</string>
<key>LSItemContentTypes</key><array><string>public.folder</string></array>
</dict></array>
</dict></plist>
PLIST
plutil -insert LSMinimumSystemVersion -string "$MACOSX_DEPLOYMENT_TARGET" "$out/Contents/Info.plist"
codesign --force --sign - "$out"
