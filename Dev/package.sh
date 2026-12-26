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
shasum -a 256 "$zip"
