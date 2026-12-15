#!/bin/sh
# Build and install the iPhone app (free developer signing expires after 7 days: just run this again).
set -e
cd "$(dirname "$0")"
# Usage: DEVELOPMENT_TEAM=<your Apple team ID> DEVICE=<device UDID> ./install.sh
#   team ID: Xcode > Settings > Accounts; UDID: `xcrun devicectl list devices`
: "${DEVELOPMENT_TEAM:?set DEVELOPMENT_TEAM to your Apple team ID}"
: "${DEVICE:?set DEVICE to the UDID of the iPhone/iPad (xcrun devicectl list devices)}"
export DEVELOPMENT_TEAM
xcodegen generate >/dev/null
xcodebuild -project ThermalViewer.xcodeproj -scheme ThermalViewer -configuration Release -destination "id=$DEVICE" -allowProvisioningDeviceRegistration \
  -allowProvisioningUpdates -derivedDataPath build build | grep -E 'error:|BUILD'
xcrun devicectl device install app --device "$DEVICE" build/Build/Products/Release-iphoneos/ThermalViewer.app | grep -E 'installed|rror'
