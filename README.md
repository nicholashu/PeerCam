<p align="center">
  <img src="docs/images/peercam-logo.png" width="116" height="116" alt="PeerCam aperture logo">
</p>

<h1 align="center">PeerCam</h1>

<p align="center">Use another Mac’s camera as your webcam.</p>

<p align="center">
  <a href="https://github.com/nicholashu/PeerCam/releases/tag/v0.3.0-preview.21">Download preview</a> ·
  <a href="docs/guide.md#build">Build from source</a> ·
  <a href="LICENSE">MIT license</a>
</p>

PeerCam sends video from one Mac to another over an encrypted connection. Use the camera on an iMac across the room, or put a spare Mac to work as a second angle. With the signed camera extension installed on the receiving Mac, the feed appears under the sending Mac’s name in Zoom and other apps that support macOS camera extensions.

<p align="center">
  <img src="docs/images/share-camera.png" width="760" alt="PeerCam’s Share camera screen with camera and resolution controls and the camera off">
</p>

<p align="center"><sub>Share camera screen in the full macOS build.</sub></p>

## Try it

| | In-app preview | Full virtual camera |
| --- | --- | --- |
| **Get it** | [Download from GitHub](https://github.com/nicholashu/PeerCam/releases/tag/v0.3.0-preview.21) | [Build and sign with Xcode](docs/guide.md#build) |
| **Requires** | Apple Silicon, macOS 14 or later | macOS 14 or later and Apple Developer signing for the extension |
| **Video output** | Inside PeerCam | Inside PeerCam and in compatible camera apps |

> [!NOTE]
> **Preview pairing:** The ad-hoc preview can show “Paired devices could not be saved in Keychain.” If it does, use a fresh six-digit code the next time you connect. Saved pairing requires access to the macOS Keychain.

The preview is ad-hoc signed and unnotarized. macOS may block it on first launch.

1. Open PeerCam on both Macs.
2. On the sender, select **Share camera**, choose a resolution, and click **Start Sharing**.
3. On the receiver, select **Use camera**, choose the sender, and enter its six-digit code.

## What it does

- Streams up to 1080p at 30 fps, depending on the sending camera.
- Pairs with a six-digit code and sends video over encrypted local-network or direct Wi-Fi connections. There are no app accounts or relay servers.
- In the full build, starts physical capture when an app opens the virtual camera and stops capture when the last app releases it.
- Shares video only. Keep using your usual microphone.

The [build and usage guide](docs/guide.md) covers signing, camera extension approval, troubleshooting, diagnostics, and the streaming architecture.

## License

PeerCam is available under the [MIT License](LICENSE). The bundled BoringSSL dependency retains its [upstream license](Vendor/BoringSSL/LICENSE).
