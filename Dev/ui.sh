#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
flags=(-DLIVE)
if [[ ! -f "$1/bookmarks" ]]; then flags+=(-DLEGACY_BOOKMARKS); fi
if [[ ! -f "$1/scoped-search" ]]; then flags+=(-DLEGACY_SEARCH); fi
if [[ ! -f "$1/command-output" ]]; then flags+=(-DLEGACY_COMMAND_OUTPUT); fi
if [[ ! -f "$1/transcript" ]]; then flags+=(-DLEGACY_TRANSCRIPT); fi
if [[ ! -f "$1/prepend" ]]; then flags+=(-DLEGACY_PREPEND); fi
if [[ ! -f "$1/pipeline" ]]; then flags+=(-DLEGACY_FRAME -DLEGACY_TOOLS); fi
if [[ ! -f "$1/stream" ]]; then flags+=(-DLEGACY_STREAM Sources/Streaming.swift); fi
if [[ -f "$1/stream" && ! -f "$1/fence-boundary" ]]; then flags+=(-DLEGACY_FENCE_BOUNDARY); fi
if [[ ! -f "$1/activity" ]]; then flags+=(-DLEGACY_ACTIVITY Sources/Activity.swift); fi
if [[ ! -f "$1/runtime" ]]; then flags+=(-DLEGACY_RUNTIME); fi
if [[ ! -f "$1/usage" ]]; then flags+=(-DLEGACY_USAGE); fi
if [[ ! -f "$1/paged" ]]; then flags+=(-DLEGACY_CORE); fi
swiftc -swift-version 6 "${flags[@]}" -emit-library -module-name "UI$2" -I "$1" -L "$1" -lTandemCore Sources/{Desk,Sessions,HistorySearch,ReplyMarkdown,Formula,Transcript,Composer,Panels,Workspace,Selection,ActivityRows,TimelinePolicy,Timeline}.swift Dev/Factory.swift -o "$1/UI$2.dylib"
