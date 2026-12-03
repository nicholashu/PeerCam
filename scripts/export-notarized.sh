#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
xcodebuild -exportNotarizedApp -archivePath build/PeerCam.xcarchive \
  -exportPath build/notarized
app_path="$PWD/build/notarized/PeerCam.app"
codesign --verify --deep --strict "$app_path"
xcrun stapler validate "$app_path"
spctl --assess --type execute --verbose "$app_path"
ditto -c -k --sequesterRsrc --keepParent "$app_path" build/PeerCam.zip
echo "Ready to copy to the other Mac: $PWD/build/PeerCam.zip"
