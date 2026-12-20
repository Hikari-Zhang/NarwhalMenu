#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product WhaleDock
bin="$(swift build -c release --show-bin-path)"
# A release builds in an empty staging folder, away from the running app.
bundle="${1:-$PWD/dist}/WhaleDock.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$bin/WhaleDock" "$bundle/Contents/MacOS/WhaleDock"
install -m 644 Resources/Info.plist "$bundle/Contents/"
install -m 644 Resources/AppIcon.icns "$bundle/Contents/Resources/"
ditto "$bin/WhaleDock_NarwhalCore.bundle/Plugins" "$bundle/Contents/Resources/Plugins"
plutil -lint "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
echo "$bundle"
