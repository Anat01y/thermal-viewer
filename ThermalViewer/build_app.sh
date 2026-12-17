#!/bin/zsh
# Builds ThermalViewer.app (ad-hoc signed) next to this script.
set -euo pipefail
cd "${0:A:h}"
swift build -c release
APP=ThermalViewer.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/ThermalViewer "$APP/Contents/MacOS/ThermalViewer"
# App icon (1024x1024 PNG, shared with the iOS project); skipped if missing.
ICON=../Icon/Assets.xcassets/AppIcon.appiconset/AppIcon.png
ICON_KEY=""
if [[ -f $ICON ]]; then
  SET=$(mktemp -d)/AppIcon.iconset
  mkdir -p "$SET"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$ICON" --out "$SET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) "$ICON" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$SET" -o "$APP/Contents/Resources/AppIcon.icns"
  ICON_KEY="<key>CFBundleIconFile</key><string>AppIcon</string>"
fi
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>ThermalViewer</string>
  <key>CFBundleDisplayName</key><string>Thermal Viewer</string>
  <key>CFBundleIdentifier</key><string>local.thermalviewer.p09</string>
  <key>CFBundleExecutable</key><string>ThermalViewer</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  $ICON_KEY
  <key>NSCameraUsageDescription</key><string>Thermal Viewer reads the image stream of your HIKMICRO P09 thermal camera.</string>
</dict>
</plist>
PLIST
codesign --force --sign - --timestamp=none "$APP"
echo "Built $(pwd)/$APP"
