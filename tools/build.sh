#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
swift build -c release --product NarwhalMenu
bin="$(swift build -c release --show-bin-path)"
# A release builds in an empty staging folder, away from the running app.
bundle="${1:-$PWD/dist}/NarwhalMenu.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$bin/NarwhalMenu" "$bundle/Contents/MacOS/NarwhalMenu"
install -m 644 Resources/Info.plist "$bundle/Contents/"
install -m 644 Resources/AppIcon.icns "$bundle/Contents/Resources/"
plutil -lint "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
echo "$bundle"
