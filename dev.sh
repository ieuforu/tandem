#!/bin/bash
set -eu
cd "$(dirname "$0")"
if [[ ${1:-} == --check ]]; then
  temp=$(mktemp -d)
  cp -R Sources Dev dev.sh "$temp/"
  cd "$temp"
fi
mkdir -p .live
run=$(mktemp -d "$PWD/.live/run.XXXXXX")
app="$run/Tandem.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Tandem</string>
<key>CFBundleName</key><string>Tandem</string>
<key>CFBundleIdentifier</key><string>local.tandem.viewer</string>
<key>CFBundleShortVersionString</key><string>0.13.0</string>
<key>CFBundleVersion</key><string>17</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
echo "$run"
swiftc -swift-version 6 -enable-testing -emit-library -emit-module -module-name TandemCore -emit-module-path "$run/TandemCore.swiftmodule" Sources/{Model,Features,Chat,Attachment,Bridge,RPC,Usage,Runtime,Streaming,Activity}.swift -o "$run/libTandemCore.dylib"
touch "$run/activity" "$run/paged" "$run/usage" "$run/runtime" "$run/stream" "$run/pipeline"
bash Dev/ui.sh "$run" 1
printf 'let liveBuildPath = #filePath.dropLast("Build.swift".count).description\n' > "$run/Build.swift"
swiftc -swift-version 6 -DLIVE -parse-as-library "$run/Build.swift"  -I "$run" -L "$run" -lTandemCore "$PWD/Sources/Tandem.swift" "$PWD/Dev/Live.swift" -o "$app/Contents/MacOS/Tandem"
codesign --force --sign - "$app"
if [[ ${1:-} == --check ]]; then
  exec "$app/Contents/MacOS/Tandem" "$@"
fi
codesign --verify --strict "$app"
if [[ ${1:-} == --stage ]]; then exit 0; fi
swift Dev/Install.swift "$app" "${1:-}"
