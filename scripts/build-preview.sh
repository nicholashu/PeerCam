#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
swift build -c release --product PeerCam
bin_dir="$(swift build -c release --show-bin-path)"
app_path="$PWD/build/PeerCam.app"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
cp Config/PeerCam.icns "$app_path/Contents/Resources/"
cp Vendor/BoringSSL/LICENSE "$app_path/Contents/Resources/BoringSSL-LICENSE"
cp "$bin_dir/PeerCam" "$app_path/Contents/MacOS/PeerCam"
python3 - "$app_path" <<'PY'
import plistlib,sys,pathlib
source=pathlib.Path('Config/App-Info.plist')
info=plistlib.loads(source.read_bytes())
info['CFBundleIdentifier']='com.peercam.PeerCam.preview'
info['PeerCamPreviewOnly']=True
pathlib.Path(sys.argv[1],'Contents','Info.plist').write_bytes(plistlib.dumps(info))
PY
codesign --force --sign - --entitlements Config/Preview.entitlements "$app_path"
echo "Preview app: $app_path"
echo "Streaming preview only. For Zoom, build the signed Xcode target."
