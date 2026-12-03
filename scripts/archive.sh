#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
peercam_team="${TEAM_ID:?Set TEAM_ID to your Apple Developer team ID.}"
archive_path="${ARCHIVE_PATH:-build/PeerCam.xcarchive}"
python3 scripts/generate-project.py
xcodebuild -project PeerCam.xcodeproj -scheme PeerCam -configuration Release \
  -archivePath "$archive_path" -destination 'generic/platform=macOS' \
  DEVELOPMENT_TEAM="$peercam_team" CODE_SIGN_STYLE=Automatic \
  -allowProvisioningUpdates archive
echo "Archive ready: $archive_path"
