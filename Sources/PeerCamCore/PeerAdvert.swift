import Foundation
import Network

/// Bonjour TXT entries PeerCam advertises, and the parsing used when browsing.
///
/// Every value here is a public *lookup hint*. `deviceID` lets a browsing Mac
/// find a remembered record quickly, and nothing more: it travels in the clear,
/// any peer can claim an arbitrary value, and no authorization decision may rest
/// on it. Authority comes from the per-record TLS-PSK on the trusted-reconnect
/// service, or from the SPAKE2 transcript during first pairing.
enum PeerCamTXT {
  static let deviceIDKey = "deviceID"
  static let nameKey = "name"

  /// Reads the TXT dictionary carried on a browse result.
  ///
  /// `NWBrowser.Result.metadata` is the only place Bonjour TXT entries surface,
  /// so a result that omits metadata yields no hints rather than failing the
  /// whole discovery pass.
  static func records(from result: NWBrowser.Result) -> NWTXTRecord? {
    guard case let .bonjour(txt) = result.metadata else { return nil }
    return txt
  }

  /// Parses the advertised device identifier. Returns nil for a missing,
  /// malformed, or non-UUID entry rather than inventing an identity.
  static func deviceID(from txt: NWTXTRecord?) -> UUID? {
    guard let raw = string(for: deviceIDKey, in: txt), !raw.isEmpty else { return nil }
    return UUID(uuidString: raw)
  }

  /// Parses the advertised display name, bounded to the wire maximum so a
  /// hostile advertisement cannot inject an enormous label into the UI.
  static func name(from txt: NWTXTRecord?, fallback: String) -> String {
    guard let raw = string(for: nameKey, in: txt) else { return fallback }
    let cleaned = TrustedDevice.cleanName(raw)
    guard !cleaned.isEmpty else { return fallback }
    return String(cleaned.prefix(TrustedDevice.maximumNameLength))
  }

  /// Reads a TXT entry as text. A binary or empty entry yields nil rather than a
  /// lossy conversion.
  private static func string(for key: String, in txt: NWTXTRecord?) -> String? {
    guard let entry = txt?.getEntry(for: key) else { return nil }
    switch entry {
    case .string(let value): return value
    case .data(let data): return String(data: data, encoding: .utf8)
    case .none, .empty: return nil
    @unknown default: return nil
    }
  }
}
