import Foundation
import CoreMedia
import CoreMediaIO
let bridge = VirtualCameraBridge()
guard let device = VirtualCameraBridge.findDevice(named: "PeerCam"),
      let sink = VirtualCameraBridge.findSinkStream(on: device) else {
    print("FAIL: installed camera not found"); exit(1)
}
var queue: Unmanaged<CMSimpleQueue>?
let copied = CMIOStreamCopyBufferQueue(sink, { _,_,_ in }, nil, &queue)
guard copied == noErr, let queue else { print("FAIL: queue unavailable \(copied)"); exit(1) }
let retained = queue.takeRetainedValue()
let status = CMIODeviceStartStream(device, sink)
if status == noErr {
    CMIODeviceStopStream(device, sink)
    print("FAIL: an unrelated adhoc executable was allowed to write video")
    exit(1)
}
print("PASS: unrelated executable rejected with OSStatus \(status), queue capacity \(CMSimpleQueueGetCapacity(retained))")
