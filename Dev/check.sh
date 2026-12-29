#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
developer="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
compiler="$developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swiftc"
sdk="$developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
export TMPDIR="$PWD/.live/check/tmp/"
export CLANG_MODULE_CACHE_PATH="$PWD/.live/check/modules"
mkdir -p "$TMPDIR" "$CLANG_MODULE_CACHE_PATH"
flags=(-swift-version 6 -sdk "$sdk" -module-cache-path "$CLANG_MODULE_CACHE_PATH")
for script in build.sh dev.sh Dev/*.sh Tests/*.sh; do bash -n "$script"; done
source Dev/rust.sh
flags+=(${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"})
"$compiler" "${flags[@]}" -parse Sources/*.swift
"$compiler" "${flags[@]}" -D LIVE -parse Sources/*.swift Dev/{Factory,LiveSources,Live}.swift
for test in Tests/*.swift; do "$compiler" "${flags[@]}" -parse "$test"; done
echo "脚本及 Swift 语法检查通过"
"$compiler" "${flags[@]}" -typecheck Sources/{Model,Features,Chat,Attachment,Bridge,RPC,CodexWire,Usage,Runtime,Streaming,Activity}.swift
echo "核心模块类型检查通过。未运行界面测试或发送模型请求。"
ios="$developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"
if [[ -d "$ios" ]]; then
  "$compiler" -swift-version 6 -target arm64-apple-ios17.0 -sdk "$ios" -module-cache-path "$CLANG_MODULE_CACHE_PATH" \
    ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} -typecheck Sources/{CodexWire,Streaming,TimelinePolicy,ReplyMarkdown,Formula,HistorySearch}.swift
  echo "共享 Swift 源码通过 iOS SDK 类型检查。"
else
  echo "未安装 iOS SDK，跳过共享代码的 iOS 类型检查。"
fi
