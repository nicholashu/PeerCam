import AppKit
import Combine
import os
import CoreVideo
#if SWIFT_PACKAGE
import PeerCamCore
#endif

final class AppModel: ObservableObject {
    @Published var mode = 0
    @Published var pairingCode = ""
    @Published var receiverCode = ""
    @Published var peers: [CameraPeer] = []
    @Published var selectedPeer: String? {
        didSet {
            guard !mergingPeers, selectedPeer != oldValue else { return }
            cancelReceiverRecovery()
        }
    }
    @Published var status = "Choose how to use this Mac"
    @Published var sharing = false
    @Published var connecting = false
    @Published private(set) var senderConnected = false
    @Published var useDirectWiFi = true
    @Published var activeResolution: VideoResolution = .hd720
    @Published var remoteCameraName = "your Mac’s camera"
    /// Drives the placeholder only. Frames themselves go to the display layer.
    @Published var hasReceivedFeed = false
    @Published var receivedFrames = 0
    @Published var receivedFPS = 0.0
    let capture = CameraCapture()
    /// Receiver-side preview store. Not observed: a camera frame must never
    /// publish through `ObservableObject`.
    let preview = VideoPreview()
    let virtualCamera = VirtualCameraBridge()
    private let transport: PeerTransport
    private let pairing: PairingService
    private let trustStore: PairingTrustStore?
    private let reconnect: TrustedReconnectService?
    @Published private(set) var trustedDevices: [TrustedDevice] = []
    @Published private(set) var trustWarning: String?
    @Published var pairAgainWithCode = false
    private var codePeers: [CameraPeer] = []
    private var resumePeers: [CameraPeer] = []
    private var pendingVideoSession: UUID?
    private var subscriptions = Set<AnyCancellable>()
    private let encoder = H264Encoder()
    private let decoder = H264Decoder()
    private let presentationLock = NSLock()
    private(set) var sessionID = UUID()
    private var mergingPeers = false
    private var receiverPeerID: UUID?
    private var receiverConnectionRequested = false
    private var recoveryPeerID: UUID?
    private var recovering = false
    private var recoveryInFlight = false
    private var recoveryAttempts = 0
    private var nextRecoveryUptime: TimeInterval = 0
    private var decodedFrames = 0
    /// Uptime of the most recent decoded arrival. Written on the transport queue
    /// and read by the 1s timer, so staleness is measured at the decoder rather
    /// than at whatever moment SwiftUI last repainted.
    private var lastDecodedUptime: TimeInterval?
    /// Guards the one-shot empty -> live notification. Held under the same lock
    /// as the session check so a slow main queue cannot cause one main-queue
    /// block per frame.
    private var feedSignalled = false
    private var lastCount = 0
    private var lastRateTime = Date()
    private var staleTimer: AnyCancellable?
    private var lastReceiverMetricsUptime = ProcessInfo.processInfo.systemUptime
    private var receiverWindowFrames = 0
    private var diagnostics: CameraDiagnostics?
    private var pairingDiagnostic: PairingService?
    var isPreviewBuild: Bool { Bundle.main.object(forInfoDictionaryKey: "PeerCamPreviewOnly") as? Bool ?? false }

    init(transport: PeerTransport = PeerTransport(), trustStore suppliedStore: PairingTrustStore? = nil,
         reconnect suppliedReconnect: TrustedReconnectService? = nil) {
        self.transport = transport
        let store: PairingTrustStore?
        if let suppliedStore { store = suppliedStore }
        else {
            do { store = try KeychainTrustStore() }
            catch { store = nil; trustWarning = error.localizedDescription }
        }
        trustStore = store
        pairing = PairingService(trustStore: store, localName: Host.current().localizedName ?? "Mac")
        reconnect = suppliedReconnect ?? store.map { TrustedReconnectService(trustStore: $0) }
        refreshTrustedDevices()
        capture.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        virtualCamera.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        transport.onStatus = { [weak self] message, session in DispatchQueue.main.async {
            guard self?.sessionID == session else { return }
            self?.status = message
            if self?.mode == 1, message.hasPrefix("Connecting") || message.hasPrefix("Connected") {
                self?.connecting = true
            }
        } }
        pairing.onPeers = { [weak self] peers, session in DispatchQueue.main.async {
            guard self?.sessionID == session else { return }
            self?.codePeers = peers
            self?.mergePeers()
        } }
        pairing.onStatus = { [weak self] message, session in DispatchQueue.main.async {
            guard let self, self.sessionID == session else { return }
            self.status = message
            // Pairing completion starts video separately. An unsuccessful attempt
            // must leave the Connect button available for an explicit retry.
            if self.mode == 1, message != "Paired" { self.connecting = false }
        } }
        pairing.onTrustChanged = { [weak self] in DispatchQueue.main.async {
            self?.refreshTrustedDevices()
            self?.mergePeers()
        } }
        reconnect?.onPeers = { [weak self] peers, session in DispatchQueue.main.async {
            guard let self, self.sessionID == session else { return }
            self.resumePeers = peers
            self.mergePeers()
        } }
        reconnect?.onStatus = { [weak self] message, session in DispatchQueue.main.async {
            guard let self, self.sessionID == session else { return }
            self.status = message
            if self.mode == 1 {
                self.recoveryInFlight = false
                self.connecting = self.recovering
            }
        } }
        reconnect?.onSenderPaired = { [weak self] session in
            self?.authorizeSender(session) ?? false
        }
        pairing.onSenderPaired = { [weak self] session in
            self?.authorizeSender(session) ?? false
        }
        let paired: (PairingCredentials, CameraPeer, UUID) -> Void = { [weak self] credentials, peer, session in
            DispatchQueue.main.async { self?.receiveCredentials(credentials, peer: peer, session: session) }
        }
        pairing.onReceiverPaired = paired
        reconnect?.onReceiverPaired = paired
        transport.onDisconnect = { [weak self] session in DispatchQueue.main.async {
            guard self?.sessionID == session else { return }
            guard let self else { return }
            self.senderConnected = false
            self.preview.clear()
            self.hasReceivedFeed = false
            self.presentationLock.lock()
            self.feedSignalled = false
            self.presentationLock.unlock()
            self.virtualCamera.stop()
            if self.mode == 0 {
                self.capture.stop()
                if self.sharing { self.stop(); self.startSharing() }
            }
            self.connecting = false
            if self.mode == 1, self.recoveryPeerID != nil {
                self.recovering = true
                self.recoveryInFlight = false
                self.nextRecoveryUptime = max(self.nextRecoveryUptime, ProcessInfo.processInfo.systemUptime + 1)
                self.beginOperation()
                self.resumePeers = []
                self.codePeers = []
                self.browseCameras()
                self.connecting = true
                self.status = "Waiting to reconnect to your paired Mac…"
            }
        } }
        transport.onSharingFailure = { [weak self] message, session in DispatchQueue.main.async {
            guard self?.sessionID == session else { return }
            self?.capture.stop()
            self?.pairing.stop()
            self?.reconnect?.stop()
            self?.pairingCode = ""
            self?.sharing = false
            self?.status = message
        } }
        transport.onStreamReset = { [weak self] in
            guard let self else { return }
            self.encoder.reset()
            self.decoder.reset()
            self.presentationLock.lock()
            self.decodedFrames = 0
            self.lastDecodedUptime = nil
            self.feedSignalled = false
            self.preview.clear()
            self.presentationLock.unlock()
        }
        transport.onConnectionReady = { [weak self] session in
            self?.encoder.reset()
            self?.decoder.reset()
            DispatchQueue.main.async {
                guard let self, self.sessionID == session else { return }
                if self.mode == 1 {
                    self.refreshTrustedDevices()
                    if let peerID = self.receiverPeerID,
                       self.trustedDevices.contains(where: { $0.peerID == peerID }) {
                        self.recoveryPeerID = peerID
                        self.recovering = false
                        self.recoveryInFlight = false
                        self.recoveryAttempts = 0
                        self.nextRecoveryUptime = 0
                    }
                    return
                }
                guard self.sharing else { return }
                self.senderConnected = true
                self.pairingCode = ""
                self.pendingVideoSession = nil
                self.pairing.stop()
                self.reconnect?.stop()

            }
        }
        transport.onCaptureDemand = { [weak self] active, session in DispatchQueue.main.async {
            guard let self else { return }
            Logger(subsystem: "com.peercam.PeerCam", category: "demand").notice("Capture demand \(active) current=\(self.sessionID == session) mode=\(self.mode) sharing=\(self.sharing)")
            guard self.sessionID == session, self.mode == 0, self.sharing else { return }
            if active {
                let resolution = self.activeResolution
                self.capture.start { [weak self] buffer in
                    guard let self else { return }
                    self.transport.sendFrame { try self.encoder.encode(buffer, resolution: resolution) }
                }
            } else { self.capture.stop() }
        } }
        transport.onFrame = { [weak self] packet, session in
            guard let self else { return }
            let buffer = try self.decoder.decode(packet)
            let arrival = ProcessInfo.processInfo.systemUptime
            self.presentationLock.lock()
            let current = self.sessionID == session
            // Capture the preview generation under the same lock as the session
            // check: a stop() or reset that lands after this point bumps the
            // generation, so this frame drains to nothing instead of replaying.
            let previewToken = current ? self.preview.currentGeneration : 0
            if current { self.virtualCamera.send(buffer) }
            var announceFeed = false
            if current {
                self.decodedFrames += 1
                self.lastDecodedUptime = arrival
                self.receiverWindowFrames += 1
                if self.feedSignalled == false {
                    self.feedSignalled = true
                    announceFeed = true
                }
            }
            self.presentationLock.unlock()
            if current {
                self.preview.submit(buffer, token: previewToken)
                if announceFeed { self.publishFeedReceived(session: session) }
            }
            self.recordReceiverMetrics()
            // ACK follows decoding, independently of SwiftUI rendering.
        }
        capture.onRecoverableError = { [weak self] in
            guard let self, self.mode == 0, self.sharing else { return }
            self.stop()
            self.startSharing()
        }
        capture.$errorMessage.compactMap { $0 }.sink { [weak self] error in
            guard let self else { return }
            self.transport.stop()
            self.pairing.stop()
            self.reconnect?.stop()
            self.sharing = false
            self.pairingCode = ""
            self.status = error
        }.store(in: &subscriptions)
        staleTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self else { return }
            self.retryReceiverIfReady()
            if self.mode == 1, self.connecting {
                self.virtualCamera.refreshConfiguration()
                self.transport.setCaptureDemand(self.virtualCamera.isCameraInUse())
            }
            let now = Date()
            let elapsed = max(0.001, now.timeIntervalSince(self.lastRateTime))
            self.presentationLock.lock()
            let frames = self.decodedFrames
            self.presentationLock.unlock()
            self.receivedFrames = frames
            self.receivedFPS = Double(max(0, frames - self.lastCount)) / elapsed
            self.lastCount = frames
            self.lastRateTime = now
            self.presentationLock.lock()
            let stale = self.hasReceivedFeed && self.lastDecodedUptime.map {
                ProcessInfo.processInfo.systemUptime - $0 > 2
            } == true
            if stale {
                self.feedSignalled = false
                self.lastDecodedUptime = nil
                self.preview.clear()
            }
            self.presentationLock.unlock()
            if stale { self.hasReceivedFeed = false }
            // The extension blanks stale video itself. Do not stop a healthy
            // sink just because a presentation timer raced with a new arrival.
        }
        capture.refreshDevices()
        if CommandLine.arguments.contains("--diagnose-trust") {
            do {
                try KeychainTrustStore.diagnose()
                status = "PASS Keychain paired-device save, reload and forget"
            } catch { status = "FAIL Keychain persistence: " + error.localizedDescription }
            Logger(subsystem: "com.peercam.PeerCam", category: "diagnostic").notice("\(self.status, privacy: .public)")
        }
        if CommandLine.arguments.contains("--diagnose-pairing") {
            DispatchQueue.main.async { [weak self] in self?.diagnosePairing() }
        }
        if CommandLine.arguments.contains("--diagnose-camera") || CommandLine.arguments.contains("--diagnose-camera-recovery") || CommandLine.arguments.contains("--diagnose-camera-codec") {
            mode = 1
            DispatchQueue.main.async { [weak self] in self?.diagnoseCamera() }
        }
        if CommandLine.arguments.contains("--activate-camera") {
            mode = 1
            browseCameras()
            DispatchQueue.main.async { [weak self] in
                self?.enableCamera()
            }
        }
    }

    private func invalidatePresentation() {
        preview.clear()
    }

    /// Publishes only on the empty -> live transition, which is claimed under
    /// the presentation lock before any main-queue hop. Per-frame state changes
    /// would rebuild the whole view tree for every camera frame.
    private func publishFeedReceived(session: UUID) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.hasReceivedFeed == false, self.mode == 1 else { return }
            self.presentationLock.lock()
            let current = self.sessionID == session && self.feedSignalled && self.lastDecodedUptime != nil
            self.presentationLock.unlock()
            guard current else { return }
            self.hasReceivedFeed = true
            self.connecting = true
        }
    }

    /// One bounded line every three seconds: counts only, never keys or pixels.
    private func recordReceiverMetrics() {
        let now = ProcessInfo.processInfo.systemUptime
        presentationLock.lock()
        let elapsed = now - lastReceiverMetricsUptime
        guard elapsed >= 3 else { presentationLock.unlock(); return }
        let window = receiverWindowFrames
        receiverWindowFrames = 0
        lastReceiverMetricsUptime = now
        presentationLock.unlock()
        let stats = preview.snapshot()
        Logger(subsystem: "com.peercam.PeerCam", category: "performance").info(
            """
            receiver window=\(elapsed) decoded=\(window) preview_submitted=\(stats.submitted) \
            preview_displayed=\(stats.displayed) preview_dropped=\(stats.dropped) \
            preview_replaced=\(stats.replaced)
            """)
    }

    @discardableResult
    private func beginOperation() -> UUID {
        presentationLock.lock()
        sessionID = UUID()
        let session = sessionID
        decodedFrames = 0
        receiverWindowFrames = 0
        lastReceiverMetricsUptime = ProcessInfo.processInfo.systemUptime
        feedSignalled = false
        lastDecodedUptime = nil
        preview.clear()
        presentationLock.unlock()
        return session
    }

    func changeMode() {
        stop()
        if mode == 1 { browseCameras(); status = "Looking for nearby cameras…" }
        else { status = "Ready to share this Mac’s camera" }
    }
    /// Exercises Bonjour registration from the real signed/sandboxed app.
    /// No physical camera starts, no stream key is released, and no secrets log.
    private func diagnosePairing() {
        let diagnostic = PairingService(ttl: 15)
        pairingDiagnostic = diagnostic
        var finished = false
        var advertised = false
        let finish: (String) -> Void = { [weak self, weak diagnostic] result in
            guard !finished else { return }
            finished = true
            self?.status = result
            Logger(subsystem: "com.peercam.PeerCam", category: "diagnostic").notice("\(result, privacy: .public)")
            diagnostic?.stop()
            self?.pairingDiagnostic = nil
        }
        diagnostic.onAdvertising = { _ in DispatchQueue.main.async { advertised = true } }
        diagnostic.onStatus = { message, _ in DispatchQueue.main.async {
            if message != "Starting pairing…" && message != "Ready for pairing" { finish("FAIL pairing registration: " + message) }
        } }
        do {
            let credentials = try PairingCredentials(streamKey: WireProtocol.generateKey(),
                streamServiceName: UUID().uuidString, cameraName: "PeerCam registration check", resolution: .hd720)
            try diagnostic.listen(code: PairingCode.generate(), credentials: credentials, session: UUID())
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                finish(advertised ? "PASS pairing Bonjour service registered" : "FAIL pairing Bonjour registration timed out")
            }
        } catch { finish("FAIL pairing listener setup") }
    }

    private func diagnoseCamera() {
        status = "Testing the virtual camera with a changing pattern…"
        let arguments = CommandLine.arguments
        let resolution: VideoResolution
        if let index = arguments.firstIndex(of: "--diagnose-resolution"), arguments.indices.contains(index + 1),
           let requested = VideoResolution(rawValue: arguments[index + 1]) { resolution = requested }
        else { resolution = .hd720 }
        let diagnostic = CameraDiagnostics(resolution: resolution,
            exerciseRecovery: arguments.contains("--diagnose-camera-recovery"),
            exerciseCodec: arguments.contains("--diagnose-camera-codec"))
        diagnostics = diagnostic
        diagnostic.run(bridge: virtualCamera) { [weak self] result in
            self?.status = result
            Logger(subsystem: "com.peercam.PeerCam", category: "diagnostic").notice("\(result, privacy: .public)")
            if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
                let directory = support.appendingPathComponent("PeerCam")
                try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try? result.write(to: directory.appendingPathComponent("diagnostic.txt"), atomically: true, encoding: .utf8)
            }
            self?.diagnostics = nil
        }
    }
    func startSharing() {
        guard capture.availableResolutions.contains(capture.selectedResolution) else {
            status = "Choose an available camera resolution first."
            return
        }
        do {
            pairingCode = try PairingCode.generate()
            let credentials = try PairingCredentials(
                streamKey: try WireProtocol.generateKey(),
                streamServiceName: UUID().uuidString,
                cameraName: Host.current().localizedName ?? "Mac camera",
                resolution: capture.selectedResolution
            )
            let session = beginOperation()
            activeResolution = capture.selectedResolution
            try transport.listen(key: credentials.streamKey, name: credentials.streamServiceName, session: session, requirePairing: true)
            try pairing.listen(code: pairingCode, credentials: credentials, session: session)
            try reconnect?.listen(credentials: credentials, session: session)
            sharing = true
            status = "Ready to pair. Enter this code on your other Mac."
        } catch {
            transport.stop(); pairing.stop(); reconnect?.stop(); sharing = false
            pairingCode = ""
            status = error.localizedDescription
        }
    }
    func connect() {
        guard let peer = peers.first(where: { $0.id == selectedPeer }) else { return }
        cancelReceiverRecovery()
        receiverConnectionRequested = true
        receiverPeerID = peer.deviceID
        do {
            if useDirectWiFi && peer.directInterface == nil { throw PeerCamError.directUnavailable }
            if selectedPeerIsTrusted && !pairAgainWithCode {
                guard let peerID = peer.deviceID,
                      let resumePeer = resumePeers.first(where: { $0.deviceID == peerID }),
                      let reconnect else {
                    status = "Start sharing on your paired Mac, or choose Pair again with code."
                    return
                }
                try reconnect.connect(to: resumePeer, direct: useDirectWiFi, session: beginOperation())
            } else {
                let code = try PairingCode.validate(receiverCode)
                let codePeer = codePeers.first { $0.deviceID != nil && $0.deviceID == peer.deviceID } ?? peer
                try pairing.pair(with: codePeer, code: code, direct: useDirectWiFi, session: beginOperation())
            }
            connecting = true
            browseCameras()
            receivedFrames = 0
        } catch { status = error.localizedDescription }
    }
    func stop() {
        receiverConnectionRequested = false
        recoveryPeerID = nil
        receiverPeerID = nil
        recovering = false
        recoveryInFlight = false
        recoveryAttempts = 0
        diagnostics?.cancel()
        pairingDiagnostic?.stop()
        pairingDiagnostic = nil
        pendingVideoSession = nil
        beginOperation()
        peers = []
        codePeers = []
        resumePeers = []
        pairAgainWithCode = false
        receivedFPS = 0
        lastCount = 0
        capture.stop()
        pairing.stop()
        reconnect?.stop()
        transport.stop()
        virtualCamera.stop()
        sharing = false
        senderConnected = false
        pairingCode = ""
        connecting = false
        hasReceivedFeed = false
        status = "Stopped"
    }
    var selectedPeerIsTrusted: Bool {
        guard let id = peers.first(where: { $0.id == selectedPeer })?.deviceID else { return false }
        return trustedDevices.contains { $0.peerID == id }
    }

    private func refreshTrustedDevices() {
        do { trustedDevices = try trustStore?.allRecords().sorted { $0.peerName < $1.peerName } ?? [] }
        catch { trustWarning = error.localizedDescription }
    }

    private func browseCameras() {
        pairing.browse(session: sessionID)
        reconnect?.browse(session: sessionID)
    }

    private func authorizeSender(_ session: UUID) -> Bool {
        guard transport.authorizePairing(session: session) else { return false }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.sessionID == session, self.sharing else { return }
            self.pendingVideoSession = session
            // A failed credential write, Keychain save, or abandoned reconnect
            // must not leave the single-use authorization gate stuck forever.
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, self.sessionID == session, self.sharing,
                      self.pendingVideoSession == session else { return }
                self.stop()
                self.startSharing()
            }
        }
        return true
    }

    private func mergePeers() {
        mergingPeers = true
        defer { mergingPeers = false }
        let selectedDevice = peers.first(where: { $0.id == selectedPeer })?.deviceID
        let remembered = Set(trustedDevices.map(\.peerID))
        var combined = codePeers
        for peer in resumePeers where peer.deviceID.map(remembered.contains) == true {
            combined.removeAll { $0.deviceID == peer.deviceID }
            combined.append(peer)
        }
        peers = combined.sorted { $0.name < $1.name }
        if let selectedDevice, let peer = peers.first(where: { $0.deviceID == selectedDevice }) {
            selectedPeer = peer.id
        } else if !peers.contains(where: { $0.id == selectedPeer }) {
            selectedPeer = nil
        }
        if selectedPeer == nil,
           let saved = UserDefaults.standard.string(forKey: "lastCameraDeviceID").flatMap(UUID.init(uuidString:)),
           let peer = peers.first(where: { $0.deviceID == saved }) { selectedPeer = peer.id }
    }

    private func receiveCredentials(_ credentials: PairingCredentials, peer: CameraPeer, session: UUID) {
        guard sessionID == session else { return }
        receiverPeerID = credentials.trustedDevice?.peerID ?? peer.deviceID
        do {
            try virtualCamera.configure(cameraName: credentials.cameraName, resolution: credentials.resolution)
            remoteCameraName = credentials.cameraName
            activeResolution = credentials.resolution
            try transport.connect(to: peer, key: credentials.streamKey, session: session, direct: useDirectWiFi)
            connecting = true
            receiverCode = ""
            pairAgainWithCode = false
            refreshTrustedDevices()
            if let id = credentials.trustedDevice?.peerID ?? peer.deviceID {
                UserDefaults.standard.set(id.uuidString, forKey: "lastCameraDeviceID")
            }
        } catch {
            status = error.localizedDescription
            recoveryInFlight = false
            connecting = recovering
        }
    }

    private func cancelReceiverRecovery() {
        let hadReceiverIntent = receiverConnectionRequested || recovering || receiverPeerID != nil
        receiverConnectionRequested = false
        recoveryPeerID = nil
        receiverPeerID = nil
        recovering = false
        recoveryInFlight = false
        recoveryAttempts = 0
        if hadReceiverIntent {
            beginOperation()
            pairing.stop()
            reconnect?.stop()
            transport.stop()
            virtualCamera.stop()
            hasReceivedFeed = false
            receivedFrames = 0
            receivedFPS = 0
            lastCount = 0
            browseCameras()
            connecting = false
            status = "Disconnected"
        }
    }

    private func retryReceiverIfReady() {
        guard mode == 1, recovering, !recoveryInFlight,
              let peerID = recoveryPeerID,
              ProcessInfo.processInfo.systemUptime >= nextRecoveryUptime else { return }
        refreshTrustedDevices()
        guard trustedDevices.contains(where: { $0.peerID == peerID }) else {
            cancelReceiverRecovery()
            status = "Pair this Mac again to reconnect."
            return
        }
        guard let peer = resumePeers.first(where: {
            $0.deviceID == peerID && (!useDirectWiFi || $0.directInterface != nil)
        }), let reconnect else { return }
        recoveryInFlight = true
        recoveryAttempts += 1
        nextRecoveryUptime = ProcessInfo.processInfo.systemUptime + min(30, pow(2, Double(min(recoveryAttempts, 5))))
        receiverPeerID = peerID
        let session = beginOperation()
        do {
            try reconnect.connect(to: peer, direct: useDirectWiFi, session: session)
            browseCameras()
            status = "Reconnecting to your paired Mac…"
        } catch {
            recoveryInFlight = false
            status = error.localizedDescription
        }
    }

    func forgetDevice(_ record: TrustedDevice) {
        do {
            try trustStore?.remove(pairID: record.pairID)
            let wasSharing = sharing
            // TLS authorizes any trusted key; close every existing connection
            // so forgetting a key revokes it even if that socket is already live.
            stop()
            refreshTrustedDevices()
            if mode == 0 && wasSharing { startSharing() }
            else if mode == 1 { browseCameras() }
            status = "Forgot \(record.peerName). Enter a new code to pair again."
        } catch { status = error.localizedDescription }
    }

    func newCode() {
        guard sharing, !senderConnected else { return }
        stop(); startSharing()
    }
    func copyCode() {
        guard sharing, !pairingCode.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pairingCode, forType: .string)
    }
    func enableCamera() {
        if isPreviewBuild { status = "This preview build cannot install a camera extension. Build with your Apple Developer team in Xcode." }
        else { virtualCamera.activate() }
    }
}
