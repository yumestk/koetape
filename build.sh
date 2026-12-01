#!/bin/bash
set -euo pipefail
cd -- "$(dirname -- "$0")"

sdk=$(xcrun --sdk macosx --show-sdk-path)
target="$(uname -m)-apple-macosx14.2"
bundle='build/InterviewRecord Spike.app'
mkdir -p build
staging=$(mktemp -d "$PWD/build/.spike-build.XXXXXX")
trap 'rm -rf -- "$staging"' EXIT
app="$staging/InterviewRecord Spike.app"

mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
plutil -lint "$app/Contents/Info.plist"
xcrun --sdk macosx swiftc -sdk "$sdk" -target "$target" \
    -swift-version 5 -warnings-as-errors -O -o "$app/Contents/MacOS/InterviewRecordSpike" Sources/*.swift
codesign --force --sign - "$app"
codesign --verify --strict "$app"

rm -rf -- "$bundle"
mv -- "$app" "$bundle"
printf 'Built %s/%s\n' "$PWD" "$bundle"
