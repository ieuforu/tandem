#!/bin/bash
# Keep the .app bundle and executable permissions together in the downloadable archive.
set -euo pipefail
cd "$(dirname "$0")/.."
app=build/Tandem.app
plist="$app/Contents/Info.plist"
version=$(plutil -extract CFBundleShortVersionString raw "$plist")
arch=$(lipo -archs "$app/Contents/MacOS/Tandem")
zip="build/Tandem-$version-$arch.zip"
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
test -s "$app/Contents/Resources/Tandem.icns"
codesign --verify --strict "$app"
ditto -c -k --keepParent "$app" "$zip"
ditto -x -k "$zip" "$scratch"
test -x "$scratch/Tandem.app/Contents/MacOS/Tandem"
codesign --verify --strict "$scratch/Tandem.app"
vtool -show-build "$scratch/Tandem.app/Contents/MacOS/Tandem"
if [[ ${GITHUB_ACTIONS:-} == true && ${RUNNER_ENVIRONMENT:-} == github-hosted && ${RUNNER_OS:-} == macOS ]]; then
  # RPC searches these directories directly, independently of PATH.
  for dir in "$HOME/.local/bin" /opt/homebrew/bin /usr/local/bin /usr/bin /bin /usr/sbin /sbin; do
    if [[ -x "$dir/codex" || -x "$dir/agy" ]]; then
      echo "The launch smoke test requires a clean runner without agent CLIs." >&2
      exit 1
    fi
  done
  # Window metadata is enough. No screen recording or Accessibility access.
  swiftc -o "$scratch/check-window" - <<'SWIFT'
import CoreGraphics
import Foundation

let pid = Int(CommandLine.arguments[1])!
for _ in 0..<120 {
  let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
  for info in windows ?? [] {
    guard info[kCGWindowOwnerPID as String] as? Int == pid,
      info[kCGWindowLayer as String] as? Int == 0,
      let frame = info[kCGWindowBounds as String] as? [String: NSNumber],
      let width = frame["Width"], width.doubleValue >= 760,
      let height = frame["Height"], height.doubleValue >= 480 else { continue }
    exit(0)
  }
  Thread.sleep(forTimeInterval: 0.1)
}
exit(1)
SWIFT
  python3 - "$scratch" <<'PY'
import pathlib, subprocess, sys

root = pathlib.Path(sys.argv[1]).resolve()
home = root / "home"
(home / ".codex").mkdir(parents=True)
env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), CODEX_HOME=str(home / ".codex"),
           TMPDIR=str(root) + "/", PATH="/usr/bin:/bin")
app = subprocess.Popen([root / "Tandem.app/Contents/MacOS/Tandem", "-ApplePersistenceIgnoreState", "YES"],
                       cwd=home, env=env, stdin=subprocess.DEVNULL)
try:
    subprocess.run([root / "check-window", str(app.pid)], check=True, timeout=15)
    try:
        status = app.wait(timeout=1)
    except subprocess.TimeoutExpired:
        print("PASS unpacked Tandem opened its main window and stayed running offline")
    else:
        sys.exit(f"Tandem exited during first launch (status {status})")
finally:
    # Only signal the child started above, never another instance of Tandem.
    app.terminate()
    try:
        app.wait(timeout=3)
    except subprocess.TimeoutExpired:
        app.kill()
        app.wait(timeout=3)
PY
fi
shasum -a 256 "$zip"
