import AppKit
import SwiftUI
#if SWIFT_PACKAGE
import PeerCamCore
#endif

/// Fixed geometry. The status line, frame counter and pairing key all change
/// while connected, and a self-sizing column makes the layout twitch when they do.
private let sidebarWidth: CGFloat = 320
private let mainWindowID = "peercam-main"

@main
struct PeerCamApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        Window("PeerCam", id: mainWindowID) {
            ContentView(model: model)
                .frame(minWidth: 820, minHeight: 740)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.stop() }
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appTermination) {
                Button("Quit PeerCam") {
                    model.stop()
                    NSApp.terminate(nil)
                }.keyboardShortcut("q")
            }
            CommandMenu("Camera") {
                Button("Stop Camera and Disconnect") { model.stop() }.keyboardShortcut(".")
                Button("Remove Virtual Camera…") { model.virtualCamera.deactivate() }
            }
        }

        // Shares the window's model, so closing the window only hides the UI:
        // sharing and receiving keep running while the menu item is up.
        MenuBarExtra {
            MenuContent(model: model)
        } label: {
            Image(systemName: model.sharing || model.connecting ? "video.fill" : "video")
                .accessibilityLabel("PeerCam")
                // The status item is mounted for the whole app lifetime, so this
                // observer still fires when the window has been closed.
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in model.stop() }
        }
    }
}

private struct MenuContent: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    private var modeTitle: String {
        model.mode == 0 ? "Sharing this Mac’s camera" : "Using another Mac’s camera"
    }

    private var stateTitle: String {
        if model.mode == 0 { return model.sharing ? (model.senderConnected ? (model.capture.isRunning ? "Sharing" : "Connected · camera off") : "Ready to pair") : "Not sharing" }
        return model.connecting ? "Connected" : "Not connected"
    }

    var body: some View {
        Text(modeTitle)
        Text(stateTitle).foregroundStyle(.secondary)
        Divider()
        Button("Open PeerCam") {
            openWindow(id: mainWindowID)
            NSApp.activate()
        }
        Button(model.mode == 0 ? "Stop Sharing" : "Disconnect") { model.stop() }
        Divider()
        Button("Quit PeerCam") {
            model.stop()
            NSApp.terminate(nil)
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 10) {
                    Image(systemName: "camera.aperture").font(.system(size: 30)).foregroundStyle(.mint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("PeerCam").font(.title2.weight(.bold))
                        Text("Your camera, nearby.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    // Drawn outside the picker so the native label can never wrap
                    // against the segmented control's intrinsic width.
                    Text("This Mac")
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Picker("This Mac", selection: $model.mode) {
                        Text("Share camera").tag(0)
                        Text("Use camera").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: model.mode) { _, _ in model.changeMode() }
                }
                if model.mode == 0 { senderControls } else { receiverControls }
                if !model.trustedDevices.isEmpty {
                    Menu("Paired Macs", systemImage: "checkmark.shield") {
                        ForEach(model.trustedDevices, id: \.pairID) { device in
                            Button("Forget \(device.peerName)") { model.forgetDevice(device) }
                        }
                    }
                }
                if let warning = model.trustWarning {
                    Text(warning).font(.caption).foregroundStyle(.orange)
                }
                Spacer(minLength: 12)
                Label("Encrypted · Mac-to-Mac", systemImage: "lock.shield").font(.caption).foregroundStyle(.secondary)
                Text("Keep Wi-Fi on and both Macs awake. A shared Wi-Fi network is optional.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(26).frame(width: sidebarWidth).background(.background.secondary)
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.mode == 0 ? "Share this camera" : "Your iMac, in Zoom")
                            .font(.title.weight(.semibold))
                            .lineLimit(1)
                        Text(model.mode == 0 ? "Connect from PeerCam on your other Mac." : "Select \(model.remoteCameraName) in Zoom’s camera menu.")
                            .foregroundStyle(.secondary)
                            .lineLimit(2, reservesSpace: true)
                    }
                    Spacer()
                }
                ZStack {
                    RoundedRectangle(cornerRadius: 18).fill(Color.black.opacity(0.9))
                    if model.mode == 0 {
                        // Capture preview: the layer draws frames itself, so this
                        // branch never rebuilds with camera state.
                        VideoPreviewView(store: model.capture.preview)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                    } else {
                        VideoPreviewView(store: model.preview)
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                    }
                    if model.mode == 0 ? model.capture.isRunning == false : model.hasReceivedFeed == false {
                        VStack(spacing: 14) {
                            Image(systemName: "video.slash").font(.system(size: 38, weight: .light))
                            Text(model.mode == 0 ? "Your camera is off" : (model.connecting ? "Camera is off until an app uses it" : "Waiting for a camera")).font(.headline)
                        }
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                    }
                }.aspectRatio(16 / 9, contentMode: .fit)
                HStack(alignment: .top, spacing: 9) {
                    Circle().fill(model.capture.isRunning || model.hasReceivedFeed ? Color.mint : Color.secondary).frame(width: 8, height: 8).padding(.top, 5)
                    // Reserved height: status text changes length constantly and
                    // must not push the video block or the footer around. The
                    // full message stays reachable by selection and tooltip.
                    Text(model.status).font(.callout).textSelection(.enabled)
                        .lineLimit(3, reservesSpace: true)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .help(model.status)
                }
                if model.mode == 1 {
                    Divider()
                    Label(model.virtualCamera.status, systemImage: "web.camera").font(.callout).foregroundStyle(.secondary)
                    if model.isPreviewBuild {
                        Text("Preview build: streaming works here. Zoom output needs a developer-signed camera extension.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                Spacer()
                HStack {
                    Text("\((model.mode == 0 ? model.capture.selectedResolution : model.activeResolution).label) · 30 fps").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    if model.mode == 1, model.receivedFrames > 0 {
                        Text(String(format: "%.0f fps · %d frames", model.receivedFPS, model.receivedFrames))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .frame(minWidth: 170, alignment: .trailing)
                    }
                }.frame(height: 18, alignment: .center)
            }.padding(30)
        }
    }

    private var senderControls: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("CAMERA").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Picker("Camera", selection: Binding(get: { model.capture.selectedDeviceID }, set: { model.capture.selectedDeviceID = $0 })) {
                Text("Choose a camera").tag(String?.none)
                ForEach(model.capture.devices) { device in Text(device.name).tag(Optional(device.id)) }
            }
            .labelsHidden()
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .disabled(model.sharing)
            Button("Refresh cameras", systemImage: "arrow.clockwise") { model.capture.refreshDevices() }.buttonStyle(.link).disabled(model.sharing)
            Text("RESOLUTION").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Picker("Resolution", selection: Binding(get: { model.capture.selectedResolution }, set: { model.capture.selectedResolution = $0 })) {
                ForEach(model.capture.availableResolutions) { resolution in Text(resolution.label).tag(resolution) }
            }.labelsHidden().disabled(model.sharing)
            if model.sharing && !model.pairingCode.isEmpty {
                Text("PAIRING CODE").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 10)
                Text(model.pairingCode).font(.system(size: 24, weight: .medium, design: .monospaced)).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                HStack {
                    Button("Copy code", systemImage: "doc.on.doc") { model.copyCode() }
                    Button("New code") { model.newCode() }.disabled(model.senderConnected)
                }
                Text("Enter this code on your other Mac to pair for the first time.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !model.sharing {
                Text("Start sharing to pair a new Mac or reconnect a paired Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(model.sharing ? "Stop Sharing" : "Start Sharing", systemImage: model.sharing ? "stop.fill" : "video.fill") {
                if model.sharing { model.stop() } else { model.startSharing() }
            }.buttonStyle(.borderedProminent).tint(.mint).controlSize(.large)
                .disabled(!model.sharing && (model.capture.selectedDeviceID == nil || model.capture.availableResolutions.isEmpty))
        }
        // Both modes occupy the same slot, so switching never nudges the
        // window: one stable area instead of two differently sized stacks.
        .frame(maxWidth: .infinity, minHeight: 420, alignment: .topLeading)
    }

    private var receiverControls: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("NEARBY CAMERAS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if model.peers.isEmpty {
                Text("Start sharing on your iMac to see it here.").font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Picker("Camera", selection: $model.selectedPeer) {
                    Text("Choose a Mac").tag(String?.none)
                    ForEach(model.peers) { peer in Text(peer.name).tag(Optional(peer.id)) }
                }
                .labelsHidden()
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if model.selectedPeerIsTrusted && !model.pairAgainWithCode {
                Label("Paired Mac · no code needed", systemImage: "checkmark.shield")
                    .font(.callout).padding(.top, 10)
                Button("Pair again with code") { model.pairAgainWithCode = true }
                    .buttonStyle(.link).disabled(model.connecting)
            } else {
                Text("PAIRING CODE").font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.top, 10)
                SecureField("6-digit code from your iMac", text: $model.receiverCode)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: .infinity)
            }
            Toggle("Direct Wi-Fi (peer-to-peer)", isOn: $model.useDirectWiFi).disabled(model.connecting)
                .help("Connect through the discovered direct Wi-Fi link. Turn off to let macOS choose your network.")
            Button(model.connecting ? "Disconnect" : "Connect", systemImage: "link") {
                if model.connecting { model.changeMode() } else { model.connect() }
            }.buttonStyle(.borderedProminent).tint(.mint).controlSize(.large)
                .disabled(!model.connecting && (model.selectedPeer == nil ||
                    ((!model.selectedPeerIsTrusted || model.pairAgainWithCode) && model.receiverCode.isEmpty)))
            Divider().padding(.vertical, 6)
            Text("ZOOM CAMERA").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Button("Enable PeerCam Camera", systemImage: "web.camera") { model.enableCamera() }
            Text("Enable once on this Mac, then approve PeerCam in System Settings → General → Login Items & Extensions → Camera Extensions.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 420, alignment: .topLeading)
    }
}
