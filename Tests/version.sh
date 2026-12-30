#!/bin/bash
# Headless fixture with an isolated counter, Git history and two live modules.
set -euo pipefail
cd "$(dirname "$0")/.."
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
swiftc -swift-version 6 Dev/Version.swift -o "$d/stamp"
swiftc -swift-version 6 Sources/Updates.swift Tests/VersionTest.swift -o "$d/check"
cd "$d"
unset GITHUB_ACTIONS GITHUB_RUN_NUMBER GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
mkdir -p home/Applications/Tandem.app/Contents Sources
export HOME="$d/home" CFFIXED_USER_HOME="$d/home" GIT_CONFIG_NOSYSTEM=1
git init -q
commit() {
  git add Sources
  git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm fixture
}
plist() {
  plutil -create xml1 "$1"
  plutil -insert CFBundleIdentifier -string "local.tandem.$2" "$1"
}
number() { plutil -extract CFBundleVersion raw "$1"; }
plist home/Applications/Tandem.app/Contents/Info.plist viewer
plutil -insert CFBundleVersion -string 40 home/Applications/Tandem.app/Contents/Info.plist
echo first > Sources/example
commit
first=$(git rev-parse --short=7 HEAD)
plist preview.plist preview
./stamp preview.plist
test ! -e .live/build-number
plist Info.plist viewer
./stamp Info.plist
test "$(number Info.plist)" = 41
test "$(plutil -extract CFBundleShortVersionString raw Info.plist)" = "$(TZ=Asia/Shanghai date +%Y.%m.%d)"
test "$(plutil -extract TandemRevision raw Info.plist)" = "$first"
cp Info.plist one.plist
cp Info.plist two.plist
./stamp one.plist & a=$!
./stamp two.plist & b=$!
wait "$a"; wait "$b"
test "$({ number one.plist; number two.plist; } | sort | paste -sd, -)" = 42,43
test "$(cat .live/build-number)" = 43
GITHUB_ACTIONS=true GITHUB_RUN_NUMBER=31 ./stamp one.plist
test "$(number one.plist)" = 54
test "$(cat .live/build-number)" = 43
echo "PASS date stamp, installed floor, isolated preview, concurrent builds and CI numbering"

./stamp First.swift
echo second > Sources/example
./stamp Dirty.swift
commit
./stamp Second.swift
for name in First Dirty Second; do swiftc -emit-library "$name.swift" -o "$name.dylib"; done
./check "$first" "$(git rev-parse --short=7 HEAD)"
