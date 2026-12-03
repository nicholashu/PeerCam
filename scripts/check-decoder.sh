#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p build/checks
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
  -parse-as-library -DPEERCAM_DECODER_CHECKS \
  Sources/PeerCam/FrameDecoder.swift Tests/DecoderChecks/FrameDecoderChecks.swift \
  -o build/checks/decoder
build/checks/decoder
