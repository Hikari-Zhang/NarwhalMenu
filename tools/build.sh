#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# A local opt-in pins the same signing identity across development builds.
# Release packaging explicitly opts out and handles its own signing.
identity="-"
if [[ "${WHALEDOCK_RELEASE_BUILD:-0}" != 1 ]]; then
    development=$(git config --local --get whaledock.developmentIdentity 2>/dev/null || true)
    if [[ -n "$development" ]]; then
        if ! security find-identity -v -p codesigning | awk -v wanted="$development" \
            '$2 == wanted && /"Apple Development:/ { found = 1 } END { exit !found }'; then
            echo "本机指定的 Apple Development 签名身份不可用，已停止构建。请检查证书或更新 whaledock.developmentIdentity。" >&2
            exit 1
        fi
        identity="$development"
    fi
fi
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
codesign --force --sign "$identity" "$bundle"
codesign --verify --strict "$bundle"
echo "$bundle"
