#!/bin/bash
# Build the Debug app and run it in place of any running Mosaic (Release or an
# older Debug build), so only one copy ever touches the wallpaper settings.
# Usage: scripts/run-debug.sh [--no-build]
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build-test/Build/Products/Debug/Mosaic.app"

if [[ "${1:-}" != "--no-build" ]]; then
    xcodebuild -project Mosaic.xcodeproj -scheme Mosaic -configuration Debug \
        -derivedDataPath build-test build -quiet
fi

# Quit every running copy (same bundle id), then make sure they're gone.
osascript -e 'tell application id "in.ybear.Mosaic" to quit' >/dev/null 2>&1 || true
for _ in {1..30}; do
    pgrep -qx Mosaic || break
    sleep 0.1
done
pkill -x Mosaic 2>/dev/null || true

open "$APP"
sleep 1
echo "Running:"
pgrep -lfx '.*/Mosaic.app/Contents/MacOS/Mosaic' || pgrep -lf 'Mosaic.app/Contents/MacOS/Mosaic'
