#!/usr/bin/env bash
# Renders each page of the built app with sample data (no Bluetooth or phone needed).
# Usage: scripts/screenshots.sh [output-dir]   (run scripts/build-app.sh first)
set -uo pipefail
cd "$(dirname "$0")/.."
APP_BIN="build/Osmo Control.app/Contents/MacOS/OsmoControl"
OUT="$(pwd)/${1:-build/screenshots}"
mkdir -p "$OUT"

shoot() { # name page appearance
  OSMO_DEMO=1 OSMO_PAGE="$2" OSMO_APPEARANCE="$3" OSMO_SNAPSHOT="$OUT/$1.png" "$APP_BIN" >/dev/null 2>&1 &
  local pid=$!
  for _ in $(seq 1 30); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
  kill "$pid" 2>/dev/null
  if [[ -f "$OUT/$1.png" ]]; then echo "ok   $1"; else echo "FAIL $1"; fi
}

for page in connect control timelapse camera console settings; do
  shoot "$page" "$page" light
done
shoot control-dark control dark
shoot camera-dark camera dark
