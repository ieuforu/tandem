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
status=0
"$d/test" "$d/shots" -Tandem.showCodeNumbers YES \
  -Tandem.recents.visibility 0 -Tandem.recents.width 290 || status=$?
mkdir -p build/previews
cp "$d/shots/"{home,chat,dark,compact,questions,plan,turn-diff,code,reading,search,find,math,math-dark,settings,appearance,performance,preferences-reading,updates,photos}.png build/previews/
for name in frosted frosted-dark; do
  if [[ -f "$d/shots/$name.png" ]]; then cp "$d/shots/$name.png" build/previews/; fi
done
exit "$status"
