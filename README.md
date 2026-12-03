# PeerCam

A native macOS app that shares one Mac’s camera with another Mac and exposes it under the **sending Mac’s name** in Zoom. No OBS, accounts in the app, relay server, or third-party runtime dependencies.

Requires macOS 14 or newer. Both Macs must run build 19 or later for on-demand camera capture. The physical camera turns on when an app opens the PeerCam virtual camera and turns off when the last app releases it; the preview follows the same state. The release archive builds for Apple Silicon and Intel. Choose a camera-supported resolution: 640 × 480, 1024 × 768, 1280 × 720, or 1920 × 1080, at 30 fps. Keep using your usual Zoom microphone; microphone forwarding is not included.

## Use it

Build PeerCam from source before following these steps. An installable download is not provided.

1. Copy the signed, notarized `PeerCam.app` to **Applications on both Macs**.
2. On the iMac, select **Share camera**, choose its built-in camera and resolution, and click **Start Sharing**. Allow Camera and Local Network access when macOS asks.
3. On the MacBook, select **Use camera**, choose the iMac, enter its six-digit pairing code, leave **Direct Wi-Fi (peer-to-peer)** enabled, and click **Connect**. If the direct service is unavailable, turn that option off to let macOS choose your existing network. Allow Local Network access.
4. On the MacBook only, click **Enable PeerCam Camera**. Approve the extension in **System Settings → General → Login Items & Extensions → Camera Extensions** on macOS 15 and newer. On macOS 14, look in **Privacy & Security**.
5. In Zoom, select **the iMac’s name** from the camera menu. Restart Zoom if it was open during extension installation and has not refreshed the camera list.

When updating an installed app with a command-line copy such as `ditto`, quit PeerCam and replace the complete bundle rather than merging Debug and Release contents. Run `bash scripts/refresh-registration.sh /Applications/PeerCam.app` before reopening it. This checks the signature and refreshes the bundle directory timestamps and Launch Services registration. Preserving the old timestamps caused both test Macs to reject a newly declared Bonjour service even after a restart. Keep rollback copies as ZIP archives rather than registered `.app` copies.

Keep both Macs awake with Wi-Fi enabled. PeerCam scopes the discovered Bonjour service to its direct Wi-Fi interface when Direct Wi-Fi is enabled; it never hard-codes the other Mac’s IP address. The status uses the connected local endpoint’s interface: `Direct Wi-Fi (awdl0)` identifies the direct link. Turning the option off lets macOS choose a normal network path. Availability depends on macOS and the current radio conditions; failed direct attempts do not silently switch routes.

Pairing codes expire after five minutes, allow at most three attempts, and are used once. **New code** renews a waiting session. Pairing exchanges authenticate the short code with SPAKE2 and deliver a separate random 128-bit stream key; six digits are never used directly as the video encryption key. The code appears only after **Start Sharing** and disappears when connected. Codes and video keys are neither broadcast nor persisted. After the first successful pairing, both Macs store a separate 256-bit device key in their local Keychain. Select the paired Mac and click **Connect** without a code on later sessions. Use **Paired Macs → Forget** to revoke access; **Pair again with code** explicitly replaces a saved pairing. Sharing must still be started on the sending Mac. Both Macs need build 17 or newer for remembered devices.

After a successful trusted connection, an unexpected stream drop automatically reconnects to the same paired Mac when it reappears. Direct Wi-Fi stays on the direct route and waits for rediscovery; retries back off to at most one every 30 seconds. Stop, changing mode or camera peer, and Forget cancel recovery. Temporary capture failures rearm sharing on the sender, with a limit of three recoveries in 30 seconds; camera permission and disconnected-device errors still require attention.

Closing the window keeps sharing or receiving active. Use the camera icon in the menu bar to reopen PeerCam, stop the stream, or quit. A camera starts only after the other Mac has paired and its encrypted stream connection is ready. Stop Sharing releases the physical camera. To pair again after disconnecting, show a new code on the sender.

## Build

Xcode 15 or newer and a paid Apple developer team with appropriate signing access are needed for an installable camera extension. Set your Apple Developer team in Xcode. If your team needs different bundle identifiers, update the project generator and the app and extension entitlements together.

```sh
python3 scripts/generate-project.py
open PeerCam.xcodeproj
```

The checked-in project has an app target and an embedded camera system-extension target. The generator needs only Python's standard library. Pairing statically links the pinned BoringSSL library in `Vendor/BoringSSL`; its license is included in the app. To rebuild the included universal library, check out the upstream revision recorded in `Vendor/BoringSSL/PIN` into `Vendor/BoringSSL/boringssl-src` and run `scripts/build-pairing-crypto.sh` (requires CMake and Xcode). A development build is available through:

```sh
TEAM_ID=YOUR_TEAM_ID ./scripts/build-signed.sh
```

Development signing may require registering the receiving Mac in the developer account. A normal install on another Mac requires **Developer ID signing, the required provisioning profile, notarization, and stapling**. A successful compile or signature alone does not establish that the extension can load.

With the paid account signed into Xcode, create and upload a distribution archive:

```sh
TEAM_ID=YOUR_TEAM_ID ./scripts/archive.sh
./scripts/notarize.sh
```

After Apple finishes processing, run `./scripts/export-notarized.sh`. It verifies the signature, stapled ticket and Gatekeeper assessment, then creates `build/PeerCam.zip`. A processing response means the build is still pending; it is not an installable release. Preserve a submitted archive until its notarization finishes.

To build a local streaming-preview app without developer provisioning:

```sh
./scripts/build-preview.sh
open build/PeerCam.app
```

That build explicitly disables extension installation and does not provide a Zoom camera. It can send and receive camera previews. Never disable SIP or Gatekeeper to install PeerCam.

## Verification

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
swift test --filter 'PairingCryptoTests|PairingServiceTests|TransportTests'
bash scripts/check-codec.sh
bash scripts/check-camera-sample.sh
bash scripts/check-transport-window.sh
bash scripts/check-preview.sh
```

The protocol tests use real encrypted loopback sockets: fragmented frames and acknowledgements, wrong-key rejection, and rejection of oversized frame announcements before allocation. Parser tests cover length boundaries, version mismatch, integer overflow, and malformed pairing keys. Hardware codec checks cover changing frames in decode order, IDR recovery after reset, malformed and oversized packets, decoded dimension limits, letterboxing, and high-entropy frames. The transport window check delays acknowledgements to verify bounded encoding and fresh-frame admission. Frame pacing checks cover jitter, stalls, and faster input clocks.

Pairing tests also cover wrong-code confirmation, replay/context mismatch, tampered credential ciphertext, expiry, attempt limits, and the stream authorization gate.

To check the installed app's Bonjour registration without using a camera, quit PeerCam and run `open /Applications/PeerCam.app --args --diagnose-pairing`. After five seconds the app reports PASS only if macOS registered its pairing service. Results also appear in the `com.peercam.PeerCam` / `diagnostic` unified log. Reopen normally before sharing.

For a local video-path check, quit PeerCam, then run `open /Applications/PeerCam.app --args --diagnose-camera --diagnose-resolution hd1080` (resolution values: `vga`, `xga`, `hd720`, `hd1080`). This opens only the virtual PeerCam device, sends red/blue test frames with a changing stamp, and reads them back through AVFoundation. The app shows PASS only after observing both colour phases and multiple stamp changes. It stops after ten seconds at most, including permission waits. Diagnostic results are also logged under subsystem `com.peercam.PeerCam`, category `diagnostic`.

Use `--diagnose-camera-codec` to send the generated pattern through hardware H.264 encode/decode before virtual-camera readback, covering the decoded colour-metadata contract. `--diagnose-trust` checks Keychain save/reload/forget from the signed app without logging secrets.

Use `--diagnose-camera-recovery` instead to first establish the sink and force a virtual-device replacement. It requires automatic recovery and then runs the same changing-frame readback, with a twenty-second overall limit. It changes the virtual camera's test name; reconnect to the sender afterward to restore its name and live video. Physical cameras are never opened by these diagnostics.

With the extension enabled, `./scripts/check-sink-authorization.sh` confirms an unrelated executable cannot write to its video stream. The extension validates the running process signature through Security.framework, since DAL clients can report an unknown signing identifier and the sandbox cannot read the containing app's files.

Live camera and Zoom checks require two Macs and an installed camera extension. Camera-extension installation requires the macOS approval flow.

## Implementation

- **Capture:** AVFoundation at the exact selected camera format, up to 1080p30, with deadline-based pacing tolerant of capture jitter. Both previews submit pixel buffers to an AVSampleBufferDisplayLayer with one pending frame, rather than publishing NSImages through the whole SwiftUI view tree. UI counters update once per second. VideoToolbox requires hardware H.264 encoding, scales bitrate from 2.5 Mbps at 720p, disables frame reordering, and emits an IDR at least every 30 encoded frames.
- **Transport:** Network.framework Bonjour service `_peercam3._tcp`, with `includePeerToPeer` on browser/listener/connection and interactive-video traffic priority. Direct mode requires the `awdl0` interface supplied by Bonjour discovery and scopes service resolution to it. TLS 1.2 with a random 128-bit PSK and AES-128-GCM. The random key is released through `_peercam-pair._tcp` after mutual SPAKE2 confirmation, or through `_peercam-resume._tcp` after a saved-device TLS-PSK handshake; a fresh key is generated for each sharing session. No trust-all certificate callback is used.
- **Backpressure:** At most three network frames await decoding acknowledgements, plus one raw submission slot. Admission happens before encoding, so congestion drops raw input without breaking H.264 reference dependencies. Unresponsive connections close after 10 seconds. Preview rendering is coalesced separately from decoding and acknowledgements.
- **Decode:** Hardware H.264, maximum 2 MiB per packet, bounded SPS/PPS and NAL lengths, with dimensions checked against the four allowed modes before decoder creation. Output is IOSurface-backed BGRA. The H.264 stream stays on wire version 2; six-digit pairing uses a separate version 3 handshake.
- **Zoom output:** Modern CoreMediaIO camera system extension with source and sink streams. The app enqueues decoded buffers into the sink; the source publishes them using the receiving Mac's host clock and an image-matched format description that preserves VideoToolbox colour metadata. A missing/stale feed becomes black after two seconds. Authenticated sender metadata updates the device name and output resolution; camera clients may need to reselect it after a change.
- **Authorization:** The extension accepts sink writes only from the containing app signed by the same Apple team. The camera source remains readable by ordinary authorized camera clients.

The App Group supplies the extension namespace. Name and resolution travel as a bounded custom CMIO device property, because the camera daemon runs under a separate system account. This nonsecret setting is writable by local CMIO clients; video sink access remains restricted to the signed PeerCam app. Video moves through the sink stream, and remembered-device secrets are stored only in the containing app’s Keychain. Forgetting closes all connections and rebuilds listeners without the removed key.

## Remove

Use **Camera → Remove Virtual Camera** in PeerCam on the receiving Mac, approve any macOS request, quit PeerCam, then remove the app from Applications. You may need to restart apps that already opened the camera.

## License

PeerCam is available under the [MIT License](LICENSE). The bundled BoringSSL
dependency retains its [upstream license](Vendor/BoringSSL/LICENSE).
