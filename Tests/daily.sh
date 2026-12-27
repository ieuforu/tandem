#!/bin/bash
# Focused Mac regression with synthetic chats and isolated usage logs.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ $(uname -s) != Darwin ]]; then
  echo "需要在 macOS 上运行原生窗口测试。Linux 可用 bash Dev/quick.sh 检查共享逻辑。" >&2
  exit 2
fi

run=$(mktemp -d "${TMPDIR:-/tmp}/tandem-daily.XXXXXXXX")
export TMPDIR="$run/"
export CODEX_HOME="$run/fixture"
mkdir -p "$CODEX_HOME"
# Keep this local run independent of Cargo and the user's CLI installation.
export TANDEM_RUST="${TANDEM_RUST:-0}"
export TANDEM_CI_SUITE=functional
for suite in pipe project-reader preview send-path usage frame-clock scroll; do
  echo "== Tests/$suite.sh =="
  bash "Tests/$suite.sh" || {
    status=$?
    echo "检查失败，临时文件保留在 $run" >&2
    exit "$status"
  }
done
rm -rf "$run"
echo "日用回归通过。合成会话的界面截图保存在 build/previews。"
