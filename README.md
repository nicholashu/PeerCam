<p align="center">
  <img src="docs/images/peercam-logo.png" width="116" height="116" alt="PeerCam aperture logo">
</p>

<h1 align="center">PeerCam</h1>

<p align="center">Use another Mac’s camera as your webcam over direct Wi-Fi.</p>

<p align="center">
  <a href="https://github.com/nicholashu/PeerCam/releases/tag/v0.3.0-preview.21">Download preview</a> ·
  <a href="docs/guide.md#build">Build from source</a> ·
  <a href="LICENSE">MIT license</a>
</p>

PeerCam streams encrypted video over Apple’s peer-to-peer Wi-Fi link, so the two Macs can connect without joining the same Wi-Fi network. Use the camera on an iMac across the room, or put a spare Mac to work as a second angle. If a direct link is unavailable, use your local network. With the signed camera extension installed on the receiving Mac, the feed appears under the sending Mac’s name in Zoom and other apps that support macOS camera extensions.

<p align="center">
  <img src="docs/images/direct-wifi-demo.jpg" width="760" alt="PeerCam’s Share camera screen with a labeled simulated webcam feed and Direct Wi-Fi callout">
</p>

## Extend your display and use its camera

Use AirPlay to extend your desktop onto a second Mac. PeerCam sends that Mac’s built-in camera feed back to your call, so you can keep the meeting on the larger display and chat open on the laptop.

<p align="center">
  <img src="docs/images/airplay-meeting-concept.jpg" width="760" alt="Concept illustration with team chat on the laptop, a video meeting on the extended display, and arrows showing AirPlay and PeerCam camera feed directions.">
</p>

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
- Pairs with a six-digit code and streams directly between the two Macs. There are no app accounts or relay servers.
- In the full build, starts physical capture when an app opens the virtual camera and stops capture when the last app releases it.
- Shares video only. Keep using your usual microphone.

The [build and usage guide](docs/guide.md) covers signing, camera extension approval, troubleshooting, diagnostics, and the streaming architecture.

## Direct Wi-Fi benchmark

<img src="docs/images/wifi-benchmark.png" width="700" alt="Observed 95th-percentile round-trip times on one pair of Macs were 14.8 ms over Direct Wi-Fi and 153.9 ms over regular Wi-Fi. Acknowledged frame rates were 30.0 fps over Direct Wi-Fi and 26.0 fps over regular Wi-Fi.">

Both runs used encrypted transport, the same interactive-video traffic priority, and 10 KB synthetic frames at a target of 30 fps. The observed sender acknowledgement rates were 30 fps on Direct Wi-Fi and 26 fps on regular Wi-Fi. Each run lasted about eight seconds on one pair of Macs. These results measure the transport only. Actual performance varies with the Macs, network, and radio conditions.

## License

PeerCam is available under the [MIT License](LICENSE). The bundled BoringSSL dependency retains its [upstream license](Vendor/BoringSSL/LICENSE).
