#!/bin/zsh
# Builds Xdict.app into ./build. Pass --install to copy it to ~/Applications and launch it.
# UNIVERSAL=1 builds for both Apple silicon and Intel (used by scripts/package.sh).
set -euo pipefail
cd "$(dirname "$0")"

if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  ARCHS=(--arch arm64 --arch x86_64)
else
  ARCHS=()
fi
# Debug CLI probes are OFF unless DICT_ENABLE_PROBES=1 (never for production DMGs).
if [[ "${DICT_ENABLE_PROBES:-0}" == "1" ]]; then
  PROBES=(-Xswiftc -DDICT_PROBES)
else
  PROBES=()
fi
swift build -c release "${ARCHS[@]}" "${PROBES[@]}"
# Where this toolchain put it: the universal build moved (from .build/apple to .build/out), and a fixed path
# packaged a binary left from 4 October in 1.7.0 to 1.8.1.
BINARY="$(swift build -c release "${ARCHS[@]}" "${PROBES[@]}" --show-bin-path)/Dict"
if [[ -n "$(find Sources Package.swift -newer "$BINARY" -type f | head -1)" ]]; then
  echo "error: $BINARY is older than the sources" >&2
  exit 1
fi
APP=build/Xdict.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BINARY" "$APP/Contents/MacOS/Xdict"
mkdir -p "$APP/Contents/Resources"
scripts/ecdict-if-stale.sh
cp data/ecdict.sqlite data/ECDICT-LICENSE.txt "$APP/Contents/Resources/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# Optional: if you supply official Merriam-Webster brand logos locally per dictionaryapi.com branding guidelines.
for logo in Resources/MWLogo-LightBG.png Resources/MWLogo-DarkBG.png; do
  [[ -f "$logo" ]] && cp "$logo" "$APP/Contents/Resources/"
done
# Run by 设置 › 朗读 › 下载 (KokoroInstaller), or by hand: installs Kokoro; Dict runs the server from here.
cp scripts/install-kokoro.sh scripts/kokoro-server.py "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.enjoytimes.dict</string>
  <key>CFBundleName</key><string>Xdict</string>
  <key>CFBundleDisplayName</key><string>Xdict</string>
  <key>CFBundleExecutable</key><string>Xdict</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.14.1</string>
  <key>CFBundleVersion</key><string>39</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
PLIST
# A stable certificate keeps the Accessibility grant across rebuilds (see scripts/create-signing-identity.sh).
IDENTITY="Dict Local Signing"
if security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then
  codesign --force --sign "$IDENTITY" --identifier io.github.enjoytimes.dict "$APP"
else
  echo "warning: '$IDENTITY' not found, signing ad-hoc (Accessibility must be re-granted after each rebuild)"
  codesign --force --sign - --identifier io.github.enjoytimes.dict "$APP"
fi
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x Xdict 2>/dev/null || true
  pkill -x Dict 2>/dev/null || true
  for _ in {1..50}; do
    (pgrep -x Xdict >/dev/null || pgrep -x Dict >/dev/null) || break
    sleep 0.1
  done
  if pgrep -x Xdict >/dev/null || pgrep -x Dict >/dev/null; then
    pkill -9 -x Xdict 2>/dev/null || true
    pkill -9 -x Dict 2>/dev/null || true
    sleep 0.5
    if pgrep -x Xdict >/dev/null || pgrep -x Dict >/dev/null; then
      echo "error: Xdict is still running after SIGKILL" >&2
      exit 1
    fi
  fi
  mkdir -p ~/Applications
  rm -rf ~/Applications/Dict.app ~/Applications/Xdict.app
  cp -R "$APP" ~/Applications/
  rm -rf "$APP" build/Dict.app
  open ~/Applications/Xdict.app
  echo "Installed to ~/Applications/Xdict.app"
fi
