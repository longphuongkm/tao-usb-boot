#!/bin/bash
# Dựng app rồi đóng gói thành file .dmg để cài trên máy Mac khác.
set -euo pipefail
cd "$(dirname "$0")"
[ "${1:-}" = "--no-build" ] || ./build.sh
V=$(defaults read "$PWD/Tạo USB Boot.app/Contents/Info" CFBundleShortVersionString)
D=$(mktemp -d); trap 'rm -rf "$D"' EXIT
ditto "Tạo USB Boot.app" "$D/Tạo USB Boot.app"
cp "HUONG DAN.txt" "$D/"; cp tools/wimlib-GPLv3.txt "$D/Giay phep wimlib (GPLv3).txt"; ln -s /Applications "$D/Applications"
hdiutil create -volname "Tao USB Boot" -srcfolder "$D" -fs HFS+ -format UDZO -ov "Tao-USB-Boot-$V.dmg" -quiet
hdiutil verify "Tao-USB-Boot-$V.dmg" -quiet && ls -lh "Tao-USB-Boot-$V.dmg"
