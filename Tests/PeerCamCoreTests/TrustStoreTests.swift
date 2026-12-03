import XCTest
@testable import PeerCamCore

/// Failure modes of the remembered-device record and the store contract.
final class TrustStoreTests: XCTestCase {
  private func secret(_ byte: UInt8) -> Data { Data(repeating: byte, count: 32) }

  func testRecordRejectsSecretLengthOffByOneAtBothEnds() throws {
    // 32 bytes is the only accepted length; 31 and 33 are both rejected, so a
    // truncated or padded key cannot be persisted and later offered as a PSK.
    XCTAssertNoThrow(
      try TrustedDevice(
        pairID: UUID(), peerID: UUID(), peerName: "Mac", secret: secret(0x01)))
    XCTAssertThrowsError(
      try TrustedDevice(pairID: UUID(), peerID: UUID(), peerName: "Mac", secret: Data(repeating: 1, count: 31))
    ) { error in
      XCTAssertEqual(error as? TrustedDeviceError, .invalidSecret)
    }
    XCTAssertThrowsError(
      try TrustedDevice(pairID: UUID(), peerID: UUID(), peerName: "Mac", secret: Data(repeating: 1, count: 33))
    ) { error in
      XCTAssertEqual(error as? TrustedDeviceError, .invalidSecret)
    }
    XCTAssertThrowsError(
      try TrustedDevice(pairID: UUID(), peerID: UUID(), peerName: "Mac", secret: Data())
    )
  }

  func testRecordRejectsNameBoundariesAndControlCharacters() throws {
    let pairID = UUID()
    let peerID = UUID()
    // 100 characters is the wire maximum and must pass.
    let longest = String(repeating: "a", count: TrustedDevice.maximumNameLength)
    XCTAssertEqual(
      try TrustedDevice(pairID: pairID, peerID: peerID, peerName: longest, secret: secret(0x02)).peerName,
      longest)
    // 101 must fail rather than be silently truncated at construction.
    XCTAssertThrowsError(
      try TrustedDevice(
        pairID: pairID, peerID: peerID, peerName: longest + "a", secret: secret(0x02))
    ) { error in
      XCTAssertEqual(error as? TrustedDeviceError, .invalidName)
    }
    // Whitespace-only and control-character-only names normalize to empty and
    // are rejected, so no nameless peer can be stored.
    XCTAssertThrowsError(
      try TrustedDevice(
        pairID: pairID, peerID: peerID, peerName: "  \n\t ", secret: secret(0x02)))
    // A name with embedded control characters drops them rather than storing
    // them verbatim, while surrounding whitespace is trimmed.
    let noisy = try TrustedDevice(
      pairID: pairID, peerID: peerID, peerName: "  Mac\u{0}Book\u{7} Pro  ", secret: secret(0x02))
    XCTAssertEqual(noisy.peerName, "MacBook Pro")
  }

  func testDecodingRejectsMalformedStoredRecord() throws {
    // A record written by an older or damaged build must not be trusted: the
    // decoder routes through validation instead of accepting the fields as-is.
    let pairID = UUID()
    let peerID = UUID()
    let good = try TrustedDevice(
      pairID: pairID, peerID: peerID, peerName: "Mac", secret: secret(0x03))
    let encoded = try JSONEncoder().encode(good)
    XCTAssertEqual(try JSONDecoder().decode(TrustedDevice.self, from: encoded), good)

    let shortSecret = """
    {"pairID":"\(pairID.uuidString)","peerID":"\(peerID.uuidString)","peerName":"Mac","secret":"AAAA"}
    """
    XCTAssertThrowsError(
      try JSONDecoder().decode(TrustedDevice.self, from: Data(shortSecret.utf8)))

    let emptyName = """
    {"pairID":"\(pairID.uuidString)","peerID":"\(peerID.uuidString)","peerName":"","secret":"\(secret(0x03).base64EncodedString())"}
    """
    XCTAssertThrowsError(
      try JSONDecoder().decode(TrustedDevice.self, from: Data(emptyName.utf8)))
  }
}

/// In-memory store used by the focused reconnect checks. It mirrors the
/// Keychain store's semantics, including the ability to fail a save so the
/// "remembering failed" path can be exercised.
final class InMemoryTrustStore: PairingTrustStore {
  let localDeviceID: UUID
  private var records: [UUID: TrustedDevice] = [:]
  /// When set, every save throws this error instead of storing.
  var saveFailure: Error?
  private(set) var saveCount = 0
  private(set) var removeCount = 0
  /// Optional delay, so a test can observe behaviour mid-save.
  var saveDelay: TimeInterval = 0

  init(localDeviceID: UUID = UUID(), records: [TrustedDevice] = []) {
    self.localDeviceID = localDeviceID
    for record in records { self.records[record.pairID] = record }
  }

  func allRecords() throws -> [TrustedDevice] { Array(records.values) }

  func record(forPeerID peerID: UUID) throws -> TrustedDevice? {
    records.values.first { $0.peerID == peerID }
  }

  func save(_ record: TrustedDevice) throws {
    saveCount += 1
    if saveDelay > 0 { Thread.sleep(forTimeInterval: saveDelay) }
    if let saveFailure { throw saveFailure }
    records[record.pairID] = record
  }

  func remove(pairID: UUID) throws {
    removeCount += 1
    records.removeValue(forKey: pairID)
  }
}
