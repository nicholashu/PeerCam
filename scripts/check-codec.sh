#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p build/checks
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  -O -parse-as-library -DPEERCAM_CODEC_CHECKS \
  Sources/PeerCam/VideoCodec.swift Sources/PeerCamCore/VideoResolution.swift Tests/CodecChecks/CodecChecks.swift \
  -o build/checks/codec
build/checks/codec
