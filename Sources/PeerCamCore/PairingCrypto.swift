import CryptoKit
import Foundation
import PeerCamCrypto
import Security

/// Errors surfaced by six-digit pairing.
public enum PairingError: LocalizedError, Equatable {
  /// The pairing code was not exactly six ASCII digits.
  case invalidCode
  /// The exchange is not in a state that allows this operation; in practice
  /// this means `deriveKeys` was already called on a spent endpoint.
  case exchangeNotReady
  /// The peer message was not a well-formed SPAKE2 message.
  case invalidPeerMessage
  /// The SPAKE2 exchange failed, which happens when the codes differ.
  case handshakeFailed
  /// A confirmation tag did not match, or was not 32 bytes.
  case confirmationFailed
  /// The AEAD ciphertext was malformed or failed authentication.
  case openFailed
  /// The system random source failed.
  case randomFailure

  public var errorDescription: String? {
    switch self {
    case .invalidCode: return "Enter the six-digit pairing code shown on the other Mac."
    case .exchangeNotReady: return "This pairing attempt is no longer valid."
    case .invalidPeerMessage: return "The other Mac sent a malformed pairing message."
    case .handshakeFailed: return "The pairing code did not match."
    case .confirmationFailed: return "The other Mac could not prove it knows the pairing code."
    case .openFailed: return "The paired message could not be opened."
    case .randomFailure: return "macOS could not create a secure pairing code."
    }
  }
}

/// Six-digit pairing code helpers.
public enum PairingCode {
  /// Number of digits in a pairing code.
  public static let digitCount = 6
  /// Largest code value, inclusive.
  public static let maximumValue: UInt32 = 999_999

  /// Generates a uniformly distributed code in `000000...999999`.
  ///
  /// Rejection sampling keeps the distribution flat: values above the largest
  /// multiple of one million that fits in `UInt32` are discarded rather than
  /// folded, which would bias the low codes.
  public static func generate() throws -> String {
    // 4_294_000_000 = 4294 * 1_000_000 is the largest multiple of one million
    // that fits in UInt32, so 0..<4_294_000_000 maps evenly onto six digits.
    let limit: UInt32 = 4_294_000_000
    while true {
      var bytes = [UInt8](repeating: 0, count: 4)
      guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
        throw PairingError.randomFailure
      }
      let value = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16
        | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
      guard value < limit else { continue }
      return String(format: "%06u", value % 1_000_000)
    }
  }

  /// Validates and normalizes a user-entered code.
  ///
  /// Surrounding whitespace is tolerated because the code is read off another
  /// screen, but the digits themselves must be six plain ASCII digits. Unicode
  /// look-alike digits are rejected rather than folded to ASCII.
  public static func validate(_ code: String) throws -> String {
    let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.utf8.count == digitCount else { throw PairingError.invalidCode }
    guard trimmed.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else {
      throw PairingError.invalidCode
    }
    return trimmed
  }
}

/// One side of a SPAKE2 pairing exchange.
///
/// The type is single-use by construction: `message` may be produced once and
/// `deriveKeys` may be called once. Any reuse throws rather than silently
/// reusing key material.
public final class PairingPAKE {
  /// Which side of the exchange this endpoint is performing.
  public enum Role: Sendable {
    /// Enters the code and receives a video stream.
    case receiver
    /// Displays the code and sends the video stream.
    case sender

    /// BoringSSL role code for this side.
    var boringsslRole: Int32 {
      switch self {
      case .receiver: return Int32(PEERCAM_ROLE_RECEIVER)
      case .sender: return Int32(PEERCAM_ROLE_SENDER)
      }
    }
  }

  /// The role this endpoint is performing.
  public let role: Role
  /// This endpoint's SPAKE2 message, produced exactly once during `init`.
  public let message: Data

  /// BoringSSL SPAKE2 state, held as an opaque pointer. The C header declares
  /// the context as an incomplete type, so Swift sees no layout for it.
  private var context: OpaquePointer?
  private var keysDerived = false

  /// Creates a pairing endpoint bound to `code` and `context`.
  ///
  /// `context` must be identical on both endpoints on pain of a failed
  /// handshake. It carries the server nonce, client nonce and transcript root.
  ///
  /// The endpoint's SPAKE2 message is generated here and published as
  /// `message`, so there is no window in which a half-built endpoint could be
  /// exchanged.
  public init(role: Role, code: String, context: Data) throws {
    let normalized = try PairingCode.validate(code)
    self.role = role

    let codeBytes = Array(normalized.utf8)
    let contextBytes = Array(context)
    let raw = codeBytes.withUnsafeBufferPointer { codeBuffer in
      contextBytes.withUnsafeBufferPointer { contextBuffer in
        peercam_spake2_new(
          role.boringsslRole,
          codeBuffer.baseAddress,
          codeBuffer.count,
          contextBuffer.isEmpty ? nil : contextBuffer.baseAddress,
          contextBuffer.count)
      }
    }
    guard let raw else { throw PairingError.handshakeFailed }
    self.context = raw

    var output = [UInt8](repeating: 0, count: Int(PEERCAM_SPAKE2_MAX_MSG))
    var outputLength = 0
    let ok = output.withUnsafeMutableBufferPointer { buffer in
      peercam_spake2_generate(raw, buffer.baseAddress, buffer.count, &outputLength)
    }
    guard ok == 1, outputLength == Int(PEERCAM_SPAKE2_MAX_MSG) else {
      peercam_spake2_free(raw)
      self.context = nil
      throw PairingError.handshakeFailed
    }
    self.message = Data(output.prefix(outputLength))
    secureWipe(&output)
  }

  deinit {
    if let context {
      peercam_spake2_free(context)
    }
  }

  /// Completes the exchange and derives the pairing keys.
  ///
  /// Strictly single-use: entering this method consumes the endpoint, so a
  /// rejected peer message cannot be followed by another probe against the same
  /// exchange state. Callers that need to retry must start a new pairing.
  ///
  /// `transcript` is the full ordered transcript both endpoints agree on; it is
  /// hashed into the salt and bound as AEAD additional data.
  public func deriveKeys(peerMessage: Data, transcript: Data) throws -> PairingKeys {
    guard !keysDerived else { throw PairingError.exchangeNotReady }
    guard let context else { throw PairingError.exchangeNotReady }
    // Consume the attempt before touching the peer bytes.
    keysDerived = true
    guard peerMessage.count == Int(PEERCAM_SPAKE2_MAX_MSG) else {
      throw PairingError.invalidPeerMessage
    }

    let peerBytes = Array(peerMessage)
    var sharedKey = [UInt8](repeating: 0, count: Int(PEERCAM_SPAKE2_MAX_KEY))
    var sharedKeyLength = 0
    let ok = peerBytes.withUnsafeBufferPointer { peerBuffer in
      sharedKey.withUnsafeMutableBufferPointer { keyBuffer in
        peercam_spake2_process(
          context, peerBuffer.baseAddress, peerBuffer.count,
          keyBuffer.baseAddress, keyBuffer.count, &sharedKeyLength)
      }
    }
    guard ok == 1, sharedKeyLength > 0 else { throw PairingError.handshakeFailed }

    let shared = Data(sharedKey.prefix(sharedKeyLength))
    secureWipe(&sharedKey)
    return try PairingKeys(sharedSecret: shared, transcript: transcript)
  }

  private func secureWipe(_ bytes: inout [UInt8]) {
    guard !bytes.isEmpty else { return }
    bytes.withUnsafeMutableBytes { raw in
      guard let base = raw.baseAddress else { return }
      _ = memset_s(base, raw.count, 0, raw.count)
    }
  }
}

/// Derived key material for one pairing, plus confirmation and AEAD helpers.
public struct PairingKeys {
  /// Direction labels bound into each confirmation tag, so a tag produced for
  /// one role cannot be replayed as the other role's tag.
  private static let confirmationContext = "PeerCam-v3/key-confirm"
  private static let wrapContext = "PeerCam-v3/key-wrap"

  private let confirmationKey: SymmetricKey
  private let wrapKey: SymmetricKey
  private let transcriptHash: Data

  /// Derives the confirmation and wrapping keys with HKDF-SHA256.
  ///
  /// The salt is SHA-256 over the full transcript, which binds both endpoints
  /// to the exact nonces and messages they agreed on.
  init(sharedSecret: Data, transcript: Data) throws {
    let salt = Data(SHA256.hash(data: transcript))
    let secretBytes = Array(sharedSecret)
    let confirmationBytes = Array(Self.confirmationContext.utf8)
    let wrapBytes = Array(Self.wrapContext.utf8)

    let confirmation = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: sharedSecret),
      salt: salt,
      info: confirmationBytes,
      outputByteCount: 32)
    let wrap = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: sharedSecret),
      salt: salt,
      info: wrapBytes,
      outputByteCount: 32)

    self.confirmationKey = confirmation
    self.wrapKey = wrap
    self.transcriptHash = salt

    secureZero(secretBytes)
  }

  /// Computes the 32-byte confirmation tag this endpoint sends to its peer.
  ///
  /// The tag is `HMAC-SHA256(confirmationKey, roleLabel || transcriptHash)`, so
  /// it proves possession of the shared key and binds the role and transcript.
  public func confirmation(for role: PairingPAKE.Role) -> Data {
    var input = Data(Self.roleLabel(role).utf8)
    input.append(transcriptHash)
    return Data(HMAC<SHA256>.authenticationCode(for: input, using: confirmationKey))
  }

  /// Verifies a 32-byte confirmation tag from `role` in constant time.
  ///
  /// CryptoKit's HMAC verification compares the full tag in constant time, so
  /// a wrong tag cannot be discovered byte by byte. Short or oversized tags are
  /// rejected without comparing.
  public func verifyConfirmation(_ tag: Data, from role: PairingPAKE.Role) -> Bool {
    guard tag.count == 32 else { return false }
    var input = Data(Self.roleLabel(role).utf8)
    input.append(transcriptHash)
    return HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: input, using: confirmationKey)
  }

  /// Seals `plaintext` with AES-GCM, returning the combined representation.
  ///
  /// The transcript hash is the additional authenticated data, so a ciphertext
  /// sealed under one transcript cannot be opened under another.
  public func seal(_ plaintext: Data) throws -> Data {
    do {
      let sealed = try AES.GCM.seal(plaintext, using: wrapKey, authenticating: transcriptHash)
      guard let combined = sealed.combined else { throw PairingError.openFailed }
      return combined
    } catch let error as PairingError {
      throw error
    } catch {
      throw PairingError.openFailed
    }
  }

  /// Opens an AES-GCM combined ciphertext produced by `seal`.
  public func open(_ ciphertext: Data) throws -> Data {
    do {
      let box = try AES.GCM.SealedBox(combined: ciphertext)
      return try AES.GCM.open(box, using: wrapKey, authenticating: transcriptHash)
    } catch {
      throw PairingError.openFailed
    }
  }

  private static func roleLabel(_ role: PairingPAKE.Role) -> String {
    switch role {
    case .receiver: return "PeerCam-v3/key-confirm/receiver"
    case .sender: return "PeerCam-v3/key-confirm/sender"
    }
  }

  private func secureZero(_ bytes: [UInt8]) {
    guard !bytes.isEmpty else { return }
    var copy = bytes
    copy.withUnsafeMutableBytes { raw in
      guard let base = raw.baseAddress else { return }
      _ = memset_s(base, raw.count, 0, raw.count)
    }
  }
}
