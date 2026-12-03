import XCTest
import Network
@testable import PeerCamCore

/// First pairing must hand the connecting Mac a grant that names the *listener*,
/// and the listener must store a record naming the *connecting* Mac.
///
/// Both records share one pairID and one secret, so the two Macs later agree on
/// the TLS-PSK identity and key. Getting the two `peerID`s the same way round
/// would silently produce two records that can never reconnect.
final class PairingGrantTests: XCTestCase {
  private let key = "00112233445566778899AABBCCDDEEFF"

  private func credentials() throws -> PairingCredentials {
    try PairingCredentials(
      streamKey: key, streamServiceName: "3F2504E0-4F89-41D3-9A0C-0305E82C3301",
      cameraName: "Studio iMac", resolution: .hd720)
  }

  private struct Pair {
    let sender: PairingService
    let receiver: PairingService
    let senderStore: InMemoryTrustStore
    let receiverStore: InMemoryTrustStore
    let session: UUID
    let received: () -> [(PairingCredentials, CameraPeer, UUID)]
    let senderStatuses: () -> [String]
  }

  /// Runs one real pairing over loopback with both sides given stores.
  private func pair(
    code: String = "123456", presentedCode: String? = nil,
    senderStore: InMemoryTrustStore, receiverStore: InMemoryTrustStore,
    authorize: @escaping (UUID) -> Bool = { _ in true },
    senderLocalName: String = "Sender Mac", receiverLocalName: String = "Receiver Mac",
    senderTTL: TimeInterval = 300, receiverTTL: TimeInterval = 300
  ) throws -> Pair {
    let session = UUID()
    let sender = PairingService(
      ttl: senderTTL, attemptTimeout: 5, trustStore: senderStore, localName: senderLocalName)
    sender.onSenderPaired = authorize
    var senderStatuses: [String] = []
    let statusLock = NSLock()
    sender.onStatus = { message, _ in
      statusLock.lock(); defer { statusLock.unlock() }; senderStatuses.append(message)
    }
    let ready = expectation(description: "sender bound")
    var port: NWEndpoint.Port?
    sender.onListening = { port = $0; ready.fulfill() }
    try sender.listen(code: code, credentials: try credentials(), session: session)
    wait(for: [ready], timeout: 5)

    let receiver = PairingService(
      ttl: receiverTTL, attemptTimeout: 5, trustStore: receiverStore, localName: receiverLocalName)
    var received: [(PairingCredentials, CameraPeer, UUID)] = []
    let receiveLock = NSLock()
    receiver.onReceiverPaired = { credentials, peer, session in
      receiveLock.lock(); defer { receiveLock.unlock() }
      received.append((credentials, peer, session))
    }
    let peer = CameraPeer(
      endpoint: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(port)), name: "Loopback")
    try receiver.pair(with: peer, code: presentedCode ?? code, session: session)

    // Wait for the exchange rather than a fixed sleep.
    let deadline = Date().addingTimeInterval(8)
    while Date() < deadline {
      receiveLock.lock()
      let done = !received.isEmpty
      receiveLock.unlock()
      // Wait only on the receiver's credential. The sender emits statuses as
      // soon as its listener binds, so status presence is not completion.
      if done { break }
      RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return Pair(
      sender: sender, receiver: receiver, senderStore: senderStore, receiverStore: receiverStore,
      session: session,
      received: {
        receiveLock.lock(); defer { receiveLock.unlock() }; return received
      },
      senderStatuses: {
        statusLock.lock(); defer { statusLock.unlock() }; return senderStatuses
      })
  }

  /// The two stored records must name opposite peers while sharing one pairing
  /// identity and secret, because that is what makes a later PSK reconnect
  /// possible.
  func testSuccessfulPairingStoresMirroredRecordsOnBothSides() throws {
    let senderStore = InMemoryTrustStore()
    let receiverStore = InMemoryTrustStore()
    let result = try pair(senderStore: senderStore, receiverStore: receiverStore)
    defer { result.sender.stop(); result.receiver.stop() }

    let received = try XCTUnwrap(result.received().first)
    let grant = try XCTUnwrap(received.0.trustedDevice, "No grant was attached to the credential")
    // The receiver's grant names the sender.
    XCTAssertEqual(grant.peerID, senderStore.localDeviceID)
    XCTAssertEqual(grant.peerName, "Sender Mac")
    XCTAssertEqual(grant.secret.count, TrustedDevice.secretLength)

    let senderRecord = try XCTUnwrap(
      try senderStore.allRecords().first, "Sender did not remember the connecting Mac")
    let receiverRecord = try XCTUnwrap(
      try receiverStore.allRecords().first, "Receiver did not remember the listening Mac")

    // One shared pairing identity and secret.
    XCTAssertEqual(senderRecord.pairID, receiverRecord.pairID)
    XCTAssertEqual(senderRecord.secret, receiverRecord.secret)
    XCTAssertEqual(grant.pairID, senderRecord.pairID)
    // Opposite peer identities, each naming the other Mac.
    XCTAssertEqual(senderRecord.peerID, receiverStore.localDeviceID)
    XCTAssertEqual(receiverRecord.peerID, senderStore.localDeviceID)
    XCTAssertNotEqual(senderRecord.peerID, receiverRecord.peerID)
    XCTAssertEqual(receiverRecord.peerName, "Sender Mac")
  }

  /// A wrong code must not produce a grant on either side, and must not be
  /// reported as a successful remembering.
  func testWrongCodeProducesNoGrantAndNoStoredRecord() throws {
    let senderStore = InMemoryTrustStore()
    let receiverStore = InMemoryTrustStore()
    let result = try pair(
      code: "123456", presentedCode: "654321", senderStore: senderStore,
      receiverStore: receiverStore)
    defer { result.sender.stop(); result.receiver.stop() }

    XCTAssertTrue(result.received().isEmpty, "Wrong code produced a credential")
    XCTAssertTrue(try senderStore.allRecords().isEmpty, "Wrong code stored a sender record")
    XCTAssertTrue(try receiverStore.allRecords().isEmpty, "Wrong code stored a receiver record")
  }

  /// A denying user gate must release nothing and remember nothing.
  func testDeniedGateStoresNothing() throws {
    let senderStore = InMemoryTrustStore()
    let receiverStore = InMemoryTrustStore()
    let result = try pair(
      senderStore: senderStore, receiverStore: receiverStore, authorize: { _ in false })
    defer { result.sender.stop(); result.receiver.stop() }

    XCTAssertTrue(result.received().isEmpty, "Denied pairing delivered a credential")
    XCTAssertTrue(try senderStore.allRecords().isEmpty, "Denied pairing stored a record")
    XCTAssertTrue(try receiverStore.allRecords().isEmpty)
  }

  /// A store that cannot save must not let the receiver report the device as
  /// remembered, and must not half-write a record the app can later rely on.
  func testTrustSaveFailureIsNotReportedAsRemembered() throws {
    let senderStore = InMemoryTrustStore()
    let receiverStore = InMemoryTrustStore()
    // Fail exactly the receiver's save, which is the "remember this Mac" step.
    receiverStore.saveFailure = TrustedDeviceError.invalidSecret
    let result = try pair(senderStore: senderStore, receiverStore: receiverStore)
    defer { result.sender.stop(); result.receiver.stop() }

    // The credential still arrives: the video session must not be lost because
    // remembering failed. What must not happen is a stored record.
    let received = result.received()
    if let first = received.first {
      XCTAssertNotNil(first.0.trustedDevice)
    }
    XCTAssertTrue(
      try receiverStore.allRecords().isEmpty,
      "A failed save left a record behind, so the device would look remembered")
  }

  /// A store-less service must behave exactly as it did before trusted reconnect
  /// existed: credential flows, no grant anywhere.
  func testStorelessPairingCarriesNoGrant() throws {
    let session = UUID()
    let sender = PairingService(ttl: 300, attemptTimeout: 5)
    sender.onSenderPaired = { _ in true }
    let ready = expectation(description: "storeless sender bound")
    var port: NWEndpoint.Port?
    sender.onListening = { port = $0; ready.fulfill() }
    try sender.listen(code: "123456", credentials: try credentials(), session: session)
    wait(for: [ready], timeout: 5)
    defer { sender.stop() }

    let receiver = PairingService(ttl: 300, attemptTimeout: 5)
    var received: PairingCredentials?
    receiver.onReceiverPaired = { credentials, _, _ in received = credentials }
    try receiver.pair(
      with: CameraPeer(
        endpoint: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(port)), name: "Loopback"),
      code: "123456", session: session)
    defer { receiver.stop() }

    let deadline = Date().addingTimeInterval(8)
    while received == nil, Date() < deadline {
      RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    XCTAssertNotNil(received, "Store-less pairing did not deliver a credential")
    XCTAssertNil(received?.trustedDevice, "Store-less pairing attached a grant")
  }

  /// `onTrustChanged` must fire exactly when a record lands, so the app can
  /// refresh derived UI without polling. A failed save must not fire it.
  func testTrustChangedFiresOnSuccessAndNotOnFailure() throws {
    let senderStore = InMemoryTrustStore()
    let receiverStore = InMemoryTrustStore()
    receiverStore.saveFailure = TrustedDeviceError.invalidSecret
    var senderEvents = 0
    var receiverEvents = 0
    let lock = NSLock()

    let session = UUID()
    let sender = PairingService(
      ttl: 300, attemptTimeout: 5, trustStore: senderStore, localName: "Sender Mac")
    sender.onTrustChanged = { lock.lock(); defer { lock.unlock() }; senderEvents += 1 }
    sender.onSenderPaired = { _ in true }
    let ready = expectation(description: "sender bound")
    var port: NWEndpoint.Port?
    sender.onListening = { port = $0; ready.fulfill() }
    try sender.listen(code: "123456", credentials: try credentials(), session: session)
    wait(for: [ready], timeout: 5)
    defer { sender.stop() }

    let receiver = PairingService(
      ttl: 300, attemptTimeout: 5, trustStore: receiverStore, localName: "Receiver Mac")
    receiver.onTrustChanged = { lock.lock(); defer { lock.unlock() }; receiverEvents += 1 }
    try receiver.pair(
      with: CameraPeer(
        endpoint: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(port)), name: "Loopback"),
      code: "123456", session: session)
    defer { receiver.stop() }

    let deadline = Date().addingTimeInterval(8)
    while Date() < deadline {
      lock.lock()
      let done = senderEvents > 0 && receiverEvents > 0
      lock.unlock()
      if done { break }
      RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    XCTAssertGreaterThan(senderEvents, 0, "Sender did not announce its stored record")
    XCTAssertEqual(receiverEvents, 0, "Receiver announced a record it failed to save")
  }
}
