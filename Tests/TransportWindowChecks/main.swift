import Foundation
import Network

let key = "00112233445566778899AABBCCDDEEFF"
let sender = PeerTransport()
let io = DispatchQueue(label: "window.check")
let lock = NSLock()
var produced = 0
var received: [UInt8] = []
var client: NWConnection?
var timer: DispatchSourceTimer?
func finish(_ good: Bool, _ message: String) -> Never {
    timer?.cancel(); client?.cancel(); sender.stop()
    print("\(good ? "PASS" : "FAIL"): \(message)")
    exit(good ? 0 : 1)
}
func readFrame() {
    client!.receive(minimumIncompleteLength: 8, maximumLength: 8) { data,_,_,error in
        guard error == nil, let data, let size = try? WireProtocol.frameLength(header: data) else { finish(false,"frame header") }
        client!.receive(minimumIncompleteLength: size, maximumLength: size) { payload,_,_,error in
            guard error == nil, let payload, let first = payload.first else { finish(false,"payload") }
            lock.lock(); received.append(first); lock.unlock()
            readFrame()
        }
    }
}
sender.onListening = { port in
    do {
        let c = NWConnection(host: "127.0.0.1", port: port, using: try PeerTransport.parameters(key: key))
        client = c
        c.stateUpdateHandler = { state in if case .ready = state { readFrame() } }
        c.start(queue: io)
    } catch { finish(false,"TLS configuration") }
}
sender.onConnectionReady = { _ in
    let tick = DispatchSource.makeTimerSource(queue: io)
    timer = tick
    var attempt: UInt8 = 0
    tick.schedule(deadline: .now(), repeating: .milliseconds(3))
    tick.setEventHandler {
        let id = attempt; attempt &+= 1
        sender.sendFrame {
            lock.lock(); produced += 1; lock.unlock()
            return Data([id])
        }
    }
    tick.resume()
    io.asyncAfter(deadline: .now()+0.25) {
        tick.cancel()
        lock.lock(); let count = produced; let countReceived = received.count; lock.unlock()
        guard count == 3, countReceived == 3 else { finish(false,"No ACKs: expected exactly 3 encoded/sent frames, got \(count)/\(countReceived)") }
        // One acknowledgement reopens one credit. Rejected raw frames must
        // not remain in a backlog ahead of a new captured frame.
        client!.send(content: WireProtocol.acknowledgement, completion: .contentProcessed { _ in })
        io.asyncAfter(deadline: .now()+0.08) {
            sender.sendFrame {
                lock.lock(); produced += 1; lock.unlock()
                return Data([201])
            }
            io.asyncAfter(deadline: .now()+0.1) {
                lock.lock(); let count = produced; let frames = received; lock.unlock()
                guard count == 4, frames.count == 4, frames.last == 201 else { finish(false,"Credit recovery retained a stale raw frame or exceeded capacity: \(count)/\(frames)") }
                finish(true,"3 frames maximum before ACK; blocked raw frames never encoded; ACK admits the newest frame")
            }
        }
    }
}
try sender.listen(key: key, name: "PeerCam window check")
io.asyncAfter(deadline: .now()+4) { finish(false,"TLS loopback timed out") }
dispatchMain()
