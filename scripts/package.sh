#!/bin/zsh
# Builds a universal Xdict.app and wraps it in dist/Xdict-<version>.dmg for installing on another Mac.
# The DMG contains the app, an Applications shortcut, No API keys are included:
# they live in ~/Library/Application Support/Dict on this Mac only.
set -euo pipefail
cd "$(dirname "$0")/.."

# Production DMGs never enable debug probes, whatever the caller's environment says.
export DICT_ENABLE_PROBES=0
# Fail fast: no DMG from a failing test suite.
swift test

UNIVERSAL=1 DICT_ENABLE_PROBES=0 ./build.sh
APP=build/Xdict.app
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
lipo -info "$APP/Contents/MacOS/Xdict"
[[ "$(lipo -archs "$APP/Contents/MacOS/Xdict")" == *x86_64* && "$(lipo -archs "$APP/Contents/MacOS/Xdict")" == *arm64* ]] \
  || { echo "error: Xdict is not universal" >&2; exit 1; }
codesign --verify --strict "$APP"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
[[ -f README.md ]] && cp README.md "$STAGE/README.md"

mkdir -p dist
DMG="dist/Xdict-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -volname "Xdict $VERSION" -srcfolder "$STAGE" -format UDZO -ov "$DMG" >/dev/null
echo "Packaged $DMG ($(du -h "$DMG" | cut -f1))"
