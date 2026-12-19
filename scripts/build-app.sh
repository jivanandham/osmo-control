#!/usr/bin/env bash
# Builds "build/Osmo Control.app", a drag-to-install "build/OsmoControl.dmg", and the osmoctl CLI.
# UNIVERSAL=1 builds for both Apple silicon and Intel (needs full Xcode, not just the Command Line Tools).
set -euo pipefail
cd "$(dirname "$0")/.."

# SwiftUI's macros (@State etc.) ship only with the full Xcode app, not the Command Line Tools.
if [[ "$(xcode-select -p 2>/dev/null)" == *CommandLineTools* ]]; then
  if [[ -d /Applications/Xcode.app ]]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
    echo "Using Xcode at $DEVELOPER_DIR"
  else
    cat >&2 <<'MSG'
error: building the app needs the full Xcode app, but only the Command Line Tools are installed
       (they lack SwiftUI's macro plugin, so the build fails with "SwiftUIMacros ... not found").

Either:
  • download the ready-made OsmoControl.dmg from the repository's Releases page (no Xcode needed), or
  • install Xcode from the Mac App Store, open it once, then run this script again.
MSG
    exit 1
  fi
fi

ARCHS=()
if [[ "${UNIVERSAL:-0}" == "1" ]]; then ARCHS=(--arch arm64 --arch x86_64); fi
VERSION="${VERSION:-1.0}"

swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --product OsmoControl
swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --product osmoctl
BIN_DIR="$(swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)"

APP="build/Osmo Control.app"
rm -rf "$APP" build/OsmoControl.dmg
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/OsmoControl" "$APP/Contents/MacOS/OsmoControl"
cp Resources/Info.plist "$APP/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
cp "$BIN_DIR/osmoctl" build/osmoctl

# App icon: 1024 px PNG -> .icns
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for size in 16 32 128 256 512; do
  sips -z $size $size Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) Resources/AppIcon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

# Ad-hoc signature so macOS remembers the Bluetooth permission between launches.
codesign --force --sign - "$APP"
codesign --force --sign - build/osmoctl

# Disk image with an Applications shortcut for drag-to-install.
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -volname "Osmo Control" -srcfolder "$STAGE" -ov -format UDZO build/OsmoControl.dmg >/dev/null

echo
echo "Built:"
echo "  $APP"
echo "  build/OsmoControl.dmg"
echo "  build/osmoctl"
echo
echo "Run:  open \"$APP\""
