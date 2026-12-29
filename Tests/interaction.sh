#!/bin/bash
# A fresh process and HOME for every run. Never target a running app in Instruments.
set -euo pipefail
cd "$(dirname "$0")/.."
source Dev/sources.sh
d=$(mktemp -d "${TMPDIR:-/tmp}/tandem-interaction.XXXXXXXX")
echo "Test artifacts: $d"
mkdir -p "$d"/{home,xdg,codex,tmp}
cp Assets/OpenAI-Blossom.svg "$d/"
sources=("${VIEW_SOURCES[@]}" "${CORE_SOURCES[@]}" Tests/InteractionReplay.swift)
for i in "${!sources[@]}"; do sources[$i]="$PWD/${sources[$i]}"; done
cd "$d"
swiftc -swift-version 6 -whole-module-optimization -g -O -D STREAM_TEST "${sources[@]}" -o "$d/replay"
vars=("HOME=$d/home" "CFFIXED_USER_HOME=$d/home" "CODEX_HOME=$d/codex" "XDG_CONFIG_HOME=$d/xdg" "TMPDIR=$d/tmp")
if [[ ${1:-} == --profile ]]; then
  shift
  flags=()
  for var in "${vars[@]}"; do flags+=(--env "$var"); done
  xcrun xctrace record --no-prompt --template 'Time Profiler' --time-limit 60s --target-stdout - \
    --output "$d/replay.trace" "${flags[@]}" --launch -- "$d/replay" "$d" "$@" | tee "$d/run.log"
  # xctrace itself can succeed after timing out or recording a crashed target.
  grep -q '^PASS 8 chats,' "$d/run.log"
else
  env -i PATH=/usr/bin:/bin "${vars[@]}" "$d/replay" "$d" "$@"
fi
