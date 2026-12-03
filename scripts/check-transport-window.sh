#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p build/checks
xcrun swiftc -swift-version 5 Sources/PeerCamCore/WireProtocol.swift Sources/PeerCamCore/PeerTransport.swift \
 Tests/TransportWindowChecks/main.swift -o build/checks/transport-window
build/checks/transport-window
