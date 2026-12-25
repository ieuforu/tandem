#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
d=$(mktemp -d)
echo "Test artifacts: $d"
swiftc -swift-version 6 Sources/{Features,Chat,Bridge,RPC,Attachment,Composer,Desk,Model,Panels,ReplyMarkdown,Transcript,Workspace,Sessions,Selection,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift Tests/SessionTests.swift -o "$d/test"
"$d/test" "$d"
