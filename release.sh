#!/bin/bash
# Cut a GlowBar release end to end: build, verify, zip, publish.
# Usage: ./release.sh 1.2.0
set -euo pipefail
cd "$(dirname "$0")"

VERSION=${1:?usage: ./release.sh <version, e.g. 1.2.0>}
case "$VERSION" in
  v*) echo "error: pass the version without the leading v (the tag gets it automatically)"; exit 1 ;;
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) echo "error: version must look like 1.2.3"; exit 1 ;;
esac
TAG="v$VERSION"

[ -z "$(git status --porcelain)" ] || { echo "error: working tree not clean; commit first"; exit 1; }
git fetch -q origin
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ] || { echo "error: HEAD is not pushed to origin/main"; exit 1; }
if gh release view "$TAG" >/dev/null 2>&1; then
  echo "error: release $TAG already exists"; exit 1
fi

VERSION="$VERSION" ./build.sh

# The update checker compares the packaged version against the release tag,
# so a mismatch here would break every installed copy's update flow.
PACKAGED=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" build/GlowBar.app/Contents/Info.plist)
[ "$PACKAGED" = "$VERSION" ] || { echo "error: packaged version $PACKAGED does not match $VERSION"; exit 1; }
codesign --verify build/GlowBar.app

ZIP="build/GlowBar.app.zip"
rm -f "$ZIP"
ditto -c -k --keepParent build/GlowBar.app "$ZIP"

gh release create "$TAG" "$ZIP" --title "GlowBar $VERSION" --generate-notes
echo "Released $TAG"
