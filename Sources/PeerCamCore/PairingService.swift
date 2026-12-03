import Foundation
import Network
import Security
import os

// MARK: - Errors

/// Errors raised while validating pairing credentials, or before a pairing
/// attempt is allowed to start.
public enum PairingSetupError: LocalizedError, Equatable {
  /// The stream service name was not a UUID.
  case invalidServiceName
  /// The advertised camera name was not within 1...100 characters.
  case invalidCameraName
  /// The resolution is not on the version 3 allowlist.
  case invalidResolution
  /// The pairing code was displayed too long ago.
  case codeExpired
  /// Three attempts against this code were already admitted.
  case tooManyAttempts
  /// This code already completed one pairing.
  case codeAlreadyUsed

  public var errorDescription: String? {
    switch self {
    case .invalidServiceName:
      return "The pairing session used an invalid stream identifier."
    case .invalidCameraName:
      return "The camera name must be between 1 and 100 characters."
    case .invalidResolution:
      return "That video size is not supported for pairing."
    case .codeExpired:
      return "That pairing code has expired. Show a new code on the other Mac."
    case .tooManyAttempts:
      return "Too many pairing attempts. Show a new code on the other Mac."
    case .codeAlreadyUsed:
      return "That pairing code was already used. Show a new code on the other Mac."
    }
  }
}

// MARK: - Credentials

/// Everything a paired sending Mac needs in order to publish video.
///
/// The stream key is the only secret here. It is released exactly once, inside
/// an AEAD-wrapped frame, and only after the sending peer proved it knows the
/// six-digit code.
public struct PairingCredentials: Codable, Equatable {
  public let streamKey: String
  public let streamServiceName: String
  public let cameraName: String
  public let resolution: VideoResolution
  /// A grant the listening Mac attaches to the final accepted frame, asking the
  /// connecting Mac to remember it.
  ///
  /// Present only when the listener has a trust store *and* the user gate
  /// approved the pairing. `peerID` is always the listener's own device
  /// identifier, so the receiver's record names the Mac it actually paired with.
  public let trustedDevice: TrustedDevice?

  /// Validates every field, normalizing the ones the wire allows to vary.
  ///
  /// `streamKey` is validated by `WireProtocol.keyBytes`, the single source of
  /// truth for the 32-character hex shape; separators are dropped so a stored
  /// credential is always directly usable as key material.
  /// `streamServiceName` must parse as a UUID and is normalized to its canonical
  /// form so both Macs agree on the advertised Bonjour name.
  /// `cameraName` must survive trimming as 1...100 characters.
  public init(
    streamKey: String,
    streamServiceName: String,
    cameraName: String,
    resolution: VideoResolution,
    trustedDevice: TrustedDevice? = nil
  ) throws {
    _ = try WireProtocol.keyBytes(streamKey)
    guard let serviceName = UUID(uuidString: streamServiceName) else {
      throw PairingSetupError.invalidServiceName
    }
    let cleanedName = String(
      String.UnicodeScalarView(
        cameraName.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
    ).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanedName.isEmpty, cleanedName.count <= 100 else {
      throw PairingSetupError.invalidCameraName
    }
    // Structural today (the enum only holds the four allowed cases) but kept so
    // a future non-Codable case cannot slip past the wire check.
    guard VideoResolution.allCases.contains(resolution) else {
      throw PairingSetupError.invalidResolution
    }

    self.streamKey = streamKey.filter { $0 != "-" && !$0.isWhitespace }
    self.streamServiceName = serviceName.uuidString
    self.cameraName = cleanedName
    self.resolution = resolution
    self.trustedDevice = trustedDevice
  }

  /// Decoding goes through the validating initializer: credentials arrive from
  /// the peer, so a malformed field must be rejected rather than stored.
  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(
      streamKey: container.decode(String.self, forKey: .streamKey),
      streamServiceName: container.decode(String.self, forKey: .streamServiceName),
      cameraName: container.decode(String.self, forKey: .cameraName),
      resolution: container.decode(VideoResolution.self, forKey: .resolution),
      trustedDevice: container.decodeIfPresent(TrustedDevice.self, forKey: .trustedDevice))
  }
}

// MARK: - Framing

/// Version 3 framing: a 4-byte big-endian length followed by that many bytes of
/// JSON. The length is validated before any body read, so a hostile or corrupt
/// header can never make the service allocate a huge buffer.
enum PairingFrame {
  static let headerSize = 4
  static let maximumBody = 4096

  static func encode(_ body: Data) throws -> Data {
    guard body.count <= maximumBody else { throw PairingRejection.oversized }
    let value = UInt32(body.count)
    return Data([
      UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
      UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
    ]) + body
  }

  /// Returns the declared body length, or nil when the header cannot describe a
  /// frame this protocol accepts. Callers must reject nil *before* reading a
  /// body.
  static func bodyLength(header: Data) -> Int? {
    guard header.count == headerSize else { return nil }
    let bytes = [UInt8](header)
    let length =
      Int(bytes[0]) << 24 | Int(bytes[1]) << 16 | Int(bytes[2]) << 8 | Int(bytes[3])
    guard length > 0, length <= maximumBody else { return nil }
    return length
  }
}

/// Internal shape violations. Every one maps to the same generic user-facing
/// failure, so no peer-supplied detail ever reaches the UI.
enum PairingRejection: Error {
  case malformed
  case oversized
  case disconnected
  case unsupported
}

/// The framing steps of the version 3 protocol, in wire order.
enum PairingStep: String {
  case clientHello
  case serverOffer
  case clientMessage
  case serverProof
  case clientProof
  case accepted
}

/// The JSON body of a pairing message. Only the fields belonging to a step are
/// populated; each field length is checked by the step that consumes it.
struct PairingMessage: Codable {
  var v: Int
  var step: String
  var nonce: Data?
  var message: Data?
  var proof: Data?
  var payload: Data?
  /// Connecting Mac's stable device identifier, sent in `clientHello`.
  ///
  /// Optional so an older build's `clientHello` still decodes; pairing simply
  /// cannot grant that peer a remembered-device record without it.
  var deviceID: UUID?
  /// Connecting Mac's display name, sent in `clientHello` and bounded by the
  /// listener before it is stored.
  var name: String?

  /// Decoding failures are normalized to `malformed` so no parser detail can
  /// leak into a user-facing message.
  static func decode(_ body: Data) throws -> PairingMessage {
    do {
      return try JSONDecoder().decode(PairingMessage.self, from: body)
    } catch {
      throw PairingRejection.malformed
    }
  }
}

// MARK: - Attempt accounting

/// Per-code attempt budget and monotonic expiry.
///
/// Attempts count when they are *admitted*, which includes attempts that later
/// fail or time out. A concurrent candidate refused before admission is not
/// counted, so a busy peer cannot spend the budget of the attempt the user is
/// actually running.
final class PairingLedger {
  struct Entry {
    var expiresAt: TimeInterval
    var attempts: Int
    var consumed: Bool
  }

  enum Decision {
    case accepted
    case expired
    case exhausted
    case consumed
    /// No live budget exists for this code. Only codes the owner registered by
    /// showing them are admissible.
    case unregistered
  }

  private let lock = NSLock()
  private var entries: [String: Entry] = [:]
  private let ttl: TimeInterval
  private let maximumAttempts: Int
  private let requiresRegistration: Bool

  /// `requiresRegistration` is true for the code owner: a code that was never
  /// shown (or has been forgotten) must be denied rather than silently granted a
  /// fresh three-attempt budget. The connecting side registers lazily on its
  /// first attempt, so it passes false.
  init(ttl: TimeInterval, maximumAttempts: Int, requiresRegistration: Bool) {
    self.ttl = ttl
    self.maximumAttempts = maximumAttempts
    self.requiresRegistration = requiresRegistration
  }

  /// Starts (or restarts) the budget for a code that is about to be shown.
  ///
  /// Spent and expired records for other codes are dropped on the way, so a
  /// long session with many codes keeps a bounded table.
  func reset(code: String, at now: TimeInterval) {
    lock.lock()
    defer { lock.unlock() }
    entries = entries.filter { !$0.value.consumed && now < $0.value.expiresAt }
    entries[code] = Entry(expiresAt: now + ttl, attempts: 0, consumed: false)
  }

  /// Spends one of the code's three attempts.
  ///
  /// The existing record is consulted before any pruning. A terminal record
  /// (spent, expired, or exhausted) stays terminal until an explicit `reset` or
  /// explicit new-code registration, so expiry cannot hand out a fresh budget.
  func admit(code: String, at now: TimeInterval) -> Decision {
    lock.lock()
    defer { lock.unlock() }
    if let entry = entries[code] {
      if entry.consumed { return .consumed }
      if now >= entry.expiresAt { return .expired }
      if entry.attempts >= maximumAttempts { return .exhausted }
      var updated = entry
      updated.attempts += 1
      entries[code] = updated
      return .accepted
    }
    guard !requiresRegistration else { return .unregistered }
    // Prune expired records of other codes so a long-lived process keeps a
    // bounded table; the requested code has no record, so this cannot resurrect
    // anything the caller is asking about.
    entries = entries.filter { now < $0.value.expiresAt }
    entries[code] = Entry(expiresAt: now + ttl, attempts: 1, consumed: false)
    return .accepted
  }

  /// Marks a code as spent after a completed pairing.
  func consume(code: String) {
    lock.lock()
    defer { lock.unlock() }
    guard var entry = entries[code] else { return }
    entry.consumed = true
    entries[code] = entry
  }


}

// MARK: - Service

/// Six-digit pairing over raw TCP.
///
/// The Mac showing the code listens on `_peercam-pair._tcp`; the Mac entering
/// the code connects to the advertised endpoint. The listening camera side runs
/// SPAKE2 Bob (`sender`); the connecting side runs Alice (`receiver`), matching
/// the wire roles: Bob owns the video and Alice receives it.
/// Pairing runs SPAKE2 with an AEAD-confirmed transcript, so the transport needs
/// no TLS: a peer that cannot derive the keys never sees the stream credential.
///
/// All mutable state and every callback run on one private serial queue. No
/// pairing code, stream key or credential is ever logged.
public final class PairingService {
  /// Bonjour service advertised while a code is on screen. The paired video
  /// stream uses `WireProtocol.serviceType` instead, advertised by the parent.
  public static let pairingServiceType = "_peercam-pair._tcp"
  /// Attempts admitted per code, including attempts that fail or time out.
  static let maximumAttemptsPerCode = 3
  /// Longest peer name accepted from the wire, matching `TrustedDevice`.
  static let maximumPeerNameLength = TrustedDevice.maximumNameLength

  public var onPeers: (([CameraPeer], UUID) -> Void)?
  public var onStatus: ((String, UUID) -> Void)?
  /// Synchronous authorization gate on the listening Mac. Credentials are only
  /// wrapped and sent when this returns true; a missing callback denies.
  public var onSenderPaired: ((UUID) -> Bool)?
  /// Called on the connecting Mac with the credential and the video endpoint
  /// for the transport layer.
  public var onReceiverPaired: ((PairingCredentials, CameraPeer, UUID) -> Void)?
  /// Reports the bound port once the listener is ready. Test observation point.
  public var onAdvertising: ((UUID) -> Void)?
  /// Called after a successful trusted-device save or removal, so the app can
  /// refresh anything derived from the store.
  public var onTrustChanged: (() -> Void)?
  var onListening: ((NWEndpoint.Port) -> Void)?

  fileprivate let queue = DispatchQueue(label: "PeerCam.pairing", qos: .userInitiated)
  fileprivate let ttl: TimeInterval
  fileprivate let attemptTimeout: TimeInterval
  /// Optional remembered-device storage. Without it, pairing behaves exactly as
  /// it did before trusted reconnect existed: no grant is produced or stored.
  fileprivate let trustStore: PairingTrustStore?
  /// Name this Mac advertises in `clientHello` so the listener can remember it.
  fileprivate let localName: String
  private let listenerLedger: PairingLedger
  private let clientLedger: PairingLedger

  private var browser: NWBrowser?
  private var browserSession: UUID?

  private var listener: NWListener?
  private var listenerSession: UUID?
  private var listenerCode: String?
  private var listenerCredentials: PairingCredentials?
  fileprivate var listenerExchange: PairingExchange?
  private var expiryTimer: DispatchSourceTimer?

  fileprivate var clientExchange: PairingExchange?

  public init(
    ttl: TimeInterval = 300, attemptTimeout: TimeInterval = 10,
    trustStore: PairingTrustStore? = nil, localName: String = "Mac"
  ) {
    self.ttl = max(0, ttl)
    // A zero deadline could fire between a send and its reply within one
    // handshake step; keep a floor so the timeout stays meaningful.
    self.attemptTimeout = max(0.05, attemptTimeout)
    self.trustStore = trustStore
    let cleanedName = TrustedDevice.cleanName(localName)
    self.localName = cleanedName.isEmpty
      ? "Mac"
      : String(cleanedName.prefix(Self.maximumPeerNameLength))
    self.listenerLedger = PairingLedger(
      ttl: self.ttl, maximumAttempts: Self.maximumAttemptsPerCode, requiresRegistration: true)
    self.clientLedger = PairingLedger(
      ttl: self.ttl, maximumAttempts: Self.maximumAttemptsPerCode, requiresRegistration: false)
  }

  // MARK: Discovery

  /// Browses for Macs showing a pairing code. Results keep the AWDL interface
  /// discovered for the result, so a later direct attempt can reuse it.
  public func browse(session: UUID = UUID()) {
    queue.async { [self] in
      browser?.browseResultsChangedHandler = nil
      browser?.stateUpdateHandler = nil
      browser?.cancel()
      browser = nil
      browserSession = session

      let parameters = NWParameters.tcp
      parameters.includePeerToPeer = true
      // The TXT-record variant is required for `result.metadata` to carry the
      // advertised entries. A plain `.bonjour` browse yields results with no
      // metadata, so the stable device identifier would silently read as nil and
      // remembered-device lookup would never work.
      let browser = NWBrowser(
        for: .bonjourWithTXTRecord(type: Self.pairingServiceType, domain: nil),
        using: parameters)
      self.browser = browser
      browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
        guard let self, let browser, self.browser === browser, self.browserSession == session
        else { return }
        self.onPeers?(Self.peers(from: results), session)
      }
      browser.stateUpdateHandler = { [weak self, weak browser] state in
        guard let self, let browser, self.browser === browser, self.browserSession == session
        else { return }
        if case .failed = state {
          self.onStatus?("Pairing discovery stopped. Check Local Network permission.", session)
        }
      }
      browser.start(queue: self.queue)
    }
  }

  private static func peers(from results: Set<NWBrowser.Result>) -> [CameraPeer] {
    results.compactMap { result -> CameraPeer? in
      guard case let .service(name, _, _, _) = result.endpoint else { return nil }
      let txt = PeerCamTXT.records(from: result)
      return CameraPeer(
        endpoint: result.endpoint,
        name: PeerCamTXT.name(from: txt, fallback: name),
        directInterface: result.interfaces.first { $0.name == "awdl0" },
        deviceID: PeerCamTXT.deviceID(from: txt))
    }.sorted { $0.name < $1.name }
  }

  // MARK: Listening

  /// Advertises `code` for `ttl` and serves the pairing exchange.
  ///
  /// The listener is created synchronously so an unusable listener fails at the
  /// call site; the exchange itself runs on the service queue.
  public func listen(
    code: String, credentials: PairingCredentials, session: UUID = UUID()
  ) throws {
    let normalized = try PairingCode.validate(code)
    let listener = try NWListener(using: Self.pairingParameters())
    listener.service = NWListener.Service(
      name: Self.friendlyName(for: credentials), type: Self.pairingServiceType,
      txtRecord: advertisedTXT())
    listenerLedger.reset(code: normalized, at: Self.uptime())
    queue.async { [self] in
      installListener(listener, code: normalized, credentials: credentials, session: session)
    }
  }

  private func installListener(
    _ listener: NWListener, code: String, credentials: PairingCredentials, session: UUID
  ) {
    stopListenerOnQueue()
    self.listener = listener
    listenerSession = session
    listenerCode = code
    listenerCredentials = credentials

    listener.stateUpdateHandler = { [weak self, weak listener] state in
      guard let self, let listener, self.listener === listener, self.listenerSession == session
      else { return }
      switch state {
      case .ready:
        self.onStatus?("Starting pairing…", session)
        if let port = listener.port { self.onListening?(port) }
        self.scheduleExpiry(session: session)
      case .failed(let error):
        let code: Int32
        switch error {
        case .dns(let value): code = value
        case .posix(let value): code = value.rawValue
        case .tls(let value): code = value
        @unknown default: code = 0
        }
        Logger(subsystem: "com.peercam.PeerCam", category: "pairing").error("Pairing listener failed: code=\(code)")
        self.onStatus?(code == -65555
          ? "macOS rejected PeerCam’s service registration. Quit and reopen PeerCam after updating it."
          : "Pairing is unavailable. Check Local Network permission.", session)
        self.stopListenerOnQueue()
      default:
        break
      }
    }
    listener.serviceRegistrationUpdateHandler = { [weak self, weak listener] change in
      guard let self, let listener, self.listener === listener, self.listenerSession == session else { return }
      if case .add = change {
        self.onStatus?("Ready for pairing", session)
        self.onAdvertising?(session)
      }
    }
    listener.newConnectionHandler = { [weak self, weak listener] candidate in
      guard let self, let listener, self.listener === listener, self.listenerSession == session
      else {
        candidate.cancel()
        return
      }
      self.acceptCandidate(candidate)
    }
    listener.start(queue: queue)
  }

  /// Admits at most one candidate. A second concurrent connection is refused
  /// without touching the running attempt or its attempt budget.
  private func acceptCandidate(_ candidate: NWConnection) {
    guard let session = listenerSession, let code = listenerCode,
      let credentials = listenerCredentials
    else {
      candidate.cancel()
      return
    }
    guard listenerExchange == nil else {
      candidate.cancel()
      onStatus?("Another device is already pairing", session)
      return
    }
    switch listenerLedger.admit(code: code, at: Self.uptime()) {
    case .accepted:
      break
    case .expired:
      candidate.cancel()
      onStatus?("Pairing code expired", session)
      return
    case .exhausted:
      candidate.cancel()
      onStatus?("Too many attempts. Show a new code.", session)
      return
    case .consumed:
      candidate.cancel()
      onStatus?("Pairing code was already used", session)
      return
    case .unregistered:
      candidate.cancel()
      onStatus?("Pairing code expired", session)
      return
    }

    let exchange = PairingExchange(
      service: self,
      role: .listener,
      connection: candidate,
      session: session,
      code: code,
      credentials: credentials)
    listenerExchange = exchange
    exchange.start()
  }

  private func scheduleExpiry(session: UUID) {
    expiryTimer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + ttl)
    timer.setEventHandler { [weak self] in
      guard let self, self.listenerSession == session else { return }
      self.onStatus?("Pairing code expired", session)
      self.stopListenerOnQueue()
    }
    expiryTimer = timer
    timer.resume()
  }

  // MARK: Connecting

  /// Connects to a discovered Mac and runs the pairing exchange.
  ///
  /// Argument and budget problems throw here so the caller can react
  /// immediately; transport progress arrives through the callbacks. Nothing is
  /// retried automatically.
  public func pair(
    with peer: CameraPeer, code: String, direct: Bool = false, session: UUID = UUID()
  ) throws {
    let normalized = try PairingCode.validate(code)
    let parameters = Self.pairingParameters()
    var target = peer.endpoint
    // Bonjour's local domain when the peer was not itself a discovered service.
    var domain = "local."
    if case let .service(_, _, serviceDomain, _) = peer.endpoint { domain = serviceDomain }
    if direct {
      // Scope the Bonjour query to the discovered AWDL interface; never guess or
      // hard-code a peer address.
      guard let interface = peer.directInterface,
        case let .service(name, type, serviceDomain, _) = peer.endpoint
      else { throw PeerCamError.directUnavailable }
      parameters.requiredInterface = interface
      target = .service(name: name, type: type, domain: serviceDomain, interface: interface)
      domain = serviceDomain
    }

    switch clientLedger.admit(code: normalized, at: Self.uptime()) {
    case .accepted:
      break
    case .expired:
      throw PairingSetupError.codeExpired
    case .exhausted:
      throw PairingSetupError.tooManyAttempts
    case .consumed:
      throw PairingSetupError.codeAlreadyUsed
    case .unregistered:
      throw PairingSetupError.codeExpired
    }

    queue.async { [self] in
      clientExchange?.shutdown()
      let exchange = PairingExchange(
        service: self,
        role: .client,
        connection: NWConnection(to: target, using: parameters),
        session: session,
        code: normalized,
        credentials: nil,
        direct: direct,
        pairDomain: domain,
        originalPeer: peer)
      clientExchange = exchange
      exchange.start()
    }
  }

  // MARK: Teardown

  /// Cancels discovery, the listener, any connection and every timer. Late
  /// callbacks from cancelled work are dropped by the identity guards.
  public func stop() {
    queue.async { [self] in stopOnQueue() }
  }

  private func stopOnQueue() {
    let session = browserSession
    browser?.browseResultsChangedHandler = nil
    browser?.stateUpdateHandler = nil
    browser?.cancel()
    browser = nil
    browserSession = nil
    stopListenerOnQueue()
    clientExchange?.shutdown()
    clientExchange = nil
    if let session { onPeers?([], session) }
  }

  private func stopListenerOnQueue() {
    expiryTimer?.cancel()
    expiryTimer = nil
    listener?.newConnectionHandler = nil
    listener?.stateUpdateHandler = nil
    listener?.cancel()
    listener = nil
    listenerSession = nil
    listenerCode = nil
    listenerCredentials = nil
    listenerExchange?.shutdown()
    listenerExchange = nil
  }

  /// Called by an exchange once its final write has completed.
  fileprivate func complete(exchange: PairingExchange) {
    switch exchange.role {
    case .listener:
      guard listenerExchange === exchange else { return }
      listenerExchange = nil
      listenerLedger.consume(code: exchange.code)
      // The code is single use: take the advertisement down now that the
      // credential frame is fully written.
      stopListenerOnQueue()
      onStatus?("Paired", exchange.session)
      exchange.shutdown()
    case .client:
      guard clientExchange === exchange else { return }
      clientExchange = nil
      clientLedger.consume(code: exchange.code)
      exchange.shutdown()
      onStatus?("Paired", exchange.session)
    }
  }

  /// Called by an exchange that failed or timed out. Releases the matching slot
  /// so the next attempt can run, and leaves the code's terminal state intact so
  /// its attempt budget still counts.
  fileprivate func failed(exchange: PairingExchange) {
    switch exchange.role {
    case .listener:
      guard listenerExchange === exchange else { return }
      listenerExchange = nil
    case .client:
      guard clientExchange === exchange else { return }
      clientExchange = nil
    }
  }

  // MARK: Shared plumbing

  static func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

  /// Raw TCP with no TLS: SPAKE2 authenticates both sides and the credential is
  /// AEAD wrapped, so a TLS layer would add cost without adding authority.
  private static func pairingParameters() -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = 10
    let parameters = NWParameters(tls: nil, tcp: tcp)
    parameters.includePeerToPeer = true
    parameters.serviceClass = .interactiveVideo
    return parameters
  }

  /// Bonjour labels are limited to 63 bytes of UTF-8.
  private static func friendlyName(for credentials: PairingCredentials) -> String {
    var name = ""
    for character in credentials.cameraName {
      let candidate = name + String(character)
      if candidate.utf8.count > 63 { break }
      name = candidate
    }
    return name.isEmpty ? "PeerCam" : name
  }

  /// TXT entries advertised alongside the pairing service.
  ///
  /// Only the stable device identifier is published here. It is a lookup hint
  /// so a browsing Mac can tell that a code belongs to a device it already
  /// knows about; the six-digit code remains the only authority during pairing.
  /// A store-less service advertises an empty record.
  private func advertisedTXT() -> NWTXTRecord {
    var txt = NWTXTRecord()
    if let trustStore {
      txt[PeerCamTXT.deviceIDKey] = trustStore.localDeviceID.uuidString
      txt[PeerCamTXT.nameKey] = localName
    }
    return txt
  }

  deinit {
    browser?.cancel()
    listener?.cancel()
  }
}

// MARK: - Exchange

/// One admitted candidate on either side of the pairing protocol.
///
/// Each exchange owns exactly one connection and one timer. Every callback is
/// re-checked against the owning slot, so a cancelled exchange cannot deliver a
/// status, an authorization, or a credential.
private final class PairingExchange {
  enum Role {
    case listener
    case client
  }

  fileprivate let role: Role
  fileprivate let session: UUID
  fileprivate let code: String

  private weak var service: PairingService?
  private let connection: NWConnection
  private let credentials: PairingCredentials?
  private let direct: Bool
  /// The Bonjour domain the peer was discovered on. The derived stream endpoint
  /// resolves in the same domain, so pairing never re-guesses the network.
  private let pairDomain: String
  private let originalPeer: CameraPeer?

  private var transcript = Data()
  private var timer: DispatchSourceTimer?
  private var finished = false

  private var clientNonce: Data?
  private var serverNonce: Data?
  private var pake: PairingPAKE?
  private var keys: PairingKeys?
  /// Device identifier the connecting Mac claimed in `clientHello`, bounded and
  /// retained only so a successful pairing can name the record it grants.
  private var claimedPeerID: UUID?
  private var claimedPeerName: String?

  init(
    service: PairingService,
    role: Role,
    connection: NWConnection,
    session: UUID,
    code: String,
    credentials: PairingCredentials?,
    direct: Bool = false,
    pairDomain: String = "local.",
    originalPeer: CameraPeer? = nil
  ) {
    self.service = service
    self.role = role
    self.connection = connection
    self.session = session
    self.code = code
    self.credentials = credentials
    self.direct = direct
    self.pairDomain = pairDomain
    self.originalPeer = originalPeer
  }

  private var isCurrent: Bool {
    guard let service, !finished else { return false }
    switch role {
    case .listener: return service.listenerExchange === self
    case .client: return service.clientExchange === self
    }
  }

  // MARK: Lifecycle

  func start() {
    guard let service else { return }
    startTimer()
    connection.stateUpdateHandler = { [weak self] state in
      guard let self, self.isCurrent else { return }
      switch state {
      case .ready:
        self.beginOnReady()
      case .failed, .cancelled:
        self.fail()
      case .waiting:
        // Stay quiet; the attempt timeout owns the outcome.
        break
      default:
        break
      }
    }
    connection.start(queue: service.queue)
  }

  private func beginOnReady() {
    switch role {
    case .listener: awaitHello()
    case .client: sendClientHello()
    }
  }

  /// Detaches the exchange from its connection. Any callback already in flight
  /// is dropped because `isCurrent` is false from here on.
  func shutdown() {
    finished = true
    cancelTimer()
    connection.stateUpdateHandler = nil
    connection.cancel()
  }

  // MARK: Failure

  private func fail(_ message: String = "Pairing failed. Check the code and try again.") {
    guard !finished else { return }
    finished = true
    cancelTimer()
    connection.stateUpdateHandler = nil
    connection.cancel()
    // Release the owning slot so the next attempt is not blocked, while the
    // ledger keeps the spent attempt. The identity checks inside make this a
    // no-op if the slot was already reassigned to a newer attempt.
    service?.failed(exchange: self)
    // Notified last: a handler that immediately retries must see a free slot.
    service?.onStatus?(message, session)
  }

  private func startTimer() {
    guard let service else { return }
    let timer = DispatchSource.makeTimerSource(queue: service.queue)
    timer.schedule(deadline: .now() + service.attemptTimeout)
    timer.setEventHandler { [weak self] in
      guard let self, self.isCurrent else { return }
      self.fail("Pairing timed out. Check the code and try again.")
    }
    self.timer = timer
    timer.resume()
  }

  private func cancelTimer() {
    timer?.cancel()
    timer = nil
  }

  // MARK: Framing

  private struct IncomingFrame {
    let header: Data
    let body: Data
    var frame: Data { header + body }
  }

  private func read(_ step: PairingStep, _ handler: @escaping (PairingMessage) throws -> Void) {
    guard isCurrent else { return }
    readFrame { [weak self] result in
      guard let self, self.isCurrent else { return }
      switch result {
      case .failure:
        self.fail()
      case .success(let incoming):
        // The transcript is built from the bytes that actually crossed the wire;
        // messages are never re-encoded before hashing.
        self.transcript.append(incoming.frame)
        do {
          let message = try PairingMessage.decode(incoming.body)
          guard message.v == 3, message.step == step.rawValue else {
            throw PairingRejection.unsupported
          }
          try handler(message)
        } catch {
          self.fail()
        }
      }
    }
  }

  private func readFrame(_ completion: @escaping (Result<IncomingFrame, PairingRejection>) -> Void) {
    connection.receive(
      minimumIncompleteLength: PairingFrame.headerSize, maximumLength: PairingFrame.headerSize
    ) { [weak self] data, _, complete, error in
      guard let self, self.isCurrent else { return }
      guard error == nil, !complete, let header = data, header.count == PairingFrame.headerSize
      else {
        completion(.failure(.disconnected))
        return
      }
      // Reject an unacceptable length before reading (or reserving) a body.
      guard let length = PairingFrame.bodyLength(header: header) else {
        completion(.failure(.oversized))
        return
      }
      self.connection.receive(minimumIncompleteLength: length, maximumLength: length) {
        [weak self] data, _, complete, error in
        guard let self, self.isCurrent else { return }
        guard error == nil, let body = data, body.count == length else {
          completion(.failure(.disconnected))
          return
        }
        _ = complete
        completion(.success(IncomingFrame(header: header, body: body)))
      }
    }
  }

  /// Encodes, records in the transcript and writes one message. `then` runs only
  /// once the transport has accepted the write, which is what makes it safe to
  /// tear the connection down on success.
  private func send(
    _ step: PairingStep,
    nonce: Data? = nil,
    message: Data? = nil,
    proof: Data? = nil,
    payload: Data? = nil,
    deviceID: UUID? = nil,
    name: String? = nil,
    then: @escaping () -> Void
  ) {
    guard isCurrent else { return }
    let frame: Data
    do {
      let body = try JSONEncoder().encode(
        PairingMessage(
          v: 3, step: step.rawValue, nonce: nonce, message: message, proof: proof,
          payload: payload, deviceID: deviceID, name: name))
      frame = try PairingFrame.encode(body)
    } catch {
      fail()
      return
    }
    transcript.append(frame)
    connection.send(content: frame, completion: .contentProcessed { [weak self] error in
      guard let self, self.isCurrent else { return }
      if error != nil {
        self.fail()
      } else {
        then()
      }
    })
  }

  private func randomBytes(_ count: Int) throws -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
      throw PairingError.randomFailure
    }
    return Data(bytes)
  }

  // MARK: Listening side (the camera: SPAKE2 sender / Bob)

  private func awaitHello() {
    read(.clientHello) { message in
      guard let nonce = message.nonce, nonce.count == 32 else { throw PairingRejection.malformed }
      self.clientNonce = nonce
      // The claimed identity is only a label for a later grant. It is bounded
      // here and carries no authority: the code still decides whether the
      // pairing completes at all.
      self.claimedPeerID = message.deviceID
      if let raw = message.name {
        let cleaned = TrustedDevice.cleanName(raw)
        self.claimedPeerName = cleaned.isEmpty
          ? nil : String(cleaned.prefix(PairingService.maximumPeerNameLength))
      }
      let serverNonce = try self.randomBytes(32)
      self.serverNonce = serverNonce
      // Context is server nonce first, then client nonce, on both sides.
      // The listening camera owns the video it will send, so it is SPAKE2 Bob.
      let pake = try PairingPAKE(role: .sender, code: self.code, context: serverNonce + nonce)
      self.pake = pake
      self.send(.serverOffer, nonce: serverNonce, message: pake.message, then: self.awaitMessage)
    }
  }

  private func awaitMessage() {
    read(.clientMessage) { message in
      guard let peerMessage = message.message, peerMessage.count == 32 else {
        throw PairingRejection.malformed
      }
      guard let pake = self.pake else { throw PairingRejection.malformed }
      let keys = try pake.deriveKeys(peerMessage: peerMessage, transcript: self.transcript)
      self.keys = keys
      self.send(.serverProof, proof: keys.confirmation(for: .sender), then: self.awaitClientProof)
    }
  }

  private func awaitClientProof() {
    read(.clientProof) { message in
      guard let proof = message.proof, proof.count == 32 else { throw PairingRejection.malformed }
      guard let keys = self.keys else { throw PairingRejection.malformed }
      // Verify before trusting the peer, so a wrong code never reaches the
      // authorization gate or the credential.
      guard keys.verifyConfirmation(proof, from: .receiver) else {
        throw PairingRejection.malformed
      }
      guard self.service?.onSenderPaired?(self.session) == true else {
        // Denied or unset gate: no credential is released and no authorization
        // callback is delivered to the peer.
        self.fail("Pairing was not allowed on this Mac.")
        return
      }
      guard let credentials = self.credentials else { throw PairingRejection.malformed }
      // The grant is attached only after the peer proved the code and the user
      // gate approved. `peerID` is this Mac's own identity, so the receiver
      // remembers the Mac it actually paired with.
      let outgoing = try self.credentialsWithGrant(base: credentials)
      let wrapped = try keys.seal(try JSONEncoder().encode(outgoing))
      // Writes must land before the listener and connection are torn down.
      self.send(.accepted, payload: wrapped) {
        self.service?.complete(exchange: self)
      }
    }
  }

  /// Builds the outgoing credential, adding a remembered-device grant when the
  /// listening Mac has a trust store and the connecting Mac identified itself.
  ///
  /// A store-less service and a peer that sent no device identifier both yield
  /// the plain credential, which keeps the pre-existing behaviour intact.
  ///
  /// One pairID and one 32-byte secret are shared by both sides, but the two
  /// records name opposite peers: the listener stores `peerID = clientID` so it
  /// recognises the connecting Mac, while the grant carries
  /// `peerID = the listener's own deviceID` so the connecting Mac recognises the
  /// Mac it just paired with.
  private func credentialsWithGrant(base: PairingCredentials) throws -> PairingCredentials {
    guard let service, let store = service.trustStore, let peerID = claimedPeerID else {
      return base
    }
    let pairID = UUID()
    let secret = try randomBytes(TrustedDevice.secretLength)
    let peerName = claimedPeerName ?? "Mac"
    try store.save(
      try TrustedDevice(pairID: pairID, peerID: peerID, peerName: peerName, secret: secret))
    service.onTrustChanged?()
    // The grant's name is the listener's own advertised name, so the receiver's
    // stored record displays the Mac it paired with rather than its own label.
    let grant = try TrustedDevice(
      pairID: pairID, peerID: store.localDeviceID, peerName: service.localName, secret: secret)
    return try PairingCredentials(
      streamKey: base.streamKey,
      streamServiceName: base.streamServiceName,
      cameraName: base.cameraName,
      resolution: base.resolution,
      trustedDevice: grant)
  }

  // MARK: Connecting side (the receiver: SPAKE2 Alice)

  private func sendClientHello() {
    do {
      let nonce = try randomBytes(32)
      clientNonce = nonce
      // The identifier and name are transcript-bound with the rest of the
      // hello, so the grant the listener returns is tied to this exact claim.
      send(
        .clientHello, nonce: nonce, deviceID: service?.trustStore?.localDeviceID,
        name: service?.localName, then: awaitOffer)
    } catch {
      fail()
    }
  }

  private func awaitOffer() {
    read(.serverOffer) { message in
      guard let nonce = message.nonce, nonce.count == 32,
        let offer = message.message, offer.count == 32
      else { throw PairingRejection.malformed }
      guard let clientNonce = self.clientNonce else { throw PairingRejection.malformed }
      self.serverNonce = nonce
      // The connecting Mac receives the video stream, so it is SPAKE2 Alice.
      let pake = try PairingPAKE(role: .receiver, code: self.code, context: nonce + clientNonce)
      self.pake = pake
      self.send(.clientMessage, message: pake.message) {
        guard let keys = try? pake.deriveKeys(peerMessage: offer, transcript: self.transcript)
        else {
          self.fail()
          return
        }
        self.keys = keys
        self.awaitServerProof()
      }
    }
  }

  private func awaitServerProof() {
    read(.serverProof) { message in
      guard let proof = message.proof, proof.count == 32 else { throw PairingRejection.malformed }
      guard let keys = self.keys else { throw PairingRejection.malformed }
      // The connecting side proves nothing until the camera has proven it
      // shares the same code, so a code-guessing listener cannot harvest the
      // client proof and use it against the real camera.
      guard keys.verifyConfirmation(proof, from: .sender) else {
        throw PairingRejection.malformed
      }
      self.send(.clientProof, proof: keys.confirmation(for: .receiver), then: self.awaitAccepted)
    }
  }

  private func awaitAccepted() {
    read(.accepted) { message in
      guard let payload = message.payload, !payload.isEmpty else {
        throw PairingRejection.malformed
      }
      guard let keys = self.keys else { throw PairingRejection.malformed }
      let plaintext = try keys.open(payload)
      let credentials = try JSONDecoder().decode(PairingCredentials.self, from: plaintext)
      // Record the grant only after the AEAD open succeeded, so nothing from an
      // unauthenticated frame can ever be persisted as a trusted device.
      if let grant = credentials.trustedDevice, let store = self.service?.trustStore {
        try store.save(grant)
        self.service?.onTrustChanged?()
      }
      let interface = self.direct ? self.originalPeer?.directInterface : nil
      let endpoint = NWEndpoint.service(
        name: credentials.streamServiceName,
        type: WireProtocol.serviceType,
        domain: self.pairDomain,
        interface: interface)
      let peer = CameraPeer(
        endpoint: endpoint,
        name: credentials.cameraName,
        directInterface: self.originalPeer?.directInterface)
      self.service?.onReceiverPaired?(credentials, peer, self.session)
      self.service?.complete(exchange: self)
    }
  }
}
