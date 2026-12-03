import Foundation

/// Errors raised while validating a remembered-device record.
public enum TrustedDeviceError: LocalizedError, Equatable {
  /// The peer name was empty after trimming or longer than 100 characters.
  case invalidName
  /// The shared secret was not exactly 32 bytes.
  case invalidSecret

  public var errorDescription: String? {
    switch self {
    case .invalidName: return "That device name cannot be remembered."
    case .invalidSecret: return "That device key is not usable for a trusted connection."
    }
  }
}

/// One remembered peer.
///
/// `peerID` is the *other* Mac's stable device identifier. `pairID` names the
/// TLS pre-shared-key identity this record contributes and is what the owner
/// forgets. `secret` is 32 bytes of key material used only as a TLS-PSK. It is
/// never logged, never written to the wire, and never re-used as the per-session
/// video key.
///
/// Decoding routes through the validating initializer for the same reason
/// `PairingCredentials` does: records come back from storage that may have been
/// written by an older or damaged build, so a malformed record must be rejected
/// rather than trusted.
public struct TrustedDevice: Codable, Equatable {
  /// Longest accepted peer name, matching the pairing wire bound.
  public static let maximumNameLength = 100
  /// Exact secret length.
  public static let secretLength = 32

  public let pairID: UUID
  public let peerID: UUID
  public let peerName: String
  public let secret: Data

  /// Validates every field before the record can be stored or used.
  public init(pairID: UUID, peerID: UUID, peerName: String, secret: Data) throws {
    let cleaned = TrustedDevice.cleanName(peerName)
    guard !cleaned.isEmpty, cleaned.count <= TrustedDevice.maximumNameLength else {
      throw TrustedDeviceError.invalidName
    }
    guard secret.count == TrustedDevice.secretLength else {
      throw TrustedDeviceError.invalidSecret
    }
    self.pairID = pairID
    self.peerID = peerID
    self.peerName = cleaned
    self.secret = secret
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      pairID: container.decode(UUID.self, forKey: .pairID),
      peerID: container.decode(UUID.self, forKey: .peerID),
      peerName: container.decode(String.self, forKey: .peerName),
      secret: container.decode(Data.self, forKey: .secret))
  }

  /// Trims whitespace and drops control characters so the bounds check is not
  /// defeated by leading newlines or trailing tabs.
  static func cleanName(_ name: String) -> String {
    String(
      String.UnicodeScalarView(
        name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
    ).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

/// Storage for remembered devices.
///
/// The app supplies the Keychain-backed implementation; tests and previews use
/// an in-memory one. The protocol deliberately exposes only whole-record
/// operations: there is no partial update, so a record's secret can never be
/// replaced without re-validating the record.
public protocol PairingTrustStore: AnyObject {
  /// This Mac's stable identity. Stable across launches and reinstalls of the
  /// pairing state; advertised in Bonjour TXT records as a lookup hint only.
  var localDeviceID: UUID { get }
  func allRecords() throws -> [TrustedDevice]
  func record(forPeerID: UUID) throws -> TrustedDevice?
  func save(_ record: TrustedDevice) throws
  func remove(pairID: UUID) throws
}
