#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d "${TMPDIR:-/tmp}/tandem-flows.XXXXXXXX")
echo "Test artifacts: $d"
mkdir -p "$d"/{home,fixture,xdg}
cp Assets/OpenAI-Blossom.svg "$d/"
# Keep the actual wire types, but replace the transport with the existing
# send-path double. The hidden Desk cannot start or send to a real CLI.
sed '/^@MainActor final class RPC/,$d' Sources/RPC.swift > "$d/Wire.swift"
sed '/^@main struct SendPathTest/,$d' Tests/SendPathTest.swift > "$d/Double.swift"
swiftc -whole-module-optimization -swift-version 6 \
  "${VIEW_SOURCES[@]}" "${MAC_CHAT_SOURCES[@]}" "$d/Wire.swift" "$d/Double.swift" \
  Tests/{TaskFlowTest,TaskCenterChecks,AgentTreeChecks,SearchPreviewChecks,ReviewCommentChecks}.swift \
  Tests/{ContextRecordChecks,ContextExactChecks,ContextActionChecks,ContextPanelChecks,WidgetChecks}.swift -o "$d/test"
HOME="$d/home" CFFIXED_USER_HOME="$d/home" CODEX_HOME="$d/fixture" XDG_CONFIG_HOME="$d/xdg" NSUnbufferedIO=YES "$d/test" "$d"
