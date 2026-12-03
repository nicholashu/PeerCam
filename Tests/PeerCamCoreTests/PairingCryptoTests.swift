import CryptoKit
import XCTest

@testable import PeerCamCore

/// Focused checks for the six-digit SPAKE2 pairing module.
final class PairingCryptoTests: XCTestCase {
  /// Fixed context standing in for the server/client nonces supplied by the
  /// caller. Two distinct values model two distinct pairing sessions.
  private func context(_ byte: UInt8) -> Data {
    Data(repeating: byte, count: 64)
  }

  private func transcript(_ label: String) -> Data {
    Data("PeerCam-v3/transcript/\(label)".utf8)
  }

  /// Runs a full exchange and returns both sides' keys.
  private func completeExchange(
    code: String,
    receiverContext: Data = Data(repeating: 0x11, count: 64),
    senderContext: Data? = nil,
    transcript: Data? = nil
  ) throws -> (receiver: PairingKeys, sender: PairingKeys, received: Data, sent: Data) {
    let sharedTranscript = transcript ?? self.transcript("basic")
    let receiver = try PairingPAKE(role: .receiver, code: code, context: receiverContext)
    let sender = try PairingPAKE(
      role: .sender, code: code,
      context: senderContext ?? receiverContext)

    let receiverKeys = try receiver.deriveKeys(
      peerMessage: sender.message, transcript: sharedTranscript)
    let senderKeys = try sender.deriveKeys(
      peerMessage: receiver.message, transcript: sharedTranscript)
    return (receiverKeys, senderKeys, receiver.message, sender.message)
  }

  func testSameCodeAgreesOnConfirmationAndWrapping() throws {
    let keys = try completeExchange(code: "428913")

    // Each side must accept the other side's tag, and only for that role.
    let receiverTag = keys.receiver.confirmation(for: .receiver)
    let senderTag = keys.sender.confirmation(for: .sender)
    XCTAssertEqual(receiverTag.count, 32)
    XCTAssertTrue(keys.sender.verifyConfirmation(receiverTag, from: .receiver))
    XCTAssertTrue(keys.receiver.verifyConfirmation(senderTag, from: .sender))

    // A tag minted for one role must not validate as the other role: the role
    // label is part of the MAC input.
    XCTAssertFalse(keys.sender.verifyConfirmation(receiverTag, from: .sender))
    XCTAssertFalse(keys.receiver.verifyConfirmation(senderTag, from: .receiver))

    // Sealed payloads round-trip across the two independently derived keys.
    let payload = Data("session-key-material".utf8)
    let sealed = try keys.receiver.seal(payload)
    XCTAssertEqual(try keys.sender.open(sealed), payload)
    let reply = try keys.sender.seal(Data("ack".utf8))
    XCTAssertEqual(try keys.receiver.open(reply), Data("ack".utf8))
  }

  func testWrongCodeFailsBeforeAnyKeyIsUsable() throws {
    let receiver = try PairingPAKE(role: .receiver, code: "100000", context: context(0x11))
    let sender = try PairingPAKE(role: .sender, code: "100001", context: context(0x11))
    let sharedTranscript = transcript("wrong-code")

    // Both sides still produce a SPAKE2 key; the discrepancy surfaces as
    // mutually failing confirmation rather than as a protocol error.
    let receiverKeys = try receiver.deriveKeys(
      peerMessage: sender.message, transcript: sharedTranscript)
    let senderKeys = try sender.deriveKeys(
      peerMessage: receiver.message, transcript: sharedTranscript)

    XCTAssertFalse(
      senderKeys.verifyConfirmation(receiverKeys.confirmation(for: .receiver), from: .receiver))
    XCTAssertFalse(
      receiverKeys.verifyConfirmation(senderKeys.confirmation(for: .sender), from: .sender))
  }

  func testReplayAcrossNoncesOrTranscriptFails() throws {
    // Same code, different context: the two sessions must not interoperate.
    let receiverA = try PairingPAKE(role: .receiver, code: "246810", context: context(0xA1))
    let senderB = try PairingPAKE(role: .sender, code: "246810", context: context(0xB2))
    let crossKeys = try receiverA.deriveKeys(peerMessage: senderB.message, transcript: transcript("cross"))
    let crossSenderKeys = try senderB.deriveKeys(peerMessage: receiverA.message, transcript: transcript("cross"))
    XCTAssertFalse(
      crossSenderKeys.verifyConfirmation(crossKeys.confirmation(for: .receiver), from: .receiver))

    // Same code and context, different transcript: the derived keys differ, so
    // a tag captured from one transcript must not verify under another.
    let honest = try completeExchange(code: "246810", transcript: transcript("honest"))
    let tampered = try completeExchange(code: "246810", transcript: transcript("tampered"))
    XCTAssertFalse(
      tampered.sender.verifyConfirmation(honest.receiver.confirmation(for: .receiver), from: .receiver))

    // Ciphertext sealed under one transcript must not open under another even
    // though both sides share the same secret.
    let sealed = try honest.receiver.seal(Data("bound".utf8))
    XCTAssertThrowsError(try tampered.sender.open(sealed)) { error in
      XCTAssertEqual(error as? PairingError, .openFailed)
    }
  }

  func testMalformedPAKEMessagesAreRejected() throws {
    // Wrong-length messages must be rejected. Each needs a fresh endpoint
    // because a failed derive consumes the attempt by design.
    for length in [0, 1, 31, 33, 64, 1024] {
      let receiver = try PairingPAKE(role: .receiver, code: "135790", context: context(0x11))
      XCTAssertThrowsError(
        try receiver.deriveKeys(
          peerMessage: Data(repeating: 0, count: length), transcript: transcript("malformed"))
      ) { error in
        XCTAssertEqual(error as? PairingError, .invalidPeerMessage)
      }
    }

    // A well-sized but off-curve message must fail inside SPAKE2. y = 2 is a
    // non-residue on Edwards25519, so it has no valid x and cannot decode.
    // (Note that y = 0 does decode as a low-order point, so all-zero bytes are
    // deliberately not used here.)
    let receiver = try PairingPAKE(role: .receiver, code: "135790", context: context(0x11))
    var offCurve = Data(repeating: 0, count: 32)
    offCurve[0] = 0x02
    XCTAssertThrowsError(
      try receiver.deriveKeys(peerMessage: offCurve, transcript: transcript("offcurve"))
    ) { error in
      XCTAssertEqual(error as? PairingError, .handshakeFailed)
    }

    // A rejected message must not permit a second probe with a valid one.
    let consumed = try PairingPAKE(role: .receiver, code: "135790", context: context(0x11))
    let validPeer = try PairingPAKE(role: .sender, code: "135790", context: context(0x11))
    XCTAssertThrowsError(
      try consumed.deriveKeys(peerMessage: Data(repeating: 0, count: 31), transcript: transcript("consume"))
    )
    XCTAssertThrowsError(
      try consumed.deriveKeys(peerMessage: validPeer.message, transcript: transcript("consume"))
    ) { error in
      XCTAssertEqual(error as? PairingError, .exchangeNotReady)
    }
  }

  func testSingleUseGuardsRejectRegenerationAndReuse() throws {
    let receiver = try PairingPAKE(role: .receiver, code: "975310", context: context(0x11))
    // init publishes a well-formed message; there is no generate step to skip.
    XCTAssertEqual(receiver.message.count, 32)

    let sender = try PairingPAKE(role: .sender, code: "975310", context: context(0x11))
    _ = try receiver.deriveKeys(peerMessage: sender.message, transcript: transcript("once"))

    // A completed exchange must not derive again, even with a valid message.
    XCTAssertThrowsError(
      try receiver.deriveKeys(peerMessage: sender.message, transcript: transcript("once"))
    ) { error in
      XCTAssertEqual(error as? PairingError, .exchangeNotReady)
    }
  }

  func testTamperedCiphertextIsRejected() throws {
    let keys = try completeExchange(code: "111213")
    let payload = Data("payload-that-must-not-change".utf8)
    let sealed = try keys.receiver.seal(payload)
    // AES-GCM combined form is 12-byte nonce + ciphertext + 16-byte tag.
    XCTAssertEqual(sealed.count, 12 + payload.count + 16)

    // Flip a bit in the body, in the tag, and truncate: all must fail closed.
    var bodyFlip = sealed
    bodyFlip[12] ^= 0x01
    XCTAssertThrowsError(try keys.sender.open(bodyFlip)) { error in
      XCTAssertEqual(error as? PairingError, .openFailed)
    }
    var tagFlip = sealed
    tagFlip[tagFlip.count - 1] ^= 0x80
    XCTAssertThrowsError(try keys.sender.open(tagFlip)) { error in
      XCTAssertEqual(error as? PairingError, .openFailed)
    }
    XCTAssertThrowsError(try keys.sender.open(sealed.dropLast())) { error in
      XCTAssertEqual(error as? PairingError, .openFailed)
    }
    XCTAssertThrowsError(try keys.sender.open(Data())) { error in
      XCTAssertEqual(error as? PairingError, .openFailed)
    }
  }

  func testConfirmationTagLengthIsEnforcedBeforeComparison() throws {
    let keys = try completeExchange(code: "555666")
    let valid = keys.receiver.confirmation(for: .receiver)
    for length in [0, 1, 31, 33, 64] {
      XCTAssertFalse(
        keys.sender.verifyConfirmation(Data(repeating: 0, count: length), from: .receiver))
    }
    XCTAssertFalse(
      keys.sender.verifyConfirmation(valid + Data([0x00]), from: .receiver))
  }

  func testPairingCodeValidationAcceptsOnlySixAsciiDigits() throws {
    XCTAssertEqual(try PairingCode.validate("000000"), "000000")
    XCTAssertEqual(try PairingCode.validate("123456"), "123456")
    // Leading zeros are significant: the code is a string, not a number.
    XCTAssertEqual(try PairingCode.validate("012345"), "012345")
    // Only outer whitespace is tolerated.
    XCTAssertEqual(try PairingCode.validate("  012345\n"), "012345")

    // Look-alike digits from other scripts must not be folded to ASCII, and
    // interior whitespace or extra characters must not be tolerated.
    let rejected: [String] = [
      "", "12345", "1234567", "12 3456", "12345a", "-12345",
      "\u{FF11}\u{FF12}\u{FF13}\u{FF14}\u{FF15}\u{FF16}",  // fullwidth digits
      "12345\u{FF16}",
      "\u{0661}\u{0662}\u{0663}\u{0664}\u{0665}\u{0666}",  // Arabic-Indic digits
      "123456\n789", " ", "12\u{3000}3456",
    ]
    for code in rejected {
      XCTAssertThrowsError(try PairingCode.validate(code), "expected rejection of \(code)") { error in
        XCTAssertEqual(error as? PairingError, .invalidCode)
      }
    }
  }

  func testGeneratedCodesAreWellFormedAndCoverTheRange() throws {
    var seen = Set<String>()
    for _ in 0..<400 {
      let code = try PairingCode.generate()
      XCTAssertEqual(code.utf8.count, 6)
      XCTAssertTrue(code.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 })
      // Round-trips through validation and rejects nothing valid.
      XCTAssertEqual(try PairingCode.validate(code), code)
      seen.insert(code)
    }
    // 400 uniform draws over a million values collide only in vanishing cases;
    // a constant generator or a stuck low-order value would show up here.
    XCTAssertGreaterThan(seen.count, 380)
  }
}
