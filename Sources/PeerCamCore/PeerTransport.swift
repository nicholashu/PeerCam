import Foundation
import Network
import Security
import os

public struct CameraPeer: Identifiable, Hashable {
    public let endpoint: NWEndpoint
    public let name: String
    public let directInterface: NWInterface?
    /// Stable device identifier read from the peer's Bonjour TXT record.
    ///
    /// This is a *lookup hint*, not authority: it is advertised in the clear and
    /// any peer can claim any value. Callers may use it to prefer a remembered
    /// device, but authorization always comes from something stronger (a
    /// per-record TLS-PSK, or a SPAKE2 transcript).
    public let deviceID: UUID?
    public init(endpoint: NWEndpoint, name: String, directInterface: NWInterface? = nil, deviceID: UUID? = nil) {
        self.endpoint = endpoint; self.name = name; self.directInterface = directInterface
        self.deviceID = deviceID
    }
    public var id: String { String(describing: endpoint) }
}

/// Every mutable transport field is confined to queue. Callbacks run on this queue.
/// Up to three H.264 frames await acknowledgement; admission precedes encoding.
public final class PeerTransport {
    public var onStatus: ((String, UUID) -> Void)?
    public var onPeers: (([CameraPeer], UUID) -> Void)?
    public var onFrame: ((Data, UUID) throws -> Void)?
    public var onDisconnect: ((UUID) -> Void)?
    public var onSharingFailure: ((String, UUID) -> Void)?
    /// These callbacks run on the transport queue, also used for codec work.
    public var onConnectionReady: ((UUID) -> Void)?
    public var onStreamReset: (() -> Void)?
    public var onCaptureDemand: ((Bool, UUID) -> Void)?
    var onListening: ((NWEndpoint.Port) -> Void)?
    private let queue = DispatchQueue(label: "PeerCam.network", qos: .userInitiated)
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var operationID = UUID()
    private var sender = false
    private var ready = false
    private var pairingAuthorized = false
    private static let maximumInFlight = 3
    private var inFlight: [TimeInterval] = []
    private var performanceStart = ProcessInfo.processInfo.systemUptime
    private var performanceFrames = 0
    private var performanceBytes = 0
    private var performanceMilliseconds = 0.0
    private var encodeDurations: [Double] = []
    private var receiveGaps: [Double] = []
    private var lastReceiveTime: TimeInterval?
    private var creditDrops = 0
    private var watchdog: DispatchSourceTimer?
    private var requestedCapture = false
    private var remoteDemand = false
    private var lastProgress = Date()
    private var epoch = UUID()
    private let admissionLock = NSLock()
    private var queuedFrame = false

    public init() {}

    public static func parameters(key: String) throws -> NWParameters {
        let keyData = try WireProtocol.keyBytes(key)
        let identity = Data("PeerCam-v2".utf8)
        let tls = NWProtocolTLS.Options()
        let psk = keyData.withUnsafeBytes { DispatchData(bytes: $0) }
        let pskID = identity.withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, psk as __DispatchData, pskID as __DispatchData)
        // PSK suite is an IANA code point omitted from Swift's named enum cases.
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: 0x00A8)!)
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

    public func browse(session: UUID = UUID()) {
        queue.async { [self] in
            self.operationID = session
            self.browser?.cancel()
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: WireProtocol.serviceType, domain: nil), using: parameters)
            self.browser = browser
            browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
                guard let self, self.browser === browser else { return }
                self.onPeers?(results.compactMap { result in
                    guard case let .service(name, _, _, _) = result.endpoint else { return nil }
                    return CameraPeer(endpoint: result.endpoint, name: name, directInterface: result.interfaces.first { $0.name == "awdl0" })
                }.sorted { $0.name < $1.name }, self.operationID)
            }
            browser.stateUpdateHandler = { [weak self, weak browser] state in
                guard let self, self.browser === browser else { return }
                if case .failed(let error) = state { self.onStatus?("Discovery failed: \(error.localizedDescription). Check Local Network permission.", self.operationID) }
            }
            browser.start(queue: self.queue)
        }
    }

    public func listen(key: String, name: String, session: UUID = UUID(), requirePairing: Bool = false) throws {
        let parameters = try Self.parameters(key: key)
        queue.async { [self] in
            self.stopOnQueue()
            self.operationID = session
            self.sender = true
            self.pairingAuthorized = !requirePairing
            do {
                let listener = try NWListener(using: parameters)
                self.listener = listener
                listener.service = NWListener.Service(name: name, type: WireProtocol.serviceType)
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        self.onStatus?("Ready for your other Mac", self.operationID)
                        if let port = listener?.port { self.onListening?(port) }
                    case .failed(let error):
                        let message = "Could not share camera: \(error.localizedDescription)"
                        self.stopOnQueue()
                        self.onSharingFailure?(message, self.operationID)
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self, weak listener] candidate in
                    guard let self, self.listener === listener else { candidate.cancel(); return }
                    guard self.pairingAuthorized, self.connection == nil else { candidate.cancel(); return }
                    self.attach(candidate)
                }
                listener.start(queue: self.queue)
            } catch { self.onSharingFailure?(error.localizedDescription, self.operationID) }
        }
    }

    /// Called from the separate pairing queue only after mutual code confirmation.
    public func authorizePairing(session: UUID) -> Bool {
        queue.sync {
            guard operationID == session, sender, listener != nil, !pairingAuthorized else { return false }
            pairingAuthorized = true
            return true
        }
    }

    public func connect(to peer: CameraPeer, key: String, session: UUID = UUID(), direct: Bool = false) throws {
        let parameters = try Self.parameters(key: key)
        let target: NWEndpoint
        if direct {
            guard let interface = peer.directInterface,
                  case let .service(name, type, domain, _) = peer.endpoint else { throw PeerCamError.directUnavailable }
            parameters.requiredInterface = interface
            target = .service(name: name, type: type, domain: domain, interface: interface)
        } else { target = peer.endpoint }
        queue.async {
            self.endConnection()
            self.operationID = session
            self.sender = false
            // Resolve the discovered service on the requested interface; never hard-code peer IPs.
            self.attach(NWConnection(to: target, using: parameters))
        }
    }

    /// Admission happens before expensive compression. Never discard an encoded
    /// dependent frame: a codec or send failure closes and resets the stream.
    public func sendFrame(produce: @escaping () throws -> Data) {
        admissionLock.lock()
        guard !queuedFrame else { admissionLock.unlock(); return }
        queuedFrame = true
        admissionLock.unlock()
        queue.async { [self] in
            defer {
                self.admissionLock.lock()
                self.queuedFrame = false
                self.admissionLock.unlock()
            }
            guard self.sender, self.ready, self.remoteDemand, let connection = self.connection else { return }
            guard self.inFlight.count < Self.maximumInFlight else { self.creditDrops += 1; return }
            do {
                self.inFlight.append(ProcessInfo.processInfo.systemUptime)
                let encodeStart = ProcessInfo.processInfo.systemUptime
                let frame = try produce()
                self.encodeDurations.append((ProcessInfo.processInfo.systemUptime - encodeStart) * 1000)
                let header = try WireProtocol.header(length: frame.count)
                self.performanceBytes += frame.count
                connection.send(content: header + frame, completion: .contentProcessed { [weak self, weak connection] error in
                    guard let self, self.connection === connection else { return }
                    if let error { self.fail("Video send failed: \(error.localizedDescription)") }
                })
            } catch {
                self.fail("Video encode failed: \(error.localizedDescription)")
            }
        }
    }

    /// The receiver advertises demand repeatedly so idle connections remain live.
    public func setCaptureDemand(_ active: Bool) {
        queue.async { self.requestedCapture = active; self.sendDemand() }
    }

    private func sendDemand() {
        guard !sender, ready, let connection else { return }
        connection.send(content: requestedCapture ? WireProtocol.demandOn : WireProtocol.demandOff, completion: .contentProcessed { [weak self, weak connection] error in
            guard let self, self.connection === connection else { return }
            if error != nil { self.fail("Unable to update camera usage") }
        })
    }

    public func stop() { queue.async { self.stopOnQueue() } }

    private func attach(_ candidate: NWConnection) {
        connection = candidate
        ready = false
        lastProgress = Date()
        onStatus?("Connecting securely…", operationID)
        let generation = epoch
        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            guard let self, self.epoch == generation, self.connection === candidate else { return }
            switch state {
            case .ready:
                self.ready = true
                self.lastProgress = Date()
                self.performanceStart = ProcessInfo.processInfo.systemUptime
                self.performanceFrames = 0
                self.performanceBytes = 0
                self.performanceMilliseconds = 0
                self.encodeDurations = []; self.receiveGaps = []; self.lastReceiveTime = nil; self.creditDrops = 0
                self.onConnectionReady?(self.operationID)
                let interface = candidate?.currentPath?.localEndpoint?.interface?.name
                let route = interface == "awdl0" ? "Direct Wi-Fi (awdl0)" : (interface ?? "Network")
                self.onStatus?("Connected · \(route)", self.operationID)
                if self.sender { self.receiveAck() } else { self.sendDemand(); self.receiveHeader() }
            case .waiting(let error):
                if case .tls = error {
                    self.fail("Connection failed. Pair the Macs again.")
                } else { self.onStatus?("Waiting: \(error.localizedDescription)", self.operationID) }
            case .failed: self.fail("Connection failed. Pair again and keep both Macs awake with Wi-Fi enabled.")
            case .cancelled: self.fail("Disconnected")
            default: break
            }
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastProgress) > 10 { self.fail("Connection timed out. Connect again to resume."); return }
            guard self.ready, let connection = self.connection else { return }
            if self.sender {
                connection.send(content: WireProtocol.heartbeat, completion: .contentProcessed { [weak self, weak connection] error in
                    guard let self, self.connection === connection else { return }
                    if error != nil { self.fail("Unable to maintain connection") }
                })
            } else { self.sendDemand() }
        }
        watchdog = timer
        timer.resume()
        candidate.start(queue: queue)
    }

    private func readExactly(_ count: Int, completion: @escaping (Data) -> Void) {
        guard let connection else { return }
        connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self, weak connection] data, _, complete, error in
            guard let self, self.connection === connection else { return }
            guard error == nil, let data, data.count == count else {
                self.fail(complete ? "Other Mac disconnected" : "Interrupted camera stream")
                return
            }
            self.lastProgress = Date()
            completion(data)
        }
    }

    private func receiveAck() {
        readExactly(1) { [weak self] data in
            guard let self else { return }
            if data == WireProtocol.demandOn || data == WireProtocol.demandOff {
                let active = data == WireProtocol.demandOn
                if active != self.remoteDemand {
                    self.remoteDemand = active
                    self.onCaptureDemand?(active, self.operationID)
                }
            } else if data == WireProtocol.acknowledgement, !self.inFlight.isEmpty {
                let began = self.inFlight.removeFirst()
                self.recordFrame(milliseconds: (ProcessInfo.processInfo.systemUptime - began) * 1000)
            } else { self.fail("Invalid stream acknowledgement"); return }
            self.receiveAck()
        }
    }

    private func receiveHeader() {
        readExactly(WireProtocol.headerSize) { [weak self] data in
            guard let self else { return }
            if data == WireProtocol.heartbeat { self.receiveHeader(); return }
            do {
                let length = try WireProtocol.frameLength(header: data)
                self.readExactly(length) { [weak self] frame in
                    guard let self, let connection = self.connection else { return }
                    let began = ProcessInfo.processInfo.systemUptime
                    if let previous = self.lastReceiveTime { self.receiveGaps.append((began - previous) * 1000) }
                    self.lastReceiveTime = began
                    do { try self.onFrame?(frame, self.operationID) }
                    catch { self.fail("Invalid camera frame: \(error.localizedDescription)"); return }
                    self.performanceBytes += frame.count
                    self.recordFrame(milliseconds: (ProcessInfo.processInfo.systemUptime - began) * 1000)
                    connection.send(content: WireProtocol.acknowledgement, completion: .contentProcessed { [weak self, weak connection] error in
                        guard let self, self.connection === connection else { return }
                        if error != nil { self.fail("Unable to acknowledge frame") }
                        else { self.receiveHeader() }
                    })
                }
            } catch { self.fail(error.localizedDescription) }
        }
    }

    private func recordFrame(milliseconds: Double) {
        performanceFrames += 1
        performanceMilliseconds += milliseconds
        let elapsed = ProcessInfo.processInfo.systemUptime - performanceStart
        guard elapsed >= 3 else { return }
        let fps = Double(performanceFrames) / elapsed
        let averageBytes = performanceBytes / max(1, performanceFrames)
        let averageTime = performanceMilliseconds / Double(performanceFrames)
        func percentile(_ samples: [Double], _ percentile: Double) -> Double {
            guard !samples.isEmpty else { return 0 }
            return samples.sorted()[min(samples.count - 1, Int(Double(samples.count - 1) * percentile))]
        }
        let encodeP95 = percentile(encodeDurations, 0.95)
        let gapP95 = percentile(receiveGaps, 0.95)
        let gapMax = receiveGaps.max() ?? 0
        Logger(subsystem: "com.peercam.PeerCam", category: "performance").info(
            "\(self.sender ? "sender" : "receiver", privacy: .public) fps=\(fps) bytes/frame=\(averageBytes) \(self.sender ? "turnaround_ms" : "decode_ms", privacy: .public)=\(averageTime) encode_p95_ms=\(encodeP95) arrival_gap_p95_ms=\(gapP95) arrival_gap_max_ms=\(gapMax) credit_drops=\(self.creditDrops)")
        encodeDurations.removeAll(keepingCapacity: true)
        receiveGaps.removeAll(keepingCapacity: true)
        creditDrops = 0
        performanceStart = ProcessInfo.processInfo.systemUptime
        performanceFrames = 0
        performanceBytes = 0
        performanceMilliseconds = 0
    }

    private func fail(_ message: String) { endConnection(); onStatus?(message, operationID) }
    private func endConnection() {
        epoch = UUID()
        let previous = connection
        connection = nil
        previous?.stateUpdateHandler = nil
        previous?.cancel()
        watchdog?.cancel()
        watchdog = nil
        ready = false
        remoteDemand = false
        requestedCapture = false
        inFlight.removeAll(keepingCapacity: true)
        performanceStart = ProcessInfo.processInfo.systemUptime
        performanceFrames = 0
        performanceBytes = 0
        performanceMilliseconds = 0
        onStreamReset?()
        onDisconnect?(operationID)
    }
    private func stopOnQueue() {
        endConnection()
        pairingAuthorized = false
        listener?.cancel(); listener = nil
        browser?.cancel(); browser = nil
        onPeers?([], operationID)
    }
    deinit { connection?.cancel(); listener?.cancel(); browser?.cancel(); watchdog?.cancel() }
}
