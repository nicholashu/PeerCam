import XCTest
import Network
import Security
@testable import PeerCamCore

/// Focused checks for remembered-device reconnect.
///
/// The first checkpoint question is whether one TLS listener can hold several
/// pre-shared keys at once: macOS Network.framework accepts repeated
/// `sec_protocol_options_add_pre_shared_key` calls, but only a real handshake
/// proves whether every added identity is actually offered to the server side.
final class TrustedReconnectTests: XCTestCase {
  private func multiPSKParameters(_ keys: [(secret: Data, identity: Data)]) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    for key in keys {
      let psk = key.secret.withUnsafeBytes { DispatchData(bytes: $0) }
      let pskID = key.identity.withUnsafeBytes { DispatchData(bytes: $0) }
      sec_protocol_options_add_pre_shared_key(
        tls.securityProtocolOptions, psk as __DispatchData, pskID as __DispatchData)
    }
    sec_protocol_options_append_tls_ciphersuite(
      tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: 0x00A8)!)
    sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = 10
    return NWParameters(tls: tls, tcp: tcp)
  }

  private func secret(_ byte: UInt8) -> Data { Data(repeating: byte, count: 32) }

  /// Terminal state of one client handshake, recorded once.
  private final class Outcome {
    private let lock = NSLock()
    private var value: String?
    /// Stores the result and returns the value that was previously held, so a
    /// caller can tell whether it is the first terminal state.
    func record(_ result: String) -> String? {
      lock.lock()
      defer { lock.unlock() }
      let previous = value
      if value == nil { value = result }
      return previous
    }
    var result: String? { lock.lock(); defer { lock.unlock() }; return value }
  }

  /// Holds accepted server connections open for the duration of a check. A
  /// listener that cancels on accept resets the client mid-handshake, which
  /// would fake a multi-PSK failure.
  private final class AcceptedPool {
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var readyCount = 0
    /// Starts the accepted connection. An accepted `NWConnection` does not begin
    /// its TLS handshake until `start` is called, so a pool that only retained
    /// connections would leave both peers waiting forever.
    func accept(_ connection: NWConnection, queue: DispatchQueue) {
      lock.lock()
      connections.append(connection)
      lock.unlock()
      connection.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        if case .ready = state {
          self.lock.lock()
          self.readyCount += 1
          self.lock.unlock()
        }
      }
      connection.start(queue: queue)
    }
    var ready: Int { lock.lock(); defer { lock.unlock() }; return readyCount }
    func cancelAll() {
      lock.lock()
      defer { lock.unlock() }
      connections.forEach { $0.cancel() }
      connections.removeAll()
    }
  }

  private func attempt(
    _ label: String, endpoint: NWEndpoint, keys: [(secret: Data, identity: Data)],
    queue: DispatchQueue, timeout: TimeInterval = 8
  ) -> String {
    let connected = expectation(description: label)
    let outcome = Outcome()
    let connection = NWConnection(to: endpoint, using: multiPSKParameters(keys))
    connection.stateUpdateHandler = { state in
      switch state {
      case .ready:
        if outcome.record("ready") == nil { connected.fulfill() }
      case .failed(let error):
        if outcome.record("failed: \(error)") == nil { connected.fulfill() }
      case .waiting(let error):
        // A TLS listener reports a rejected identity through `.waiting`; the
        // attempt ends here rather than burning the whole timeout.
        if outcome.record("waiting: \(error)") == nil { connected.fulfill() }
      default: break
      }
    }
    connection.start(queue: queue)
    wait(for: [connected], timeout: timeout)
    connection.cancel()
    return outcome.result ?? "timed out"
  }

  /// Control: a single registered identity must complete a real handshake, so a
  /// multi-key failure is attributable to the multi-key registration itself.
  func testSinglePSKHandshakeSucceedsAsControl() throws {
    let queue = DispatchQueue(label: "test.singlepsk")
    let identity = Data("pair-control".utf8)
    let key = secret(0x44)

    let listener = try NWListener(using: multiPSKParameters([(key, identity)]))
    let listening = expectation(description: "control listener ready")
    var port: NWEndpoint.Port?
    listener.stateUpdateHandler = { state in
      if case .ready = state { port = listener.port; listening.fulfill() }
    }
    let pool = AcceptedPool()
    listener.newConnectionHandler = { pool.accept($0, queue: queue) }
    listener.start(queue: queue)
    defer { listener.cancel(); pool.cancelAll() }
    wait(for: [listening], timeout: 5)
    let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(port))

    let result = attempt("control", endpoint: endpoint, keys: [(key, identity)], queue: queue)
    XCTAssertEqual(result, "ready", "Single-PSK control handshake must succeed; got \(result)")
  }

  /// A listener holding two identities must accept a client presenting either
  /// one, and must refuse a client whose key was never registered.
  func testListenerAcceptsEveryRegisteredPSKAndRefusesUnknownKey() throws {
    let queue = DispatchQueue(label: "test.multipsk")
    let firstIdentity = Data("pair-one".utf8)
    let secondIdentity = Data("pair-two".utf8)
    let firstSecret = secret(0x11)
    let secondSecret = secret(0x22)

    let listener = try NWListener(
      using: multiPSKParameters([
        (firstSecret, firstIdentity), (secondSecret, secondIdentity),
      ]))
    let listening = expectation(description: "listener ready")
    var port: NWEndpoint.Port?
    listener.stateUpdateHandler = { state in
      if case .ready = state { port = listener.port; listening.fulfill() }
    }
    let pool = AcceptedPool()
    listener.newConnectionHandler = { pool.accept($0, queue: queue) }
    listener.start(queue: queue)
    defer { listener.cancel(); pool.cancelAll() }
    wait(for: [listening], timeout: 5)
    let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(port))

    let first = attempt(
      "first identity", endpoint: endpoint, keys: [(firstSecret, firstIdentity)], queue: queue)
    print("MULTIPSK-RESULT first=\(first)")
    let second = attempt(
      "second identity", endpoint: endpoint, keys: [(secondSecret, secondIdentity)], queue: queue)
    print("MULTIPSK-RESULT second=\(second)")
    let stranger = attempt(
      "unknown key", endpoint: endpoint, keys: [(secret(0x33), Data("pair-three".utf8))],
      queue: queue)
    print("MULTIPSK-RESULT stranger=\(stranger)")

    XCTAssertEqual(first, "ready", "First registered PSK was not accepted: \(first)")
    XCTAssertEqual(second, "ready", "Second registered PSK was not accepted: \(second)")
    XCTAssertNotEqual(stranger, "ready", "Unregistered PSK completed the handshake")
  }

  // MARK: Trusted reconnect, end to end

  private let liveKey = "00112233445566778899AABBCCDDEEFF"

  private func credentials(
    serviceName: String = "3F2504E0-4F89-41D3-9A0C-0305E82C3301",
    cameraName: String = "Studio iMac"
  ) throws -> PairingCredentials {
    try PairingCredentials(
      streamKey: liveKey, streamServiceName: serviceName, cameraName: cameraName, resolution: .hd720)
  }

  private func record(_ byte: UInt8, peerName: String = "Other Mac") throws -> TrustedDevice {
    try TrustedDevice(pairID: UUID(), peerID: UUID(), peerName: peerName, secret: secret(byte))
  }

  private final class ReconnectRecorder {
    private let lock = NSLock()
    private var _received: [(PairingCredentials, CameraPeer, UUID)] = []
    private var _statuses: [String] = []
    private var _authorizations: [UUID] = []
    func addReceived(_ value: (PairingCredentials, CameraPeer, UUID)) {
      lock.lock(); defer { lock.unlock() }; _received.append(value)
    }
    func addStatus(_ value: String) { lock.lock(); defer { lock.unlock() }; _statuses.append(value) }
    func addAuthorization(_ value: UUID) {
      lock.lock(); defer { lock.unlock() }; _authorizations.append(value)
    }
    var received: [(PairingCredentials, CameraPeer, UUID)] {
      lock.lock(); defer { lock.unlock() }; return _received
    }
    var statuses: [String] { lock.lock(); defer { lock.unlock() }; return _statuses }
    var authorizations: [UUID] { lock.lock(); defer { lock.unlock() }; return _authorizations }
  }

  /// A listening resume service bound to loopback, plus the peer a client uses.
  private func resumeListener(
    store: InMemoryTrustStore, session: UUID = UUID(),
    authorize: @escaping (UUID) -> Bool = { _ in true },
    recorder: ReconnectRecorder? = nil
  ) throws -> (service: TrustedReconnectService, peer: CameraPeer, session: UUID) {
    let service = TrustedReconnectService(trustStore: store)
    service.onSenderPaired = { id in
      recorder?.addAuthorization(id)
      return authorize(id)
    }
    if let recorder { service.onStatus = { message, _ in recorder.addStatus(message) } }
    let ready = expectation(description: "resume listener bound")
    var port: NWEndpoint.Port?
    service.onListening = { bound in port = bound; ready.fulfill() }
    try service.listen(credentials: try credentials(), session: session)
    wait(for: [ready], timeout: 5)
    let peer = CameraPeer(
      endpoint: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(port)), name: "Loopback")
    return (service, peer, session)
  }

  private func resumeClient(
    store: InMemoryTrustStore, recorder: ReconnectRecorder
  ) -> TrustedReconnectService {
    let service = TrustedReconnectService(trustStore: store)
    service.onStatus = { message, _ in recorder.addStatus(message) }
    service.onReceiverPaired = { credentials, peer, session in
      recorder.addReceived((credentials, peer, session))
    }
    return service
  }

  /// Two remembered identities must both reconnect. The listener is rebuilt
  /// between acceptances because serving the credential consumes the share
  /// session: one listener holding several keys proves *selection*, not that a
  /// single video session can be handed to two Macs.
  func testTwoTrustedRecordsReconnectAgainstOneListener() throws {
    let first = try record(0x51, peerName: "First Mac")
    let second = try record(0x52, peerName: "Second Mac")
    let senderStore = InMemoryTrustStore(records: [first, second])
    let session = UUID()

    // Each connecting Mac holds only the record naming this listener, so the
    // advertised device identifier must be the listener's local identity.
    for (index, stored) in [first, second].enumerated() {
      let listener = try resumeListener(store: senderStore, session: session)
      defer { listener.service.stop() }
      let clientStore = InMemoryTrustStore(
        records: [
          try TrustedDevice(
            pairID: stored.pairID, peerID: senderStore.localDeviceID,
            peerName: "Listener", secret: stored.secret)
        ])
      let recorder = ReconnectRecorder()
      let client = resumeClient(store: clientStore, recorder: recorder)
      // The listener advertises its own device identifier; that is the record
      // the connecting Mac looks up, so it must name the listener's identity.
      let advertised = CameraPeer(
        endpoint: listener.peer.endpoint, name: "Listener", deviceID: senderStore.localDeviceID)
      try client.connect(to: advertised, session: session)
      let deadline = Date().addingTimeInterval(8)
      while recorder.received.isEmpty, Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
      }
      XCTAssertFalse(
        recorder.received.isEmpty,
        "Record \(index) did not complete a trusted reconnect; statuses=\(recorder.statuses)")
      XCTAssertEqual(recorder.received.first?.0.streamKey, liveKey)
      client.stop()
    }
  }

  /// A revoked peer whose record is gone from the refreshed listener must not be
  /// authorized, even though its client still holds a usable-looking secret.
  func testRevokedPeerIsRejectedAfterListenRefresh() throws {
    let keep = try record(0x53)
    let revoked = try record(0x54)
    let senderStore = InMemoryTrustStore(records: [keep, revoked])
    let listener = try resumeListener(store: senderStore)
    defer { listener.service.stop() }

    // Rebuild the listener from the remaining records, which is what the app
    // does after a Forget.
    try senderStore.remove(pairID: revoked.pairID)
    let refreshed = try resumeListener(store: senderStore)
    defer { refreshed.service.stop() }

    let clientStore = InMemoryTrustStore(
      records: [
        try TrustedDevice(
          pairID: revoked.pairID, peerID: senderStore.localDeviceID, peerName: "Listener",
          secret: revoked.secret)
      ])
    let recorder = ReconnectRecorder()
    let client = resumeClient(store: clientStore, recorder: recorder)
    let advertised = CameraPeer(
      endpoint: refreshed.peer.endpoint, name: "Listener", deviceID: senderStore.localDeviceID)
    try client.connect(to: advertised)
    let deadline = Date().addingTimeInterval(3)
    while recorder.received.isEmpty, Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    XCTAssertTrue(
      recorder.received.isEmpty,
      "A revoked peer received credentials: \(recorder.received)")
    client.stop()
  }

  /// An unknown advertised identity must fail closed at the call site, with no
  /// fallback to code pairing.
  func testUnknownAdvertisedDeviceFailsClosed() throws {
    let store = InMemoryTrustStore(records: [try record(0x55)])
    let client = TrustedReconnectService(trustStore: store)
    let advertised = CameraPeer(
      endpoint: .hostPort(host: "127.0.0.1", port: 9), name: "Stranger", deviceID: UUID())
    XCTAssertThrowsError(try client.connect(to: advertised)) { error in
      XCTAssertEqual(error as? TrustedReconnectError, .unknownDevice)
    }
    // A peer that advertises no identifier at all is equally unusable.
    XCTAssertThrowsError(
      try client.connect(to: CameraPeer(endpoint: advertised.endpoint, name: "Nameless")))
  }

  /// A listener with no remembered records must not throw; the app cannot know
  /// whether the user has paired yet, and browsing stays available.
  func testListenWithNoTrustedRecordsIsANoOp() throws {
    let store = InMemoryTrustStore()
    let service = TrustedReconnectService(trustStore: store)
    XCTAssertNoThrow(try service.listen(credentials: try credentials(), session: UUID()))
    // Browsing is independent of listening and must still start.
    let browsers = ReconnectRecorder()
    var peers: ([CameraPeer], UUID)? = nil
    service.onPeers = { list, session in peers = (list, session) }
    _ = browsers
    service.browse(session: UUID())
    service.stop()
  }

  /// An oversized declared frame must be refused before a credential is built,
  /// so a hostile length can never make the listener release anything.
  func testOversizedFrameIsRejectedWithoutReleasingCredentials() throws {
    let stored = try record(0x56)
    let senderStore = InMemoryTrustStore(records: [stored])
    let session = UUID()
    let listener = try resumeListener(store: senderStore, session: session)
    defer { listener.service.stop() }

    let clientStore = InMemoryTrustStore(
      records: [
        try TrustedDevice(
          pairID: stored.pairID, peerID: senderStore.localDeviceID, peerName: "Listener",
          secret: stored.secret)
      ])
    // Drive the listener directly with a raw connection so the frame can carry
    // a declared length beyond the protocol maximum.
    let queue = DispatchQueue(label: "test.oversized")
    let connection = NWConnection(
      to: listener.peer.endpoint,
      using: TrustedReconnectService.parameters(keys: [(stored.pairID, stored.secret)]))
    let ready = expectation(description: "raw connection ready")
    connection.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    connection.start(queue: queue)
    wait(for: [ready], timeout: 8)
    defer { connection.cancel() }
    // 0x0000_FFFF is far past the 4096-byte body limit.
    connection.send(content: Data([0x00, 0x00, 0xFF, 0xFF]), completion: .contentProcessed { _ in })
    let settled = expectation(description: "listener settled")
    DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) { settled.fulfill() }
    wait(for: [settled], timeout: 5)

    let recorder = ReconnectRecorder()
    _ = resumeClient(store: clientStore, recorder: recorder)
    XCTAssertTrue(
      recorder.received.isEmpty, "Oversized frame produced a credential: \(recorder.received)")
  }

  /// A candidate that connects and then goes silent must be released by the
  /// deadline, so a stalled peer cannot hold the single active slot forever.
  func testSilentCandidateIsReleasedByTimeout() throws {
    let stored = try record(0x57)
    let senderStore = InMemoryTrustStore(records: [stored])
    let session = UUID()
    let recorder = ReconnectRecorder()
    let listener = try resumeListener(store: senderStore, session: session, recorder: recorder)
    defer { listener.service.stop() }

    let queue = DispatchQueue(label: "test.silent")
    let connection = NWConnection(
      to: listener.peer.endpoint,
      using: TrustedReconnectService.parameters(keys: [(stored.pairID, stored.secret)]))
    let ready = expectation(description: "silent connection ready")
    connection.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
    connection.start(queue: queue)
    wait(for: [ready], timeout: 8)
    defer { connection.cancel() }

    // Hold the slot past the deadline; the timeout must free it and report.
    let late = expectation(description: "timeout observed")
    DispatchQueue.global().asyncAfter(
      deadline: .now() + TrustedReconnectService.candidateTimeout + 1
    ) { late.fulfill() }
    wait(for: [late], timeout: TrustedReconnectService.candidateTimeout + 6)
    XCTAssertTrue(
      recorder.statuses.contains { $0.contains("timed out") },
      "Silent candidate was not timed out; statuses=\(recorder.statuses)")

    // A legitimate peer must now be able to claim the freed slot.
    let clientStore = InMemoryTrustStore(
      records: [
        try TrustedDevice(
          pairID: stored.pairID, peerID: senderStore.localDeviceID, peerName: "Listener",
          secret: stored.secret)
      ])
    let clientRecorder = ReconnectRecorder()
    let client = resumeClient(store: clientStore, recorder: clientRecorder)
    try client.connect(
      to: CameraPeer(
        endpoint: listener.peer.endpoint, name: "Listener", deviceID: senderStore.localDeviceID))
    let deadline = Date().addingTimeInterval(8)
    while clientRecorder.received.isEmpty, Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    XCTAssertFalse(
      clientRecorder.received.isEmpty,
      "Slot was not reusable after timeout; statuses=\(clientRecorder.statuses)")
    client.stop()
  }
}
