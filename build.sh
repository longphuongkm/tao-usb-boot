#!/bin/bash
# Dựng "Tạo USB Boot.app". Cần Xcode và wimlib-imagex (có sẵn trong tools).
set -euo pipefail
cd "$(dirname "$0")"
WIMLIB="${WIMLIB:-tools/wimlib-imagex}"   # Intel + Apple, build từ tools/wimlib-1.14.5.tar.gz
APP="Tạo USB Boot.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
# Chạy được trên cả chip Intel và chip Apple
for A in x86_64 arm64; do swiftc -O -swift-version 5 -target $A-apple-macosx13.0 Sources/*.swift -o "$TMP/$A" & done
wait
lipo -create "$TMP/x86_64" "$TMP/arm64" -output "$APP/Contents/MacOS/TaoUSBBoot"
cp "$WIMLIB" "$APP/Contents/Resources/wimlib-imagex"
chmod 755 "$APP/Contents/Resources/wimlib-imagex"
if [ -f AppIcon.icns ]; then cp AppIcon.icns "$APP/Contents/Resources/"; fi
if [ -f usbboot.ico ]; then cp usbboot.ico "$APP/Contents/Resources/"; fi
cat > "$APP/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.taousbboot</string>
<key>CFBundleName</key><string>Tạo USB Boot</string>
<key>CFBundleExecutable</key><string>TaoUSBBoot</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>3.2</string>
<key>CFBundleVersion</key><string>5</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSRemovableVolumesUsageDescription</key><string>Để ghi bộ cài vào USB bạn chọn.</string>
<key>NSDownloadsFolderUsageDescription</key><string>Để đọc file ISO bạn chọn.</string>
<key>NSDesktopFolderUsageDescription</key><string>Để đọc file ISO bạn chọn.</string>
<key>NSDocumentsFolderUsageDescription</key><string>Để đọc file ISO bạn chọn.</string>
</dict></plist>
P
codesign --force -s - "$APP/Contents/Resources/wimlib-imagex"
codesign --force -s - "$APP"
echo "Xong: $PWD/$APP"
