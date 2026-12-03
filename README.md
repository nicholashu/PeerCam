<p align="center">
  <img src="docs/images/peercam-logo.png" width="116" height="116" alt="PeerCam aperture logo">
</p>

<h1 align="center">PeerCam</h1>

<p align="center">Your camera, nearby.</p>

<p align="center">
  <a href="https://github.com/nicholashu/PeerCam/releases/tag/v0.3.0-preview.21">Download preview</a> ·
  <a href="docs/guide.md#build">Build from source</a> ·
  <a href="LICENSE">MIT license</a>
</p>

Use another Mac’s camera as your webcam. Direct Wi-Fi connects two Macs without a shared router. If a direct connection is unavailable, switch to your local network. PeerCam sends encrypted video at up to 1080p and 30 fps, depending on the camera. There are no accounts or relay servers.

<p align="center">
  <img src="docs/images/direct-wifi-demo.jpg" width="760" alt="PeerCam’s Share camera screen with a labeled simulated webcam feed and Direct Wi-Fi callout">
</p>

## Extend your display and use its camera

Use AirPlay to put the call on your second Mac. PeerCam sends that Mac’s camera feed back to the call while you keep chat open on your laptop.

<p align="center">
  <img src="docs/images/airplay-meeting-concept.jpg" width="760" alt="Concept illustration with team chat on the laptop, a video meeting on the extended display, and arrows showing AirPlay and PeerCam camera feed directions.">
</p>

## Try it

| | In-app preview | Full virtual camera |
| --- | --- | --- |
| **Get it** | [Download the preview](https://github.com/nicholashu/PeerCam/releases/tag/v0.3.0-preview.21) | [Build and sign with Xcode](docs/guide.md#build) |
| **Requires** | Apple Silicon and macOS 14 or later | macOS 14 or later and Apple Developer signing |
| **Video output** | Inside PeerCam | Inside PeerCam and in Zoom or other compatible apps |

1. Open PeerCam on both Macs.
2. On the sender, choose **Share camera**, pick a resolution, and click **Start Sharing**.
3. On the receiver, choose **Use camera**, select the sender, and enter its six-digit code.
4. For the full build, approve the camera extension in System Settings. Then select the sending Mac’s camera in your video app. Use your usual microphone.

The full build starts the sending camera when an app opens the virtual camera and stops it when the last app releases it. It can remember paired Macs for future calls.

> [!NOTE]
> The GitHub preview is ad-hoc signed and unnotarized. macOS may block it on first launch. If you see a Keychain warning, use a fresh six-digit code the next time you connect.

See the [build and usage guide](docs/guide.md) for signing, troubleshooting, and diagnostics.

## Direct Wi-Fi benchmark

<img src="docs/images/wifi-benchmark.png" width="700" alt="Observed 95th-percentile round-trip times on one pair of Macs were 14.8 ms over Direct Wi-Fi and 153.9 ms over regular Wi-Fi. Acknowledged frame rates were 30.0 fps over Direct Wi-Fi and 26.0 fps over regular Wi-Fi.">

On one pair of Macs, the 95th-percentile network round trip was **14.8 ms** over Direct Wi-Fi and **153.9 ms** over regular Wi-Fi. Acknowledged frame rates were **30.0 fps** and **26.0 fps**. Each run sent 10 KB synthetic frames for about eight seconds at a 30 fps target, using the same traffic priority. The test measured network transport. Results vary by setup.

## License

PeerCam is released under the [MIT License](LICENSE). BoringSSL retains its [upstream license](Vendor/BoringSSL/LICENSE). See the [privacy policy](docs/privacy.md).
