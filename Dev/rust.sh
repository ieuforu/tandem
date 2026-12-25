#!/bin/bash
# Source from build and test scripts. macOS Bash 3.2 needs the + expansion
# at call sites to pass empty arrays safely with set -u.
WIRE_FLAGS=()
WIRE_LINK=()

case "${TANDEM_RUST:-auto}" in
  0) ;;
  1|auto)
    if command -v cargo >/dev/null 2>&1; then
      wire_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/RustCore"
      cargo build --locked --release --manifest-path "$wire_root/Cargo.toml" \
        --target-dir "$wire_root/target" || return 1
      WIRE_FLAGS=(-D TANDEM_RUST -I "$wire_root/include")
      WIRE_LINK=("$wire_root/target/release/libtandem_wire.a")
    elif [[ ${TANDEM_RUST:-auto} == 1 ]]; then
      echo "TANDEM_RUST=1 需要 Cargo，请安装 Rust 工具链。" >&2
      return 1
    else
      echo "未找到 Cargo，使用 Swift 解析事件。" >&2
    fi
    ;;
  *)
    echo "TANDEM_RUST 仅支持 0、1 或 auto。" >&2
    return 1
    ;;
esac
