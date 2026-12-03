#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
: "${TEAM_ID:?Set TEAM_ID to the team ID shown for your paid developer account in Xcode.}"
python3 scripts/generate-project.py
xcodebuild -project PeerCam.xcodeproj -scheme PeerCam -configuration Debug \
  -derivedDataPath build/signed -destination 'platform=macOS' \
  DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Automatic \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
echo "Signed app: $PWD/build/signed/Build/Products/Debug/PeerCam.app"
echo "Move the app to /Applications, launch it, and enable its camera extension on the receiver."
