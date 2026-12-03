import XCTest
import Network
@testable import PeerCamCore

/// The saved-device lookup depends entirely on Bonjour TXT metadata reaching the
/// browser. A plain `.bonjour` descriptor silently yields results whose metadata
/// is empty, which would degrade every advertised device identifier to nil and
/// make remembered reconnect unreachable through discovery.
///
/// This uses the real Bonjour stack rather than a stubbed result, because the
/// failure mode is in Network.framework's descriptor handling, not in our
/// parsing.
final class BonjourTXTMetadataTests: XCTestCase {
  /// A service advertising a device identifier must surface that identifier to a
  /// browser using the TXT-record descriptor.
  func testBrowserReceivesAdvertisedDeviceIdentifier() throws {
    let queue = DispatchQueue(label: "test.txtmetadata")
    let deviceID = UUID()
    let serviceName = "TXTProbe-\(UUID().uuidString.prefix(8))"
    // A distinct type keeps this probe from colliding with a real PeerCam
    // session running on the same machine.
    let type = "_peercam-txtprobe._tcp"

    let listener = try NWListener(using: .tcp)
    var txt = NWTXTRecord()
    txt[PeerCamTXT.deviceIDKey] = deviceID.uuidString
    listener.service = NWListener.Service(name: serviceName, type: type, txtRecord: txt)
    let listening = expectation(description: "probe listener ready")
    listener.stateUpdateHandler = { if case .ready = $0 { listening.fulfill() } }
    listener.newConnectionHandler = { $0.cancel() }
    listener.start(queue: queue)
    defer { listener.cancel() }
    wait(for: [listening], timeout: 5)

    let parameters = NWParameters.tcp
    parameters.includePeerToPeer = true
    let browser = NWBrowser(
      for: .bonjourWithTXTRecord(type: type, domain: nil), using: parameters)
    defer { browser.cancel() }
    let found = expectation(description: "device identifier observed")
    found.assertForOverFulfill = false
    browser.browseResultsChangedHandler = { results, _ in
      for result in results {
        let txt = PeerCamTXT.records(from: result)
        if PeerCamTXT.deviceID(from: txt) == deviceID { found.fulfill() }
      }
    }
    browser.stateUpdateHandler = { if case .failed = $0 { found.fulfill() } }
    browser.start(queue: queue)
    wait(for: [found], timeout: 20)
    // If the descriptor were wrong, the identifier would read as nil here.
    let observed = browser.browseResults.contains { result in
      PeerCamTXT.deviceID(from: PeerCamTXT.records(from: result)) == deviceID
    }
    XCTAssertTrue(observed, "Advertised device identifier never reached browse metadata")
  }

  /// A TXT entry that is not a UUID must read as nil rather than as a bogus
  /// identity, so a hostile advertisement cannot alias a remembered device.
  func testMalformedAdvertisedIdentifierIsRejected() throws {
    var txt = NWTXTRecord()
    txt[PeerCamTXT.deviceIDKey] = "not-a-uuid"
    XCTAssertNil(PeerCamTXT.deviceID(from: txt))
    var empty = NWTXTRecord()
    empty[PeerCamTXT.deviceIDKey] = ""
    XCTAssertNil(PeerCamTXT.deviceID(from: empty))
    XCTAssertNil(PeerCamTXT.deviceID(from: NWTXTRecord()))
  }

  /// Advertised names are bounded before they reach the UI.
  func testAdvertisedNameIsBounded() throws {
    var txt = NWTXTRecord()
    txt[PeerCamTXT.nameKey] = String(repeating: "n", count: 200)
    let name = PeerCamTXT.name(from: txt, fallback: "fallback")
    XCTAssertEqual(name.count, TrustedDevice.maximumNameLength)
    var empty = NWTXTRecord()
    empty[PeerCamTXT.nameKey] = "   "
    XCTAssertEqual(PeerCamTXT.name(from: empty, fallback: "fallback"), "fallback")
  }
}
