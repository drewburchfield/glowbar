#!/bin/bash
# Build a universal GlowBar.app into ./build
# VERSION=x.y.z ./build.sh stamps a release version into Info.plist.
set -euo pipefail
cd "$(dirname "$0")"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
APP="$STAGE/GlowBar.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -target arm64-apple-macos13.0 -o "$STAGE/GlowBar-arm64" src/main.swift
swiftc -O -target x86_64-apple-macos13.0 -o "$STAGE/GlowBar-x86_64" src/main.swift
lipo -create -output "$APP/Contents/MacOS/GlowBar" "$STAGE/GlowBar-arm64" "$STAGE/GlowBar-x86_64"
ARCHS=$(lipo -archs "$APP/Contents/MacOS/GlowBar")
case "$ARCHS" in
  *arm64*x86_64*|*x86_64*arm64*) ;;
  *) echo "error: binary is not universal (got: $ARCHS)"; exit 1 ;;
esac

cp Info.plist "$APP/Contents/"
cp AppIcon.icns "$APP/Contents/Resources/"
if [ -n "${VERSION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$APP/Contents/Info.plist"
fi

codesign --force -s - "$APP"
codesign --verify "$APP"

# Replace the output only after everything above succeeded.
rm -rf build
mkdir -p build
mv "$APP" build/GlowBar.app
echo "Built build/GlowBar.app ($ARCHS, version ${VERSION:-from Info.plist})"
