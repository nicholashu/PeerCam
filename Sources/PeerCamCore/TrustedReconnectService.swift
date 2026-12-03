import Foundation
import Network
import Security
import os

/// Version 4: reconnecting to a Mac that was remembered during first pairing.
///
/// The six-digit code is gone. A remembered device contributes one TLS
/// pre-shared key per peer, so the handshake itself proves the connecting Mac
/// holds a secret this Mac chose for that pairing. No custom authentication
/// layer sits on top: the authority is the PSK, and the framed message that
/// follows only asks for the *current* session's video credentials.
///
/// Deliberate limits, because they are easy to get wrong:
/// * The listener does **not** learn which trusted peer connected, and does not
///   expose any authenticated-identity callback. Network.framework offers no
///   read-back of the negotiated PSK identity, and the identifier a peer can
///   claim in a post-handshake message is just a claim. Any connected peer that
///   completed the handshake with one of the preloaded keys is therefore treated
///   as trusted *for authorization purposes*; revocation is enforced by
///   rebuilding the listener from the remaining records, which retires the
///   removed key.
/// * The long-term pairing secret never crosses this channel. What the listener
///   releases is the *current session* credential, which does contain this
///   session's fresh video stream key: the connecting Mac needs it to decode the
///   stream, exactly as it would after six-digit pairing. The credential is
///   therefore bound to one sharing session, and the listener retires itself
///   once a peer has accepted it.
/// * No code path falls back to six-digit pairing. A failure here is a failure.
public final class TrustedReconnectService {
  /// Bonjour service advertised while the user has explicitly started sharing.
  public static let resumeServiceType = "_peercam-resume._tcp"
  /// Attempt timeout for a candidate that connects but never finishes.
  static let candidateTimeout: TimeInterval = 10
  /// Maximum size of the framed resume request, matching version 3 framing.
  static let maximumBody = PairingFrame.maximumBody

  public var onPeers: (([CameraPeer], UUID) -> Void)?
  public var onStatus: ((String, UUID) -> Void)?
  /// Synchronous authorization gate on the listening Mac. The current session
  /// credential is released only when this returns true.
  public var onSenderPaired: ((UUID) -> Bool)?
  /// Called on the connecting Mac with the session credential and the derived
  /// video endpoint, using the same signature as `PairingService`.
  public var onReceiverPaired: ((PairingCredentials, CameraPeer, UUID) -> Void)?
  var onListening: ((NWEndpoint.Port) -> Void)?
  var onAdvertising: ((UUID) -> Void)?

  private let queue = DispatchQueue(label: "PeerCam.reconnect", qos: .userInitiated)
  private let trustStore: PairingTrustStore
  private var browser: NWBrowser?
  private var browserSession: UUID?
  private var listener: NWListener?
  private var listenerSession: UUID?
  private var listenerCredentials: PairingCredentials?
  /// Identity of the candidate currently holding the single active slot.
  private var activeCandidate: UUID?
  private var candidateConnection: NWConnection?
  private var candidateTimer: DispatchSourceTimer?
  private var clientConnection: NWConnection?
  private var clientTimer: DispatchSourceTimer?

  public init(trustStore: PairingTrustStore) {
    self.trustStore = trustStore
  }

  static func uptime() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

  // MARK: Parameters

  /// TLS with one pre-shared key per remembered peer.
  ///
  /// The PSK identity is the record's `pairID`, which both Macs derived from the
  /// same first pairing, so the connecting Mac can name the pairing it is
  /// resuming without any extra round trip. Repeated
  /// `sec_protocol_options_add_pre_shared_key` calls are how one listener offers
  /// several identities; the framework accepts a client presenting any of them.
  /// An unregistered identity does not fail the listener fast, it simply never
  /// completes, which is why every candidate carries a deadline.
  ///
  /// The identity is visible to a passive observer. It is a pairing label, not a
  /// secret and not authority: the secret is what proves possession, and the
  /// identity alone grants nothing.
  static func parameters(keys: [(identity: UUID, secret: Data)]) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    for key in keys {
      let psk = key.secret.withUnsafeBytes { DispatchData(bytes: $0) }
      let identity = Data(key.identity.uuidString.utf8)
      let pskID = identity.withUnsafeBytes { DispatchData(bytes: $0) }
      sec_protocol_options_add_pre_shared_key(
        tls.securityProtocolOptions, psk as __DispatchData, pskID as __DispatchData)
    }
    // PSK suite is an IANA code point omitted from Swift's named enum cases.
    sec_protocol_options_append_tls_ciphersuite(
      tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: 0x00A8)!)
    sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = 10
    let parameters = NWParameters(tls: tls, tcp: tcp)
    parameters.includePeerToPeer = true
    parameters.serviceClass = .interactiveVideo
    return parameters
  }

  // MARK: Discovery

  /// Browses for Macs that are currently sharing. Independent of the listener:
  /// a Mac with no remembered devices can still browse.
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
      // advertised entries; without it the device identifier reads as nil and a
      // remembered peer can never be found by browsing.
      let browser = NWBrowser(
        for: .bonjourWithTXTRecord(type: Self.resumeServiceType, domain: nil),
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
          self.onStatus?("Trusted reconnect discovery stopped. Check Local Network permission.", session)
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
        // The name and identifier are untrusted hints used for display and
        // sorting only.
        name: PeerCamTXT.name(from: txt, fallback: name),
        directInterface: result.interfaces.first { $0.name == "awdl0" },
        deviceID: PeerCamTXT.deviceID(from: txt))
    }.sorted { $0.name < $1.name }
  }

  // MARK: Listening

  /// Advertises this Mac as resumable while `credentials` is the live session.
  ///
  /// Every remembered peer's secret is preloaded, so a fresh call is what makes
  /// revocation effective: a record removed since the last call is simply not in
  /// the new key set. With no remembered records the call is a no-op and does
  /// not throw, because the app cannot know whether the user has paired yet.
  public func listen(credentials: PairingCredentials, session: UUID) throws {
    let records = try trustStore.allRecords()
    guard !records.isEmpty else { return }
    let parameters = Self.parameters(keys: records.map { (identity: $0.pairID, secret: $0.secret) })
    let listener = try NWListener(using: parameters)
    listener.service = NWListener.Service(
      name: trustStore.localDeviceID.uuidString,
      type: Self.resumeServiceType,
      txtRecord: Self.advertisedTXT(store: trustStore, credentials: credentials))
    queue.async { [self] in
      installListener(listener, credentials: credentials, session: session)
    }
  }

  /// TXT entries advertised alongside the resume service.
  ///
  /// The device identifier lets a browsing Mac find its remembered record, and
  /// the name keeps the UI readable when a resume peer is preferred over a
  /// code peer. Advertising only the raw identifier would show a UUID label.
  /// Both values are untrusted lookup hints on the receiving side.
  private static func advertisedTXT(
    store: PairingTrustStore, credentials: PairingCredentials
  ) -> NWTXTRecord {
    var txt = NWTXTRecord()
    txt[PeerCamTXT.deviceIDKey] = store.localDeviceID.uuidString
    let name = TrustedDevice.cleanName(credentials.cameraName)
    txt[PeerCamTXT.nameKey] = name.isEmpty
      ? String(store.localDeviceID.uuidString.prefix(TrustedDevice.maximumNameLength))
      : String(name.prefix(TrustedDevice.maximumNameLength))
    return txt
  }

  private func installListener(
    _ listener: NWListener, credentials: PairingCredentials, session: UUID
  ) {
    stopListenerOnQueue()
    self.listener = listener
    listenerSession = session
    listenerCredentials = credentials

    listener.stateUpdateHandler = { [weak self, weak listener] state in
      guard let self, let listener, self.listener === listener, self.listenerSession == session
      else { return }
      switch state {
      case .ready:
        if let port = listener.port { self.onListening?(port) }
      case .failed:
        Logger(subsystem: "com.peercam.PeerCam", category: "reconnect")
          .error("Resume listener failed")
        self.onStatus?("Trusted reconnect is unavailable.", session)
        self.stopListenerOnQueue()
      default:
        break
      }
    }
    listener.serviceRegistrationUpdateHandler = { [weak self, weak listener] change in
      guard let self, let listener, self.listener === listener, self.listenerSession == session
      else { return }
      if case .add = change {
        self.onStatus?("Ready for a trusted device", session)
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

  /// Admits one candidate at a time. A second connection is refused while the
  /// slot is held, so a hostile peer cannot occupy every slot or race a
  /// legitimate reconnect.
  private func acceptCandidate(_ candidate: NWConnection) {
    guard let session = listenerSession else {
      candidate.cancel()
      return
    }
    guard activeCandidate == nil else {
      candidate.cancel()
      return
    }
    let id = UUID()
    activeCandidate = id
    candidateConnection = candidate
    scheduleCandidateTimeout(id: id, session: session)
    // The handshake is the whole authentication step: nothing is released until
    // TLS reports ready.
    candidate.stateUpdateHandler = { [weak self] state in
      guard let self, self.activeCandidate == id else { return }
      switch state {
      case .ready:
        self.awaitResumeRequest(id: id, session: session)
      case .failed, .cancelled:
        self.releaseCandidate(id: id)
      case .waiting:
        // An unregistered key parks here instead of failing; the deadline owns
        // the outcome so a wrong key can never be mistaken for a success.
        break
      default:
        break
      }
    }
    candidate.start(queue: queue)
  }

  private func scheduleCandidateTimeout(id: UUID, session: UUID) {
    candidateTimer?.cancel()
    let timer = DispatchSource.makeTimerSource(queue: queue)
    timer.schedule(deadline: .now() + Self.candidateTimeout)
    timer.setEventHandler { [weak self] in
      guard let self, self.activeCandidate == id else { return }
      self.releaseCandidate(id: id)
      self.onStatus?("Trusted reconnect timed out.", session)
    }
    candidateTimer = timer
    timer.resume()
  }

  private func releaseCandidate(id: UUID) {
    guard activeCandidate == id else { return }
    candidateTimer?.cancel()
    candidateTimer = nil
    candidateConnection?.stateUpdateHandler = nil
    candidateConnection?.cancel()
    candidateConnection = nil
    activeCandidate = nil
  }

  /// Reads the framed request, then releases the session credential.
  ///
  /// The request carries only a protocol version; it is bounded and validated
  /// before any credential is written, so an oversized or malformed frame is
  /// rejected without releasing anything.
  private func awaitResumeRequest(id: UUID, session: UUID) {
    guard let connection = candidateConnection, activeCandidate == id else { return }
    connection.receive(
      minimumIncompleteLength: PairingFrame.headerSize, maximumLength: PairingFrame.headerSize
    ) { [weak self] data, _, complete, error in
      guard let self, self.activeCandidate == id, let connection = self.candidateConnection
      else { return }
      guard error == nil, !complete, let header = data, header.count == PairingFrame.headerSize,
        let length = PairingFrame.bodyLength(header: header)
      else {
        self.releaseCandidate(id: id)
        return
      }
      connection.receive(minimumIncompleteLength: length, maximumLength: length) {
        [weak self] data, _, complete, error in
        guard let self, self.activeCandidate == id else { return }
        guard error == nil, !complete, let body = data, body.count == length,
          let request = try? JSONDecoder().decode(ResumeRequest.self, from: body),
          request.v == Self.protocolVersion
        else {
          self.releaseCandidate(id: id)
          return
        }
        self.releaseCredential(id: id, session: session, connection: connection)
      }
    }
  }

  private func releaseCredential(id: UUID, session: UUID, connection: NWConnection) {
    guard let credentials = listenerCredentials,
      // The same gate first pairing uses: a denied or unset callback releases
      // nothing.
      onSenderPaired?(session) == true
    else {
      releaseCandidate(id: id)
      return
    }
    let body: Data
    do {
      // The long-term secret is deliberately not attached: the receiver already
      // holds it, and the credential that crosses the wire is this session's
      // fresh video key.
      body = try JSONEncoder().encode(credentials)
      let frame = try PairingFrame.encode(body)
      connection.send(content: frame, completion: .contentProcessed { [weak self] error in
        guard let self, self.activeCandidate == id else { return }
        // Success or failure, the slot is single use. A failed write means the
        // peer never got the credential, so it cannot be left active.
        self.releaseCandidate(id: id)
        guard error == nil else { return }
        // The credential names one live video session, so this listener's job is
        // done. Retiring it here means a second peer cannot collect the same
        // session, and it stops the app being asked to serve two receivers from
        // one stream.
        let consumedSession = self.listenerSession == session
        self.stopListenerOnQueue()
        if consumedSession { self.onStatus?("Trusted reconnect accepted", session) }
      })
    } catch {
      releaseCandidate(id: id)
    }
  }

  // MARK: Connecting

  /// Connects to a discovered Mac using the remembered secret for its
  /// advertised device identifier.
  ///
  /// The advertised identifier is only a lookup hint: a peer that advertises a
  /// known device ID but cannot complete the handshake with that record's secret
  /// never gets a credential. An unknown identifier fails closed with no
  /// fallback to six-digit pairing.
  public func connect(to peer: CameraPeer, direct: Bool = false, session: UUID = UUID()) throws {
    guard let peerID = peer.deviceID, let record = try trustStore.record(forPeerID: peerID) else {
      throw TrustedReconnectError.unknownDevice
    }
    let parameters = Self.parameters(keys: [(identity: record.pairID, secret: record.secret)])
    var target = peer.endpoint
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

    queue.async { [self] in
      clientConnection?.stateUpdateHandler = nil
      clientConnection?.cancel()
      clientTimer?.cancel()
      let connection = NWConnection(to: target, using: parameters)
      clientConnection = connection
      let id = UUID()
      clientID = id

      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now() + Self.candidateTimeout)
      timer.setEventHandler { [weak self] in
        guard let self, self.clientID == id else { return }
        self.failClient("Trusted reconnect timed out.", session: session)
      }
      clientTimer = timer
      timer.resume()

      connection.stateUpdateHandler = { [weak self] state in
        guard let self, self.clientID == id else { return }
        switch state {
        case .ready:
          self.sendResumeRequest(id: id, session: session, peer: peer, domain: domain)
        case .failed, .cancelled:
          self.failClient("That Mac could not be reached.", session: session)
        case .waiting:
          // A Mac that no longer remembers this device parks here; the deadline
          // ends the attempt.
          break
        default:
          break
        }
      }
      connection.start(queue: queue)
    }
  }

  private var clientID: UUID?

  private static let protocolVersion = 4

  private struct ResumeRequest: Codable {
    var v: Int
  }

  private func sendResumeRequest(id: UUID, session: UUID, peer: CameraPeer, domain: String) {
    guard let connection = clientConnection, clientID == id else { return }
    let body: Data
    do {
      body = try JSONEncoder().encode(ResumeRequest(v: Self.protocolVersion))
    } catch {
      failClient("Trusted reconnect is unavailable.", session: session)
      return
    }
    do {
      let frame = try PairingFrame.encode(body)
      connection.send(content: frame, completion: .contentProcessed { [weak self] error in
        guard let self, self.clientID == id else { return }
        if error != nil {
          self.failClient("That Mac could not be reached.", session: session)
        } else {
          self.awaitCredential(id: id, session: session, peer: peer, domain: domain)
        }
      })
    } catch {
      failClient("Trusted reconnect is unavailable.", session: session)
    }
  }

  private func awaitCredential(id: UUID, session: UUID, peer: CameraPeer, domain: String) {
    guard let connection = clientConnection, clientID == id else { return }
    connection.receive(
      minimumIncompleteLength: PairingFrame.headerSize, maximumLength: PairingFrame.headerSize
    ) { [weak self] data, _, complete, error in
      guard let self, self.clientID == id, let connection = self.clientConnection else { return }
      guard error == nil, !complete, let header = data, header.count == PairingFrame.headerSize,
        let length = PairingFrame.bodyLength(header: header)
      else {
        self.failClient("That Mac could not be reached.", session: session)
        return
      }
      connection.receive(minimumIncompleteLength: length, maximumLength: length) {
        [weak self] data, _, complete, error in
        guard let self, self.clientID == id else { return }
        guard error == nil, !complete, let body = data, body.count == length,
          let credentials = try? JSONDecoder().decode(PairingCredentials.self, from: body),
          // A resume credential is this session's video key. A grant inside it
          // would mean a peer was told to remember something from a channel that
          // is not the authenticated first pairing, so it is rejected outright.
          credentials.trustedDevice == nil
        else {
          self.failClient("That Mac could not be reached.", session: session)
          return
        }
        // Derive the video endpoint exactly as first pairing does, so the
        // transport layer sees one consistent shape.
        let endpoint = NWEndpoint.service(
          name: credentials.streamServiceName,
          type: WireProtocol.serviceType,
          domain: domain,
          interface: peer.directInterface)
        self.clientTimer?.cancel()
        self.clientTimer = nil
        self.clientConnection?.stateUpdateHandler = nil
        // Cancel explicitly before dropping the reference: the credential has
        // been read, and leaving the socket open would hold a connection the app
        // no longer owns.
        connection.cancel()
        self.clientID = nil
        self.clientConnection = nil
        let resolved = CameraPeer(
          endpoint: endpoint,
          name: credentials.cameraName,
          directInterface: peer.directInterface,
          deviceID: peer.deviceID)
        self.onReceiverPaired?(credentials, resolved, session)
      }
    }
  }

  private func failClient(_ message: String, session: UUID) {
    clientTimer?.cancel()
    clientTimer = nil
    clientConnection?.stateUpdateHandler = nil
    clientConnection?.cancel()
    clientConnection = nil
    clientID = nil
    onStatus?(message, session)
  }

  // MARK: Teardown

  /// Cancels discovery, the listener, any in-flight connection and every timer.
  /// The app calls this when sharing stops or when the video stream drops.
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
    clientTimer?.cancel()
    clientTimer = nil
    clientConnection?.stateUpdateHandler = nil
    clientConnection?.cancel()
    clientConnection = nil
    clientID = nil
    if let session { onPeers?([], session) }
  }

  private func stopListenerOnQueue() {
    listener?.newConnectionHandler = nil
    listener?.stateUpdateHandler = nil
    listener?.cancel()
    listener = nil
    listenerSession = nil
    listenerCredentials = nil
    if let id = activeCandidate {
      releaseCandidate(id: id)
    }
  }

  deinit {
    browser?.cancel()
    listener?.cancel()
  }
}

/// Failures specific to trusted reconnect. Every one is fail-closed: the caller
/// shows a message and, where relevant, falls back to showing a code manually.
public enum TrustedReconnectError: LocalizedError, Equatable {
  /// No remembered record matches the advertised device identifier.
  case unknownDevice

  public var errorDescription: String? {
    switch self {
    case .unknownDevice:
      return "This Mac no longer remembers that device. Pair again with a code."
    }
  }
}
