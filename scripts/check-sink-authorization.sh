#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p build/checks
xcrun swiftc -swift-version 5 Sources/PeerCam/VirtualCameraBridge.swift Sources/PeerCamCore/VideoResolution.swift Sources/PeerCamCore/CameraConfiguration.swift \
  Tests/SinkAuthorizationChecks/main.swift -o build/checks/sink-authorization
build/checks/sink-authorization
