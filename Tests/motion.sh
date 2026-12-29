#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
echo "Test artifacts: $d"
export CODEX_HOME="$d/fixture"
mkdir -p "$CODEX_HOME"
source Dev/rust.sh
swiftc -O -whole-module-optimization -swift-version 6 -D SCROLL_TEST \
  ${WIRE_FLAGS[@]+"${WIRE_FLAGS[@]}"} \
  Sources/{Features,Chat,Bridge,RPC,CodexWire,Attachment,Composer,Glass,ContextCompaction,Desk,Model,Panels,ReplyMarkdown,Formula,Transcript,Workspace,Sessions,HistorySearch,Selection,Typography,ActivityRows,TimelinePolicy,Timeline,Usage,Runtime,Streaming,Activity}.swift \
  Tests/{MotionTest,ScrollProbe}.swift ${WIRE_LINK[@]+"${WIRE_LINK[@]}"} -o "$d/test"
if [[ "${TANDEM_LIVE_MOTION:-0}" == 1 ]]; then
  echo "Live display-link sampling requested. Keep the test windows visible on an awake screen."
fi
if [[ ${1:-} == --ca-study ]]; then
  # Independent processes share the same runner's font and shader caches.
  # The first case varies across fresh runners. Keep every cold sample.
  case "${2:-}" in
    visible)
      TANDEM_LIVE_MOTION=1 "$d/test" "$d" --burst --split --flush --sample &
      replay=$!
      # Sample only our isolated replay. Do not profile the app or the desktop.
      /usr/bin/sample "$replay" 5 2 -file "$d/return.sample" &
      sampler=$!
      status=0
      wait "$replay" || status=$?
      if wait "$sampler" && grep -q "Thread_" "$d/return.sample"; then
        mkdir -p build
        cp "$d/return.sample" build/
        for shot in after-jump text-layer; do
          if [[ -f "$d/$shot.png" ]]; then cp "$d/$shot.png" build/; fi
        done
      else
        echo "No stacks obtained by sample" >&2
      fi
      if (( status )); then exit "$status"; fi
      ;;
    plain)
      status=0
      TANDEM_LIVE_MOTION=0 "$d/test" "$d" --burst --split --flush --no-emoji || status=$?
      TANDEM_LIVE_MOTION=0 "$d/test" "$d" --wheel
      if (( status )); then exit "$status"; fi
      ;;
    natural)  TANDEM_LIVE_MOTION=1 "$d/test" "$d" --burst --split ;;
    *) echo "Choose visible, plain or natural" >&2; exit 2 ;;
  esac
  TANDEM_LIVE_MOTION=0 "$d/test" "$d" --burst --split --flush
  TANDEM_LIVE_MOTION=1 "$d/test" "$d" --burst --split --flush
  TANDEM_LIVE_MOTION=1 "$d/test" "$d" --burst --split --jump
  exit 0
fi
if [[ ${1:-} == --returns ]]; then
  # Compile once. Vary the queue probe phase across independent processes.
  for phase in 2 5 8; do
    export TANDEM_PROBE_PHASE_MS="$phase"
    echo "Return via scroll, probe phase $phase ms"
    "$d/test" "$d" --burst --split --flush
    echo "Return via button, probe phase $phase ms"
    "$d/test" "$d" --burst --jump --split --flush
  done
  "$d/test" "$d" --wheel
  exit 0
fi
if (( $# )); then
  exec "$d/test" "$d" "$@"
fi
"$d/test" "$d"
"$d/test" "$d" --idle
"$d/test" "$d" --burst
"$d/test" "$d" --burst --jump --capture
"$d/test" "$d" --burst --jump --flush
"$d/test" "$d" --burst --jump --resize --split --flush
"$d/test" "$d" --burst --fling
"$d/test" "$d" --idle --fling --climb
"$d/test" "$d" --burst --fling --climb
"$d/test" "$d" --burst --fling --climb --audit
"$d/test" "$d" --wheel | tee "$d/wheel.log"
