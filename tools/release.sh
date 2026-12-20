#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

fail() { echo "打包失败：$*" >&2; exit 1; }
usage() {
    echo '用法：./tools/release.sh [--identity "Developer ID Application: Name (TEAMID)"]'
    echo '默认使用本机临时签名。两种模式均不提交 Apple 公证或上传发布。'
}

identity=""
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --identity)
        [[ $# == 2 && "$2" == "Developer ID Application: "* ]] || { usage >&2; exit 2; }
        identity="$2"
        identities=$(security find-identity -v -p codesigning)
        grep -Fq "\"$identity\"" <<<"$identities" || fail "找不到指定的有效 Developer ID Application 证书。"
        ;;
    "") [[ $# == 0 ]] || { usage >&2; exit 2; } ;;
    *) usage >&2; exit 2 ;;
esac

mkdir -p dist
# Mount on the system temporary volume even when the checkout lives on an external disk.
work=$(mktemp -d "${TMPDIR:-/tmp}/WhaleDock.XXXXXXXX")
mount="$work/mounted"
mounted=false
cleanup() {
    if $mounted && ! hdiutil detach -quiet "$mount"; then
        echo "未能卸载磁盘映像，已保留临时目录 $work" >&2
        return
    fi
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

echo "1/4  运行自动化测试"
if ! swift test >"$work/tests.log" 2>&1; then
    cat "$work/tests.log" >&2
    fail "测试未通过，已保留原有安装包。"
fi
grep -E 'Executed [0-9]+ tests?' "$work/tests.log" | tail -1 || true

echo "2/4  构建 macOS 应用"
image="$work/image"
WHALEDOCK_RELEASE_BUILD=1 ./tools/build.sh "$image"
app="$image/WhaleDock.app"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*$ ]] || fail "版本号无效。"
arch=$(lipo -archs "$app/Contents/MacOS/WhaleDock")
case "$arch" in
    arm64|x86_64) ;;
    "arm64 x86_64"|"x86_64 arm64") arch=universal ;;
    *) fail "无法识别可执行文件架构 $arch" ;;
esac
base="WhaleDock-macOS-$arch-v$version"
dmg="$work/$base.dmg"
zip="$work/$base.zip"
if [[ -n "$identity" ]]; then
    codesign --force --options runtime --timestamp --sign "$identity" "$app"
else
    echo "使用本机临时签名，适合本地测试。"
fi
codesign --verify --strict "$app"

echo "3/4  生成 ZIP 和拖拽安装 DMG"
ditto -c -k --keepParent "$app" "$zip"
ln -s /Applications "$image/Applications"
# Finder icon view with two fixed positions. No Finder automation permission required.
install -m 644 Resources/DMGLayout.dsstore "$image/.DS_Store"
hdiutil create -quiet -volname WhaleDock -fs HFS+ -format UDZO -nospotlight \
    -srcfolder "$image" "$dmg"
if [[ -n "$identity" ]]; then
    bundleID=$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")
    codesign --timestamp --sign "$identity" --identifier "$bundleID.dmg" "$dmg"
    codesign --verify --strict "$dmg"
fi

echo "4/4  校验安装包和签名"
verify_app() {
    codesign --verify --strict "$1"
    cmp "$app/Contents/MacOS/WhaleDock" "$1/Contents/MacOS/WhaleDock"
    cmp "$app/Contents/Info.plist" "$1/Contents/Info.plist"
}
ditto -x -k "$zip" "$work/unpacked"
verify_app "$work/unpacked/WhaleDock.app"
hdiutil verify -quiet "$dmg"
mkdir "$mount"
hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$dmg"
mounted=true
[[ "$(readlink "$mount/Applications")" == /Applications ]] || fail "应用程序快捷方式无效。"
cmp Resources/DMGLayout.dsstore "$mount/.DS_Store"
verify_app "$mount/WhaleDock.app"
hdiutil detach -quiet "$mount"
mounted=false

# Publish only after both artifacts pass verification, with the checksum list last.
(
    cd "$work"
    shasum -a 256 "$base.dmg" "$base.zip" >SHA256SUMS.txt
    shasum -a 256 -c SHA256SUMS.txt
)
mv -f "$dmg" "$zip" "$work/SHA256SUMS.txt" dist/
printf '已生成 %s\n' "$PWD/dist/$base.dmg" "$PWD/dist/$base.zip" "$PWD/dist/SHA256SUMS.txt"
echo '尚未提交 Apple 公证。'
