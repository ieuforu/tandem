#!/bin/bash
set -eu
cd "$(dirname "$0")"
source Dev/sources.sh
source Dev/rust.sh
if [[ ${1:-} == --check ]]; then
  temp=$(mktemp -d)
  cp -R Sources Dev Assets dev.sh "$temp/"
  cd "$temp"
fi
mkdir -p .live
run=$(mktemp -d "$PWD/.live/run.XXXXXX")
# An update swaps Contents in place. Keep the outgoing build outside an
# .app so Launch Services cannot use it to open a completion notification.
app="$run/payload"
if [[ ${1:-} == --stage || ${1:-} == --check ]]; then app="$run/Tandem.app"; fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Assets/Tandem.icns Assets/OpenAI-Blossom.svg "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Tandem</string>
<key>CFBundleIconFile</key><string>Tandem.icns</string>
<key>CFBundleName</key><string>Tandem</string>
<key>CFBundleIdentifier</key><string>local.tandem.viewer</string>
<key>CFBundleShortVersionString</key><string>0.16.0</string>
<key>CFBundleVersion</key><string>23</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleDocumentTypes</key><array><dict>
<key>CFBundleTypeName</key><string>Folder</string>
<key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSHandlerRank</key><string>Alternate</string>
<key>LSItemContentTypes</key><array><string>public.folder</string></array>
</dict></array>
</dict></plist>
PLIST
if [[ "$app" == *.app ]]; then
  plutil -replace CFBundleIdentifier -string local.tandem.preview "$app/Contents/Info.plist"
  plutil -remove CFBundleDocumentTypes "$app/Contents/Info.plist"
fi
echo "$run"
if [[ ${#WIRE_LINK[@]} -gt 0 ]]; then
  # UI reloads already search -I "$run". Keep matching headers with this core.
  cp -R "$wire_root/include" "$run/CTandemWire"
fi
swiftc -swift-version 6 -enable-testing -emit-library -emit-module -module-name TandemCore \
  -emit-module-path "$run/TandemCore.swiftmodule" ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} \
  "${CORE_SOURCES[@]}" Sources/CodexWire.swift \
  ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$run/libTandemCore.dylib"
touch "$run/workspace-suspension" "$run/workspace-commands" "$run/bookmarks" "$run/scoped-search" "$run/fence-boundary" "$run/activity" "$run/paged" "$run/usage" "$run/runtime" "$run/stream" "$run/pipeline" "$run/prepend" "$run/transcript" "$run/command-output" "$run/source-text"
touch "$run/chat-find" "$run/navigation" "$run/reply-batches" "$run/tool-replies" "$run/reply-revisions" "$run/inspector-menu"
touch "$run/history-window" "$run/earlier-output" "$run/live-insert" "$run/prompt-receipt" "$run/active-page" "$run/tool-page" "$run/tail-page"
touch "$run/supplement" "$run/supplement-images" "$run/session-writer"
touch "$run/workspace-recovery" "$run/native-draft-comparison"
touch "$run/shared-arrival" "$run/launch-notification"
touch "$run/reading-line"
touch "$run/finder-folders" "$run/project-tabs" "$run/image-import-notice"
touch "$run/project-check" "$run/image-import-queue"
touch "$run/suggestions" "$run/questions" "$run/collaboration" "$run/numbered-tabs" "$run/cli-discovery"
touch "$run/numbered-sidebar"
touch "$run/external-tools" "$run/question-progress" "$run/web-search" "$run/turn-diff" "$run/turn-plan" "$run/history-restore"
touch "$run/review" "$run/included-ids" "$run/reply-time"
touch "$run/project-message-queue" "$run/file-edits" "$run/fast-mode" "$run/activity-metadata"
touch "$run/account-month" "$run/system-settings" "$run/reading-style" "$run/shared-codex" "$run/shared-cwd" "$run/frosted-glass" "$run/sidebar-style" "$run/context-compaction" "$run/context-details"
touch "$run/shared-frame-clock"
bash Dev/ui.sh "$run" 1
{
  printf 'let liveBuildPath = #filePath.dropLast("Build.swift".count).description\n'
  printf 'let liveViewInputs = [\n'
  printf '  "%s",\n' "${VIEW_SOURCES[@]}" Dev/Factory.swift Assets/OpenAI-Blossom.svg
  printf ']\n'
} > "$run/Build.swift"
swiftc -swift-version 6 -DLIVE -parse-as-library "$run/Build.swift"  -I "$run" -L "$run" -lTandemCore "$PWD/Sources/Tandem.swift" "$PWD/Sources/Glass.swift" "$PWD/Sources/Settings.swift" "$PWD/Sources/ContextCompaction.swift" "$PWD/Sources/Typography.swift" "$PWD/Sources/DisplaySampling.swift" "$PWD/Sources/Updates.swift" "$PWD/Dev/LiveSources.swift" "$PWD/Dev/Live.swift" -o "$app/Contents/MacOS/Tandem"
codesign --force --sign - "$app"
if [[ ${1:-} == --check ]]; then
  exec "$app/Contents/MacOS/Tandem" "$@"
fi
codesign --verify --strict "$app"
if [[ ${1:-} == --stage ]]; then exit 0; fi
swift Dev/Install.swift "$app" "${1:-}"
