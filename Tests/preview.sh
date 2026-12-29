#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME" "$d/shots"
swiftc -D WINDOW_TEST -whole-module-optimization -swift-version 6 \
  Sources/{DisplaySampling,Settings,ContextCompaction,Updates,Features,Chat,Bridge,RPC,Attachment,Composer,Glass,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,Typography,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift \
  Sources/Tandem.swift Tests/{PreviewTest,WindowTest}.swift -o "$d/test"
if [[ ${1:-} == --shortcuts ]]; then
  "$d/test" "$d/shots" --shortcuts -Tandem.recents.width 290
  mkdir -p build/previews
  cp "$d/shots/"{shortcuts,shortcuts-off,shortcuts-floating}.png build/previews/
  exit 0
fi
if [[ ${1:-} == --composer ]]; then
  "$d/test" "$d/shots" --composer -Tandem.recents.visibility 0 -Tandem.recents.width 216
  mkdir -p build/previews
  cp "$d/shots/long-draft.png" build/previews/
  exit 0
fi
if [[ ${1:-} == --projects ]]; then
  "$d/test" "$d/shots" --projects -Tandem.recents.visibility 0 -Tandem.recents.width 216
  mkdir -p build/previews
  cp "$d/shots/project-order.png" build/previews/
  exit 0
fi
if [[ ${1:-} == --catch-up ]]; then
  mkdir -p build/previews
  "$d/test" "$d/shots" --catch-up -Tandem.recents.visibility 0 -Tandem.recents.width 290
  cp "$d/shots/"{requests,recap}.png build/previews/
  exit 0
fi
if [[ ${1:-} == --sidebar ]]; then
  "$d/test" "$d/shots" --sidebar -Tandem.recents.visibility 0 -Tandem.recents.width 216
  exit 0
fi
status=0
"$d/test" "$d/shots" -Tandem.showCodeNumbers YES -Tandem.recents.width 290 || status=$?
mkdir -p build/previews
cp "$d/shots/"{home,chat,dark,compact,questions,plan,turn-diff,code,reading,search,find,math,math-dark,settings,appearance,performance,preferences-reading,updates,photos}.png build/previews/
for name in frosted frosted-dark floating floating-frosted; do
  if [[ -f "$d/shots/$name.png" ]]; then cp "$d/shots/$name.png" build/previews/; fi
done
exit "$status"
