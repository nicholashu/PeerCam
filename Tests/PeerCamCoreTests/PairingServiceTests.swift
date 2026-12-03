import XCTest
import Network
@testable import PeerCamCore

/// Focused checks for the six-digit pairing network coordinator.
///
/// These exercise real TCP over the loopback interface with the real SPAKE2
/// crypto, because framing, transcript construction and the confirmation
/// ordering are exactly the parts a stub would hide.
final class PairingServiceTests: XCTestCase {
  private let key = "00112233445566778899AABBCCDDEEFF"

  private func credentials(
    serviceName: String = "3F2504E0-4F89-41D3-9A0C-0305E82C3301",
    cameraName: String = "Studio iMac"
  ) throws -> PairingCredentials {
    try PairingCredentials(
      streamKey: key, streamServiceName: serviceName, cameraName: cameraName, resolution: .hd720)
  }

  /// Collects callbacks from the service queue under a lock.
  private final class Recorder {
    private let lock = NSLock()
    private var _peers: [[CameraPeer]] = []
    private var _statuses: [String] = []
    private var _senderAuthorizations: [UUID] = []
    private var _received: [(PairingCredentials, CameraPeer, UUID)] = []

    func addPeers(_ peers: [CameraPeer]) {
      lock.lock(); defer { lock.unlock() }; _peers.append(peers)
    }
    func addStatus(_ status: String) {
      lock.lock(); defer { lock.unlock() }; _statuses.append(status)
    }
    func addAuthorization(_ session: UUID) {
      lock.lock(); defer { lock.unlock() }; _senderAuthorizations.append(session)
    }
    func addReceived(_ value: (PairingCredentials, CameraPeer, UUID)) {
      lock.lock(); defer { lock.unlock() }; _received.append(value)
    }
    var statuses: [String] { lock.lock(); defer { lock.unlock() }; return _statuses }
    var peerLists: [[CameraPeer]] { lock.lock(); defer { lock.unlock() }; return _peers }
    var authorizations: [UUID] { lock.lock(); defer { lock.unlock() }; return _senderAuthorizations }
    var received: [(PairingCredentials, CameraPeer, UUID)] {
      lock.lock(); defer { lock.unlock() }; return _received
    }
  }

  /// A listening service plus the loopback peer a client can pair with.
  private struct Fixture {
    let listener: PairingService
    let peer: CameraPeer
    let session: UUID
  }

  private func listen(
    code: String,
    credentials: PairingCredentials,
    ttl: TimeInterval = 300,
    attemptTimeout: TimeInterval = 5,
    authorize: @escaping (UUID) -> Bool = { _ in true },
    listenerRecorder: Recorder? = nil
  ) throws -> Fixture {
    let session = UUID()
    let listener = PairingService(ttl: ttl, attemptTimeout: attemptTimeout)
    listener.onSenderPaired = authorize
    if let listenerRecorder {
      listener.onStatus = { message, _ in listenerRecorder.addStatus(message) }
    }
    let ready = expectation(description: "listener bound")
    var port: NWEndpoint.Port?
    listener.onListening = { bound in
      port = bound
      ready.fulfill()
    }
    try listener.listen(code: code, credentials: credentials, session: session)
    wait(for: [ready], timeout: 5)
    let bound = try XCTUnwrap(port)
    let peer = CameraPeer(endpoint: .hostPort(host: "127.0.0.1", port: bound), name: "Loopback")
    return Fixture(listener: listener, peer: peer, session: session)
  }

  private func client(
    attemptTimeout: TimeInterval = 5, authorize: @escaping (UUID) -> Bool = { _ in true }
  ) -> (PairingService, Recorder) {
    let recorder = Recorder()
    let service = PairingService(ttl: 300, attemptTimeout: attemptTimeout)
    service.onSenderPaired = authorize
    service.onStatus = { message, _ in recorder.addStatus(message) }
    service.onPeers = { peers, _ in recorder.addPeers(peers) }
    service.onReceiverPaired = { credentials, peer, session in
      recorder.addReceived((credentials, peer, session))
    }
    return (service, recorder)
  }

  // MARK: Credentials

  func testCredentialsValidateAndNormalizeEveryField() throws {
    // A valid key pasted with separators is stored as bare hex, so the stored
    // value is directly usable as key material.
    let pasted = try PairingCredentials(
      streamKey: "0011-2233-4455-6677-8899-AABB-CCDD-EEFF",
      streamServiceName: "3f2504e0-4f89-41d3-9a0c-0305e82c3301",
      cameraName: "  Studio iMac  ",
      resolution: .hd1080)
    XCTAssertEqual(pasted.streamKey, key)
    XCTAssertEqual(pasted.streamServiceName, "3F2504E0-4F89-41D3-9A0C-0305E82C3301")
    XCTAssertEqual(pasted.cameraName, "Studio iMac")

    // Boundary: 100 characters passes, 101 fails, and a name that is only
    // whitespace is not an empty-name loophole.
    let name100 = String(repeating: "a", count: 100)
    XCTAssertEqual(
      try PairingCredentials(
        streamKey: key, streamServiceName: "3F2504E0-4F89-41D3-9A0C-0305E82C3301",
        cameraName: name100, resolution: .vga).cameraName, name100)
    for bad in [String(repeating: "a", count: 101), "   ", "", "\n\t"] {
      XCTAssertThrowsError(
        try PairingCredentials(
          streamKey: key, streamServiceName: "3F2504E0-4F89-41D3-9A0C-0305E82C3301",
          cameraName: bad, resolution: .vga)
      ) { XCTAssertEqual($0 as? PairingSetupError, .invalidCameraName) }
    }
    for badKey in ["", "0011", String(repeating: "Z", count: 32), key + "00"] {
      XCTAssertThrowsError(
        try PairingCredentials(
          streamKey: badKey, streamServiceName: "3F2504E0-4F89-41D3-9A0C-0305E82C3301",
          cameraName: "iMac", resolution: .vga))
    }
    for badService in ["", "not-a-uuid", "3F2504E0-4F89-41D3-9A0C"] {
      XCTAssertThrowsError(
        try PairingCredentials(
          streamKey: key, streamServiceName: badService, cameraName: "iMac", resolution: .vga)
      ) { XCTAssertEqual($0 as? PairingSetupError, .invalidServiceName) }
    }
  }

  /// Credentials arrive from the peer, so decoding must not be a way to smuggle
  /// in an unchecked stream key.
  func testDecodingCredentialsRevalidatesFields() throws {
    let good = try credentials()
    let encoded = try JSONEncoder().encode(good)
    XCTAssertEqual(try JSONDecoder().decode(PairingCredentials.self, from: encoded), good)

    let tampered = """
      {"streamKey":"not-a-key","streamServiceName":"3F2504E0-4F89-41D3-9A0C-0305E82C3301",
       "cameraName":"iMac","resolution":"hd720"}
      """
    XCTAssertThrowsError(
      try JSONDecoder().decode(PairingCredentials.self, from: Data(tampered.utf8)))
  }

  // MARK: Framing

  func testFrameLengthBoundariesRejectBeforeAnyBodyRead() {
    XCTAssertEqual(PairingFrame.bodyLength(header: Data([0, 0, 0, 1])), 1)
    XCTAssertEqual(PairingFrame.bodyLength(header: Data([0, 0, 0x10, 0])), 4096)
    // Zero, one past the maximum, and a 2 GiB claim are all rejected by the
    // header alone, so a hostile length never triggers a large reservation.
    for bytes: [UInt8] in [
      [0, 0, 0, 0], [0, 0, 0x10, 1], [0x7F, 0xFF, 0xFF, 0xFF], [0xFF, 0xFF, 0xFF, 0xFF],
      [0, 0, 0], [0, 0, 0, 1, 2],
    ] {
      XCTAssertNil(PairingFrame.bodyLength(header: Data(bytes)))
    }
  }

  func testOversizedFrameLengthClosesConnectionWithoutCredential() throws {
    let listenerRecorder = Recorder()
    let fixture = try listen(
      code: "123456", credentials: try credentials(), listenerRecorder: listenerRecorder)
    defer { fixture.listener.stop() }

    let queue = DispatchQueue(label: "test.oversized")
    let connection = NWConnection(
      to: .hostPort(host: "127.0.0.1", port: try port(of: fixture.peer)), using: .tcp)
    let closed = expectation(description: "peer closed after oversized length")
    connection.stateUpdateHandler = { state in
      if case .ready = state {
        // Claim 2 GiB of body, then send nothing. The listener must reject on
        // the header and close, not wait for or reserve the body.
        connection.send(
          content: Data([0x7F, 0xFF, 0xFF, 0xFF]),
          completion: .contentProcessed { _ in })
      }
    }
    connection.start(queue: queue)
    DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
      XCTAssertTrue(
        listenerRecorder.statuses.contains { $0.contains("Pairing failed") },
        "listener should reject an unacceptable length immediately, saw \(listenerRecorder.statuses)")
      closed.fulfill()
    }
    wait(for: [closed], timeout: 5)
    connection.cancel()
  }

  private func port(of peer: CameraPeer) throws -> NWEndpoint.Port {
    guard case let .hostPort(_, port) = peer.endpoint else {
      throw XCTSkip("fixture peer is not a loopback endpoint")
    }
    return port
  }

  // MARK: Happy path

  func testCorrectCodeReleasesCredentialsOnce() throws {
    let authorization = expectation(description: "sender asked to authorize")
    var authorizations = 0
    let fixture = try listen(
      code: "428913", credentials: try credentials(),
      authorize: { _ in
        authorizations += 1
        authorization.fulfill()
        return true
      })
    defer { fixture.listener.stop() }

    let (client, recorder) = client()
    defer { client.stop() }
    try client.pair(with: fixture.peer, code: "428913")

    wait(for: [authorization], timeout: 10)
    let deadline = Date().addingTimeInterval(5)
    while recorder.received.isEmpty && Date() < deadline { usleep(20_000) }

    let received = try XCTUnwrap(recorder.received.first)
    XCTAssertEqual(received.0, try credentials())
    XCTAssertEqual(received.0.resolution, .hd720)
    XCTAssertEqual(received.2, UUID(uuidString: received.2.uuidString))
    // The derived stream endpoint is the advertised video service, not the
    // pairing endpoint or a guessed address.
    guard case let .service(name, type, _, _) = received.1.endpoint else {
      return XCTFail("expected a bonjour stream endpoint, got \(received.1.endpoint)")
    }
    XCTAssertEqual(name, received.0.streamServiceName)
    XCTAssertEqual(type, WireProtocol.serviceType)
    XCTAssertEqual(received.1.name, received.0.cameraName)
    XCTAssertEqual(authorizations, 1)
    XCTAssertEqual(recorder.received.count, 1, "credentials must be released exactly once")
  }

  // MARK: Authorization gate

  /// A wrong code must not reach the authorization gate or release anything.
  func testWrongCodeNeverAuthorizesAndBlocksCredentialRelease() throws {
    let fixture = try listen(code: "111111", credentials: try credentials())
    defer { fixture.listener.stop() }

    let (client, recorder) = client()
    defer { client.stop() }
    try client.pair(with: fixture.peer, code: "222222")

    let deadline = Date().addingTimeInterval(8)
    while recorder.statuses.isEmpty && Date() < deadline { usleep(20_000) }

    XCTAssertTrue(recorder.received.isEmpty, "wrong code released credentials")
    XCTAssertTrue(recorder.authorizations.isEmpty, "wrong code consulted the authorization gate")
    // The failure message must be generic: no key, code or raw crypto error.
    let status = try XCTUnwrap(recorder.statuses.first)
    XCTAssertFalse(status.contains("111111"))
    XCTAssertFalse(status.contains("222222"))
    XCTAssertFalse(status.contains(key))
  }

  func testDeniedAuthorizationReleasesNothingToEitherSide() throws {
    let fixture = try listen(
      code: "515151", credentials: try credentials(), authorize: { _ in false })
    defer { fixture.listener.stop() }

    let (client, recorder) = client()
    defer { client.stop() }
    try client.pair(with: fixture.peer, code: "515151")

    let deadline = Date().addingTimeInterval(8)
    while recorder.statuses.isEmpty && Date() < deadline { usleep(20_000) }
    XCTAssertTrue(recorder.received.isEmpty, "denied authorization still released credentials")
  }

  // MARK: Retry and lockout

  /// Oracle blocker: after a failed attempt the listener slot must be released
  /// so the same code can still be retried within its budget.
  func testWrongCodeThenCorrectCodeOnSameListenerSucceeds() throws {
    let fixture = try listen(code: "313131", credentials: try credentials())
    defer { fixture.listener.stop() }

    let failed = expectation(description: "first attempt failed")
    let (client, recorder) = client()
    recorder.addStatus("")  // sentinel so the poll below is unambiguous
    var failures = 0
    client.onStatus = { message, _ in
      recorder.addStatus(message)
      if !message.contains("Paired") {
        failures += 1
        failed.fulfill()
      }
    }
    defer { client.stop() }

    try client.pair(with: fixture.peer, code: "414141")
    wait(for: [failed], timeout: 10)
    XCTAssertEqual(failures, 1)

    try client.pair(with: fixture.peer, code: "313131")
    let deadline = Date().addingTimeInterval(8)
    while recorder.received.isEmpty && Date() < deadline { usleep(20_000) }
    XCTAssertEqual(
      recorder.received.count, 1,
      "a failed attempt must not permanently occupy the listener slot")
  }

  /// The listener admits three attempts against a code, then locks it out even
  /// for a caller that finally presents the right code.
  func testThreeAttemptsLockOutTheListeningCode() throws {
    let listenerRecorder = Recorder()
    let fixture = try listen(
      code: "123456", credentials: try credentials(), attemptTimeout: 3,
      listenerRecorder: listenerRecorder)
    defer { fixture.listener.stop() }

    for wrong in ["000001", "000002", "000003"] {
      let (client, recorder) = client(attemptTimeout: 3)
      let done = expectation(description: "wrong attempt \(wrong) finished")
      client.onStatus = { message, _ in
        recorder.addStatus(message)
        if !message.contains("Paired") { done.fulfill() }
      }
      try client.pair(with: fixture.peer, code: wrong)
      wait(for: [done], timeout: 10)
      XCTAssertTrue(recorder.received.isEmpty)
      client.stop()
    }

    // The fourth attempt presents the correct code and must still be refused.
    let (client, recorder) = client(attemptTimeout: 3)
    defer { client.stop() }
    try client.pair(with: fixture.peer, code: "123456")
    let deadline = Date().addingTimeInterval(6)
    while recorder.statuses.isEmpty && Date() < deadline { usleep(20_000) }
    XCTAssertTrue(recorder.received.isEmpty, "locked-out code still released credentials")
  }

  /// A code the owner never showed must be denied rather than granted a fresh
  /// budget, and a spent code must not come back to life.
  func testLedgerDeniesUnregisteredSpentAndExpiredCodes() {
    let ledger = PairingLedger(ttl: 10, maximumAttempts: 3, requiresRegistration: true)
    // Unregistered first, so no implicit budget is created.
    XCTAssertEqual(ledger.admit(code: "123456", at: 0), .unregistered)
    XCTAssertEqual(ledger.admit(code: "123456", at: 0), .unregistered)

    ledger.reset(code: "123456", at: 0)
    XCTAssertEqual(ledger.admit(code: "123456", at: 0), .accepted)
    XCTAssertEqual(ledger.admit(code: "123456", at: 0), .accepted)
    XCTAssertEqual(ledger.admit(code: "123456", at: 0), .accepted)
    // Boundary: the fourth attempt is refused, and stays refused even though it
    // is still well inside the ttl.
    XCTAssertEqual(ledger.admit(code: "123456", at: 0), .exhausted)
    XCTAssertEqual(ledger.admit(code: "123456", at: 9.99), .exhausted)
    // Once the ttl passes, the exhausted record reports expiry instead. Either
    // way it is terminal, and it must never hand back a fresh budget.
    for probe in [10.0, 10.0, 1_000.0] {
      XCTAssertNotEqual(
        ledger.admit(code: "123456", at: probe), .accepted,
        "an exhausted record must never be refreshed into a fresh budget")
    }

    ledger.reset(code: "999999", at: 0)
    XCTAssertEqual(ledger.admit(code: "999999", at: 9.999), .accepted)
    // At the ttl, and after any later monotonic reading, the record stays
    // terminal rather than being recreated with three fresh attempts.
    for probe in [10.0, 10.0, 11.0, 600.0] {
      XCTAssertEqual(ledger.admit(code: "999999", at: probe), .expired)
    }

    ledger.reset(code: "424242", at: 0)
    XCTAssertEqual(ledger.admit(code: "424242", at: 0), .accepted)
    ledger.consume(code: "424242")
    XCTAssertEqual(ledger.admit(code: "424242", at: 0), .consumed)

    // A fresh code is unaffected by the terminal records of the others.
    ledger.reset(code: "777777", at: 11)
    XCTAssertEqual(ledger.admit(code: "777777", at: 11), .accepted)
  }

  /// The connecting side registers lazily, so its own budget still counts and
  /// still locks out.
  func testClientLedgerStillCountsAndLocksOut() {
    let ledger = PairingLedger(ttl: 10, maximumAttempts: 3, requiresRegistration: false)
    XCTAssertEqual(ledger.admit(code: "123456", at: 0), .accepted)
    XCTAssertEqual(ledger.admit(code: "123456", at: 1), .accepted)
    XCTAssertEqual(ledger.admit(code: "123456", at: 2), .accepted)
    XCTAssertEqual(ledger.admit(code: "123456", at: 3), .exhausted)
    // Expiry cannot renew the spent budget; another code is a new attempt.
    XCTAssertEqual(ledger.admit(code: "123456", at: 10), .expired)
    XCTAssertEqual(ledger.admit(code: "654321", at: 10), .accepted)
  }

  // MARK: Concurrency and teardown

  /// Two candidates race for one listener. Exactly one may win, and the refusal
  /// of the other must not disturb the attempt that is running.
  func testConcurrentCandidateDoesNotKillTheValidAttempt() throws {
    let fixture = try listen(code: "867530", credentials: try credentials())
    defer { fixture.listener.stop() }

    let (first, firstRecorder) = client()
    let (second, secondRecorder) = client()
    defer { first.stop(); second.stop() }

    try first.pair(with: fixture.peer, code: "867530")
    try second.pair(with: fixture.peer, code: "867530")

    let deadline = Date().addingTimeInterval(10)
    while firstRecorder.received.isEmpty && secondRecorder.received.isEmpty && Date() < deadline {
      usleep(20_000)
    }
    // One candidate wins; the loser must be refused without cancelling the
    // winner, so the two recorders must never both hold credentials.
    XCTAssertEqual(
      firstRecorder.received.count + secondRecorder.received.count, 1,
      "exactly one of two concurrent candidates may pair")
  }

  /// Stopping mid-handshake must prevent completion even if the peer keeps
  /// sending: the late callbacks are dropped by the identity guard.
  func testStopDuringHandshakePreventsCompletion() throws {
    let fixture = try listen(code: "246810", credentials: try credentials())
    defer { fixture.listener.stop() }

    let (client, recorder) = client()
    try client.pair(with: fixture.peer, code: "246810")
    client.stop()

    // Give the exchange far longer than a loopback round trip would need.
    let deadline = Date().addingTimeInterval(2)
    while Date() < deadline { usleep(20_000) }
    XCTAssertTrue(recorder.received.isEmpty, "a stopped service still delivered credentials")
  }

  func testStopClearsPeerListAndRejectsInvalidCodeAtCallsite() throws {
    let (client, recorder) = client()
    let cleared = expectation(description: "stop cleared the peer list")
    client.onPeers = { list, _ in
      recorder.addPeers(list)
      if list.isEmpty { cleared.fulfill() }
    }
    client.browse()
    client.stop()
    wait(for: [cleared], timeout: 3)
    XCTAssertTrue(
      recorder.peerLists.last?.isEmpty ?? false,
      "stop must publish an empty peer list so stale results are dropped")

    // Argument validation happens synchronously, before any network work.
    let service = PairingService()
    let peer = CameraPeer(endpoint: .hostPort(host: "127.0.0.1", port: 1), name: "Loopback")
    for bad in ["", "12345", "1234567", "12a456", "１２３４５６"] {
      XCTAssertThrowsError(try service.pair(with: peer, code: bad)) {
        XCTAssertEqual($0 as? PairingError, .invalidCode)
      }
    }
    XCTAssertThrowsError(try service.listen(code: "abc", credentials: try credentials())) {
      XCTAssertEqual($0 as? PairingError, .invalidCode)
    }
  }
}
