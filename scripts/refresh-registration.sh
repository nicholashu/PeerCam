#!/bin/bash
# Run after a command-line app update. ditto preserves directory timestamps,
# which can leave macOS using the previous bundle's Bonjour declarations.
set -euo pipefail
app_path="${1:-/Applications/PeerCam.app}"
if [[ ! -d "$app_path/Contents" ]] ||
   [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_path/Contents/Info.plist")" != 'com.peercam.PeerCam' ]]; then
  echo 'Expected a signed PeerCam app bundle.' >&2
  exit 1
fi
/usr/bin/codesign --verify --deep --strict "$app_path"
/usr/bin/touch "$app_path" "$app_path/Contents"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app_path"
echo 'PeerCam registration refreshed. Quit and reopen PeerCam to use the update.'
