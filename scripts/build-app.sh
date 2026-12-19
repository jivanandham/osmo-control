#!/usr/bin/env bash
# Builds "build/Osmo Control.app" and the osmoctl CLI for this Mac.
# UNIVERSAL=1 builds for both Apple silicon and Intel (needs full Xcode, not just the Command Line Tools).
set -euo pipefail
cd "$(dirname "$0")/.."

ARCHS=()
if [[ "${UNIVERSAL:-0}" == "1" ]]; then ARCHS=(--arch arm64 --arch x86_64); fi
swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --product OsmoControl
swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --product osmoctl
BIN_DIR="$(swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)"

APP="build/Osmo Control.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/OsmoControl" "$APP/Contents/MacOS/OsmoControl"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp "$BIN_DIR/osmoctl" build/osmoctl

# Ad-hoc signature so macOS remembers the Bluetooth permission between launches.
codesign --force --sign - "$APP"
codesign --force --sign - build/osmoctl

echo
echo "Built:"
echo "  $APP"
echo "  build/osmoctl"
echo
echo "Run:  open \"$APP\""
