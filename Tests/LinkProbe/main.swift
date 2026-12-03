// Diagnostic synthetic video traffic only. No camera access, pairing keys, or image capture.
import Foundation
import Network
let args = CommandLine.arguments
let server = args[1] == "server"
let host = args[2]
let qos = args[3] == "video"
let duration = args.count > 4 ? Double(args[4])! : 8.0
let queue = DispatchQueue(label: "link.probe")
let parameters = try PeerTransport.parameters(key: "F0E1D2C3B4A5968778695A4B3C2D1E0F")
parameters.serviceClass = qos ? .interactiveVideo : .bestEffort
var listener: NWListener?
var browser: NWBrowser?
var connection: NWConnection?
var timer: DispatchSourceTimer?
var outstanding: [Double] = []
var roundTrips: [Double] = []
var gaps: [Double] = []
var count = 0
var started = 0.0
var last = 0.0
var done = false
func now() -> Double { ProcessInfo.processInfo.systemUptime }
func percentile(_ xs: [Double], _ p: Double) -> Double {
    guard !xs.isEmpty else { return 0 }
    return xs.sorted()[min(xs.count - 1, Int(Double(xs.count - 1) * p))]
}
func finish(_ message: String = "") {
    guard !done else { return }; done = true
    let result: [String: Any] = ["role":server ? "sender" : "receiver", "qos":qos ? "video" : "default", "frames":count, "fps":Double(count)/max(0.001,now()-started), "rtt_p50_ms":percentile(roundTrips,0.5)*1000, "rtt_p95_ms":percentile(roundTrips,0.95)*1000, "gap_p95_ms":percentile(gaps,0.95)*1000, "gap_max_ms":(gaps.max() ?? 0)*1000, "error":message]
    if let data = try? JSONSerialization.data(withJSONObject:result, options:.sortedKeys), let text=String(data:data,encoding:.utf8) { print(text) }
    timer?.cancel(); connection?.cancel(); listener?.cancel()
    exit(message.isEmpty ? 0 : 1)
}
func read(_ size: Int, _ body: @escaping (Data)->Void) {
    connection?.receive(minimumIncompleteLength:size,maximumLength:size) { data,_,_,error in
        guard error == nil, let data, data.count == size else { finish(started > 0 && now()-started > duration-0.25 ? "" : "read failed"); return }
        body(data)
    }
}
func ack() {
    read(1) { data in
        guard data == WireProtocol.acknowledgement, !outstanding.isEmpty else { finish("bad ACK"); return }
        roundTrips.append(now()-outstanding.removeFirst()); count += 1; ack()
    }
}
func frame() {
    read(8) { header in
        guard let length = try? WireProtocol.frameLength(header:header) else { finish("bad header"); return }
        read(length) { _ in
            let current=now()
            if last>0 { gaps.append(current-last) }; last=current; count += 1
            connection?.send(content:WireProtocol.acknowledgement, completion:.contentProcessed { error in
                if error != nil { finish("ACK error") } else { frame() }
            })
        }
    }
}
func attach(_ c: NWConnection) {
    connection=c
    c.stateUpdateHandler = { state in
        switch state {
        case .ready:
            started=now()
            if server {
                ack()
                let payload=Data(repeating:0x71,count:10000)
                let message=(try! WireProtocol.header(length:payload.count))+payload
                let tick=DispatchSource.makeTimerSource(queue:queue); timer=tick
                tick.schedule(deadline:.now(),repeating:.nanoseconds(1_000_000_000/30))
                tick.setEventHandler {
                    guard outstanding.count<3 else { return }
                    outstanding.append(now())
                    c.send(content:message,completion:.contentProcessed { error in if error != nil { finish("send error") } })
                }
                tick.resume()
            } else { frame() }
            queue.asyncAfter(deadline:.now()+duration) { finish() }
        case .failed(let error): finish("connection: \(error)")
        default: break
        }
    }
    c.start(queue:queue)
}
if server {
    let l=try NWListener(using:parameters,on:54051); listener=l
    l.service = NWListener.Service(name:"PeerCam LinkProbe",type:"_pcprobe._tcp")
    l.newConnectionHandler = { c in if connection == nil { attach(c) } else { c.cancel() } }
    l.stateUpdateHandler = { s in if case .failed(let e) = s { finish("listener: \(e)") } }
    l.start(queue:queue)
} else if host == "direct-discovery" {
    let b=NWBrowser(for:.bonjour(type:"_pcprobe._tcp",domain:nil),using:parameters); browser=b
    b.browseResultsChangedHandler = { results,_ in
        guard connection == nil else { return }
        for result in results {
            guard let direct=result.interfaces.first(where: { $0.name == "awdl0" }),
                  case let .service(name,type,domain,_) = result.endpoint else { continue }
            parameters.requiredInterface = direct
            attach(NWConnection(to:.service(name:name,type:type,domain:domain,interface:direct),using:parameters))
            break
        }
    }
    b.start(queue:queue)
} else { attach(NWConnection(host:NWEndpoint.Host(host),port:54051,using:parameters)) }
queue.asyncAfter(deadline:.now()+duration+8) { finish("connect timeout") }
dispatchMain()
