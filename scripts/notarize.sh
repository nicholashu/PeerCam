#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
xcodebuild -exportArchive -archivePath build/PeerCam.xcarchive \
  -exportOptionsPlist Config/ExportOptions.plist \
  -exportPath build/export -allowProvisioningUpdates
echo "Uploaded to Apple. After processing completes, run scripts/export-notarized.sh."
