import XCTest
import Network
import AVFoundation
@testable import PeerCam
import PeerCamCore

final class RecoveryTests: XCTestCase {
    private final class Store: PairingTrustStore {
        let localDeviceID = UUID()
        private let lock = NSLock()
        private var records: [TrustedDevice]
        init(_ records: [TrustedDevice]) { self.records = records }
        func allRecords() throws -> [TrustedDevice] {
            lock.lock(); defer { lock.unlock() }; return records
        }
        func record(forPeerID id: UUID) throws -> TrustedDevice? { try allRecords().first { $0.peerID == id } }
        func save(_ record: TrustedDevice) throws {
            lock.lock(); defer { lock.unlock() }; records.append(record)
        }
        func remove(pairID: UUID) throws {
            lock.lock(); defer { lock.unlock() }; records.removeAll { $0.pairID == pairID }
        }
    }
    private struct Fixture {
        let model: AppModel
        let transport: PeerTransport
        let reconnect: TrustedReconnectService
        let record: TrustedDevice
        let peer: CameraPeer
    }
    private func settle(after delay: TimeInterval = 0) {
        let done = expectation(description: "main callbacks drain")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            DispatchQueue.main.async { done.fulfill() }
        }
        wait(for: [done], timeout: delay + 3)
    }
    private func fixture(connected: Bool = true) throws -> Fixture {
        let record = try TrustedDevice(pairID: UUID(), peerID: UUID(), peerName: "Test Mac",
                                       secret: Data(repeating: 0x59, count: 32))
        let store = Store([record])
        let transport = PeerTransport()
        let reconnect = TrustedReconnectService(trustStore: store)
        let model = AppModel(transport: transport, trustStore: store, reconnect: reconnect)
        model.mode = 1
        // The handshake's callbacks are driven at the real AppModel/transport seam;
        // no camera or camera-extension configuration is needed for recovery intent.
        let peer = CameraPeer(endpoint: .hostPort(host: "127.0.0.1", port: 9),
                              name: "Test Mac", deviceID: record.peerID)
        model.peers = [peer]
        model.selectedPeer = peer.id
        model.connect()
        if connected { transport.onConnectionReady?(model.sessionID) }
        settle()
        return Fixture(model: model, transport: transport, reconnect: reconnect, record: record, peer: peer)
    }
    private func disconnect(_ f: Fixture) {
        f.transport.onDisconnect?(f.model.sessionID)
        settle()
    }
    private func lateCallbacks(_ f: Fixture, session: UUID) throws {
        f.transport.onConnectionReady?(session)
        f.transport.onDisconnect?(session)
        f.reconnect.onStatus?("Late reconnect failure", session)
        f.reconnect.onReceiverPaired?(try PairingCredentials(streamKey: "00112233445566778899AABBCCDDEEFF",
            streamServiceName: UUID().uuidString, cameraName: "Test Mac", resolution: .hd720), f.peer, session)
        settle()
    }
    func testUnexpectedTrustedDisconnectWaitsForDirectRediscovery() throws {
        let f = try fixture()
        defer { f.model.stop() }
        disconnect(f)
        XCTAssertTrue(f.model.connecting, "Disconnect must remain cancellable while waiting for the sender")
        let session = f.model.sessionID
        f.reconnect.onPeers?([f.peer], session)
        settle(after: 1.2)
        XCTAssertEqual(f.model.sessionID, session, "A LAN-only discovery must not initiate a direct reconnect")
        XCTAssertTrue(f.model.useDirectWiFi)
    }
    func testDirectRediscoveryRetriesWithBackoff() throws {
        let f = try fixture()
        defer { f.model.stop() }
        let monitor = NWPathMonitor()
        let available = expectation(description: "real interface discovery hint")
        var directInterface: NWInterface?
        monitor.pathUpdateHandler = { path in
            monitor.cancel()
            directInterface = path.availableInterfaces.first
            available.fulfill()
        }
        monitor.start(queue: DispatchQueue(label: "test.recovery-interface"))
        wait(for: [available], timeout: 3)
        let interface = try XCTUnwrap(directInterface)
        disconnect(f)
        let waitingSession = f.model.sessionID
        let directPeer = CameraPeer(endpoint: .service(name: UUID().uuidString,
            type: TrustedReconnectService.resumeServiceType, domain: "local.", interface: nil),
            name: "Test Mac", directInterface: interface, deviceID: f.record.peerID)
        f.reconnect.onPeers?([directPeer], waitingSession)
        settle(after: 2.1)
        let attemptSession = f.model.sessionID
        XCTAssertNotEqual(attemptSession, waitingSession, "Direct rediscovery must initiate trusted reauthentication")
        f.reconnect.onStatus?("Simulated temporary handshake failure", attemptSession)
        f.reconnect.onPeers?([directPeer], attemptSession)
        settle(after: 0.2)
        XCTAssertEqual(f.model.sessionID, attemptSession, "A failed attempt must respect its backoff")
        settle(after: 2.1)
        XCTAssertNotEqual(f.model.sessionID, attemptSession, "A temporary handshake failure must not abandon recovery")
    }
    func testModeChangeRejectsQueuedRecovery() throws {
        let f = try fixture()
        disconnect(f)
        let stale = f.model.sessionID
        f.model.mode = 0
        f.model.changeMode()
        try lateCallbacks(f, session: stale)
        XCTAssertFalse(f.model.connecting)
        XCTAssertFalse(f.model.sharing)
        XCTAssertEqual(f.model.status, "Ready to share this Mac’s camera")
    }
    func testSelectingAnotherPeerInvalidatesInitialConnectionCredentials() throws {
        let f = try fixture(connected: false)
        let stale = f.model.sessionID
        let other = CameraPeer(endpoint: .hostPort(host: "127.0.0.1", port: 10), name: "Other Mac", deviceID: UUID())
        f.model.peers = [other]
        f.model.selectedPeer = other.id
        try lateCallbacks(f, session: stale)
        XCTAssertNotEqual(f.model.sessionID, stale)
        XCTAssertFalse(f.model.connecting)
        XCTAssertEqual(f.model.selectedPeer, other.id)
        f.model.stop()
    }
    func testSelectingAnotherPeerCancelsPairingWithoutDeviceIdentity() throws {
        let f = try fixture(connected: false)
        defer { f.model.stop() }
        f.model.stop()
        f.model.useDirectWiFi = false
        let anonymous = CameraPeer(endpoint: .hostPort(host: "127.0.0.1", port: 9), name: "Unpaired Mac")
        f.model.peers = [anonymous]
        f.model.selectedPeer = anonymous.id
        f.model.receiverCode = "123456"
        f.model.connect()
        let stale = f.model.sessionID
        XCTAssertTrue(f.model.connecting)
        f.model.selectedPeer = "another-peer"
        try lateCallbacks(f, session: stale)
        XCTAssertNotEqual(f.model.sessionID, stale)
        XCTAssertFalse(f.model.connecting, "Old pairing callbacks cannot revive a cancelled selection")
    }
    func testChangingPeerClearsLiveFeedAndStopsVirtualCamera() throws {
        let f = try fixture()
        defer { f.model.stop() }
        f.model.hasReceivedFeed = true
        f.model.selectedPeer = "another-peer"
        settle()
        XCTAssertFalse(f.model.hasReceivedFeed, "Changing cameras must show the waiting placeholder")
        XCTAssertEqual(f.model.virtualCamera.status, "Stopped")
    }
    func testInitialFailedConnectionDoesNotStartAutomaticRecovery() throws {
        let f = try fixture(connected: false)
        defer { f.model.stop() }
        disconnect(f)
        XCTAssertFalse(f.model.connecting)
    }
    func testStopRejectsQueuedSuccessCredentialsAndDisconnect() throws {
        let f = try fixture()
        disconnect(f)
        let stale = f.model.sessionID
        f.model.stop()
        try lateCallbacks(f, session: stale)
        XCTAssertEqual(f.model.status, "Stopped")
        XCTAssertFalse(f.model.connecting)
    }
    func testForgetRejectsQueuedRecoveryAndRevokesTarget() throws {
        let f = try fixture()
        disconnect(f)
        let stale = f.model.sessionID
        f.model.forgetDevice(f.record)
        try lateCallbacks(f, session: stale)
        XCTAssertTrue(f.model.trustedDevices.isEmpty)
        XCTAssertFalse(f.model.connecting)
        XCTAssertTrue(f.model.status.hasPrefix("Forgot Test Mac"))
        f.model.stop()
    }
    func testSelectingAnotherPeerCancelsRecoveryAndItsCallbacks() throws {
        let f = try fixture()
        disconnect(f)
        let stale = f.model.sessionID
        let other = CameraPeer(endpoint: .hostPort(host: "127.0.0.1", port: 10), name: "Other Mac", deviceID: UUID())
        f.model.peers = [other]
        f.model.selectedPeer = other.id
        try lateCallbacks(f, session: stale)
        XCTAssertFalse(f.model.connecting)
        XCTAssertEqual(f.model.selectedPeer, other.id)
        f.model.stop()
    }
    func testRecoverableCaptureErrorRearmsSharingButCannotUndoStop() throws {
        let f = try fixture(connected: false)
        f.model.stop()
        f.model.mode = 0
        f.model.capture.availableResolutions = [.hd720]
        f.model.sharing = true
        f.model.capture.onRecoverableError?()
        XCTAssertTrue(f.model.sharing, "A temporary media reset must rearm sender pairing")
        f.model.stop()
        f.model.capture.onRecoverableError?()
        settle()
        XCTAssertFalse(f.model.sharing)
        XCTAssertEqual(f.model.status, "Stopped")
    }
    func testOnlyTransientCaptureFailuresRetryWithinBoundedWindow() {
        for code: AVError.Code in [.sessionNotRunning, .sessionConfigurationChanged, .mediaChanged,
                                  .mediaDiscontinuity, .noDataCaptured] {
            var recovery = CameraResetRecovery()
            XCTAssertTrue(recovery.shouldRecover(code, at: 0))
        }
        var recovery = CameraResetRecovery()
        XCTAssertFalse(recovery.shouldRecover(.applicationIsNotAuthorizedToUseDevice, at: 0))
        XCTAssertFalse(recovery.shouldRecover(.deviceWasDisconnected, at: 0))
        XCTAssertFalse(recovery.shouldRecover(.deviceNotConnected, at: 0))
        XCTAssertFalse(recovery.shouldRecover(.deviceInUseByAnotherApplication, at: 0))
        XCTAssertFalse(recovery.shouldRecover(nil, at: 0))
        for time in 0..<3 { XCTAssertTrue(recovery.shouldRecover(AVError.Code(rawValue: -11819), at: Double(time))) }
        XCTAssertFalse(recovery.shouldRecover(AVError.Code(rawValue: -11819), at: 3), "Repeated failures must stop rather than loop")
        XCTAssertTrue(recovery.shouldRecover(AVError.Code(rawValue: -11819), at: 30))
    }
}
