#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p build/checks
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  Sources/PeerCam/VideoPreview.swift Tests/PreviewChecks/main.swift -o build/checks/preview
build/checks/preview
