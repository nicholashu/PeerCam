#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p build/checks
xcrun swiftc -swift-version 5 -O Sources/PeerCam/VideoCodec.swift \
  Sources/PeerCamCore/VideoResolution.swift Sources/PeerCamCore/CameraConfiguration.swift \
  CameraExtension/CameraProvider.swift Tests/CameraSampleChecks/main.swift \
  -o build/checks/camera-sample
build/checks/camera-sample
