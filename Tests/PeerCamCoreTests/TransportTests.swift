import XCTest
import Network
@testable import PeerCamCore

final class TransportTests: XCTestCase {
    private let key = "00112233445566778899AABBCCDDEEFF"

    private func receiveAcknowledgement(_ connection: NWConnection, completion: @escaping (Data?, NWError?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { data, _, _, error in
            if error == nil, data == WireProtocol.demandOn || data == WireProtocol.demandOff {
                self.receiveAcknowledgement(connection, completion: completion)
            } else { completion(data, error) }
        }
    }

    func testIdleConnectionStaysAliveAndCaptureDemandResumes() throws {
        let sender = PeerTransport()
        let receiver = PeerTransport()
        let listening = expectation(description: "listener")
        let active = expectation(description: "camera requested twice")
        active.expectedFulfillmentCount = 2
        let paused = expectation(description: "camera released")
        let frames = expectation(description: "video after both activations")
        frames.expectedFulfillmentCount = 2
        let session = UUID()
        var port: NWEndpoint.Port?
        sender.onListening = { port = $0; listening.fulfill() }
        sender.onCaptureDemand = { demand, id in
            XCTAssertEqual(id, session)
            if demand {
                active.fulfill()
                sender.sendFrame { Data([42]) }
            } else { paused.fulfill() }
        }
        var received = 0
        receiver.onFrame = { data, _ in
            XCTAssertEqual(data, Data([42]))
            received += 1
            frames.fulfill()
            if received == 1 { receiver.setCaptureDemand(false) }
        }
        try sender.listen(key: key, name: UUID().uuidString, session: session)
        defer { sender.stop(); receiver.stop() }
        wait(for: [listening], timeout: 5)
        try receiver.connect(to: CameraPeer(endpoint: .hostPort(host: "127.0.0.1", port: try XCTUnwrap(port)), name: "test"), key: key)
        // Wait longer than the connection watchdog while no camera is in use.
        let idle = expectation(description: "idle period")
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { idle.fulfill() }
        wait(for: [idle], timeout: 15)
        receiver.setCaptureDemand(true)
        wait(for: [paused], timeout: 5)
        receiver.setCaptureDemand(true)
        wait(for: [active, frames], timeout: 5)
    }

    func testPairingGateRejectsEvenCorrectStreamKeyUntilAuthorized() throws {
        let sender = PeerTransport()
        let session = UUID()
        let listening = expectation(description: "guarded listener ready")
        let refused = expectation(description: "unpaired connection rejected")
        let accepted = expectation(description: "paired connection ready")
        let queue = DispatchQueue(label: "test.pairing-gate")
        var port: NWEndpoint.Port?
        sender.onListening = { port = $0; listening.fulfill() }
        sender.onConnectionReady = { id in
            XCTAssertEqual(id, session)
            accepted.fulfill()
        }
        try sender.listen(key: key, name: UUID().uuidString, session: session, requirePairing: true)
        defer { sender.stop() }
        wait(for: [listening], timeout: 5)
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(port))
        let unpaired = NWConnection(to: endpoint, using: try PeerTransport.parameters(key: key))
        var rejected = false
        unpaired.stateUpdateHandler = { state in
            switch state {
            case .ready: XCTFail("Correct key bypassed pairing gate")
            case .failed, .waiting:
                if !rejected { rejected = true; refused.fulfill() }
            default: break
            }
        }
        unpaired.start(queue: queue)
        defer { unpaired.cancel() }
        wait(for: [refused], timeout: 5)
        XCTAssertFalse(sender.authorizePairing(session: UUID()), "Stale pairing session must not open gate")
        XCTAssertTrue(sender.authorizePairing(session: session))
        XCTAssertFalse(sender.authorizePairing(session: session), "Code pairing and remembered reconnect must not both claim one video session")
        let paired = NWConnection(to: endpoint, using: try PeerTransport.parameters(key: key))
        paired.start(queue: queue)
        defer { paired.cancel() }
        wait(for: [accepted], timeout: 5)
        sender.stop()
        XCTAssertFalse(sender.authorizePairing(session: session), "Stop must revoke pairing authorization")
    }

    func testEncryptedFragmentedFrameAndAcknowledgement() throws {
        let queue = DispatchQueue(label: "test.fragmented")
        let listener = try NWListener(using: PeerTransport.parameters(key: key))
        let receiver = PeerTransport()
        let acknowledged = expectation(description: "receiver decodes before acknowledging")
        let frame = Data([0xff, 0xd8, 1, 2, 3, 0xff, 0xd9])
        var inbound: NWConnection?
        var didReceiveFrame = false
        receiver.onFrame = { data, _ in
            XCTAssertEqual(data, frame)
            didReceiveFrame = true
        }
        listener.newConnectionHandler = { connection in
            inbound = connection
            connection.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                let payload = try! WireProtocol.header(length: frame.count) + frame
                // Exercise header fragmentation and a payload split across sends.
                for byte in payload {
                    connection.send(content: Data([byte]), completion: .contentProcessed { error in XCTAssertNil(error) })
                }
                self.receiveAcknowledgement(connection) { data, error in
                    XCTAssertNil(error)
                    XCTAssertEqual(data, WireProtocol.acknowledgement)
                    XCTAssertTrue(didReceiveFrame)
                    acknowledged.fulfill()
                }
            }
            connection.start(queue: queue)
        }
        listener.stateUpdateHandler = { state in
            guard case .ready = state, let port = listener.port else { return }
            try! receiver.connect(to: CameraPeer(endpoint: .hostPort(host: "127.0.0.1", port: port), name: "Test"), key: self.key)
        }
        listener.start(queue: queue)
        defer { receiver.stop(); inbound?.cancel(); listener.cancel() }
        wait(for: [acknowledged], timeout: 12)
    }

    func testWrongPairingKeyNeverDeliversVideo() throws {
        let queue = DispatchQueue(label: "test.wrong-key")
        let listener = try NWListener(using: PeerTransport.parameters(key: key))
        let receiver = PeerTransport()
        let rejected = expectation(description: "mismatched PSK rejected")
        var inbound: NWConnection?
        receiver.onFrame = { _, _ in XCTFail("Unauthenticated video reached receiver") }
        receiver.onStatus = { message, _ in
            if message.hasPrefix("Connection failed") || message.hasPrefix("Connection timed out") { rejected.fulfill() }
        }
        listener.newConnectionHandler = { connection in
            inbound = connection
            connection.stateUpdateHandler = { state in
                if case .ready = state { XCTFail("Wrong PSK completed TLS handshake") }
            }
            connection.start(queue: queue)
        }
        listener.stateUpdateHandler = { state in
            guard case .ready = state, let port = listener.port else { return }
            try! receiver.connect(to: CameraPeer(endpoint: .hostPort(host: "127.0.0.1", port: port), name: "Test"), key: String(repeating: "A", count: 32))
        }
        listener.start(queue: queue)
        defer { receiver.stop(); inbound?.cancel(); listener.cancel() }
        wait(for: [rejected], timeout: 12)
    }

    func testOversizedRemoteFrameDisconnectsWithoutDelivery() throws {
        let queue = DispatchQueue(label: "test.oversized")
        let listener = try NWListener(using: PeerTransport.parameters(key: key))
        let receiver = PeerTransport()
        let rejected = expectation(description: "reject announced huge frame")
        var inbound: NWConnection?
        receiver.onFrame = { _, _ in XCTFail("Oversized frame reached image decoder") }
        receiver.onStatus = { message, _ in if message.contains("permitted size") { rejected.fulfill() } }
        listener.newConnectionHandler = { connection in
            inbound = connection
            connection.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                connection.send(content: Data(WireProtocol.magic + [255, 255, 255, 255]), completion: .contentProcessed { _ in })
            }
            connection.start(queue: queue)
        }
        listener.stateUpdateHandler = { state in
            guard case .ready = state, let port = listener.port else { return }
            try! receiver.connect(to: CameraPeer(endpoint: .hostPort(host: "127.0.0.1", port: port), name: "Test"), key: self.key)
        }
        listener.start(queue: queue)
        defer { receiver.stop(); inbound?.cancel(); listener.cancel() }
        wait(for: [rejected], timeout: 12)
    }
    func testUnavailableDirectRouteDoesNotTearDownAnExistingStream() throws {
        let queue = DispatchQueue(label: "test.direct-route")
        let listener = try NWListener(using: PeerTransport.parameters(key: key))
        let receiver = PeerTransport()
        let continued = expectation(description: "existing stream survives unavailable route")
        var inbound: NWConnection?
        var received = 0
        receiver.onFrame = { _, _ in received += 1 }
        listener.newConnectionHandler = { connection in
            inbound = connection
            connection.stateUpdateHandler = { state in
                guard case .ready = state else { return }
                let packet = try! WireProtocol.header(length: 1) + Data([7])
                connection.send(content: packet, completion: .contentProcessed { _ in })
                self.receiveAcknowledgement(connection) { ack, _ in
                    XCTAssertEqual(ack, WireProtocol.acknowledgement)
                    let missing = CameraPeer(endpoint: .service(name: "Absent", type: WireProtocol.serviceType, domain: "local.", interface: nil), name: "Absent")
                    do {
                        try receiver.connect(to: missing, key: self.key, direct: true)
                        XCTFail("An unavailable direct route must fail before replacing the connection")
                    } catch PeerCamError.directUnavailable {
                        // Expected route-validation failure.
                    } catch { XCTFail("Unexpected route error: \(error)") }
                    connection.send(content: packet, completion: .contentProcessed { _ in })
                    self.receiveAcknowledgement(connection) { next, _ in
                        XCTAssertEqual(next, WireProtocol.acknowledgement)
                        XCTAssertEqual(received, 2, "Failed route selection must not disturb the current authenticated stream")
                        continued.fulfill()
                    }
                }
            }
            connection.start(queue: queue)
        }
        listener.stateUpdateHandler = { state in
            guard case .ready = state, let port = listener.port else { return }
            try! receiver.connect(to: CameraPeer(endpoint: .hostPort(host: "127.0.0.1", port: port), name: "Test"), key: self.key)
        }
        listener.start(queue: queue)
        defer { receiver.stop(); inbound?.cancel(); listener.cancel() }
        wait(for: [continued], timeout: 12)
    }

}
