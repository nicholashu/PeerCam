import Foundation
import CoreVideo
import CoreMedia

// Real VideoToolbox output carries colour/field attachments absent from the
// advertised camera format. Reusing the latter used to reject every frame.
var raw: CVPixelBuffer?
guard CVPixelBufferCreate(kCFAllocatorDefault, 1280, 720, kCVPixelFormatType_32BGRA,
    [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &raw) == kCVReturnSuccess,
    let raw else { fatalError("fixture allocation") }
CVPixelBufferLockBaseAddress(raw, [])
memset(CVPixelBufferGetBaseAddress(raw), 127, CVPixelBufferGetBytesPerRow(raw) * 720)
CVPixelBufferUnlockBaseAddress(raw, [])
let decoded = try H264Decoder().decode(H264Encoder().encode(raw, resolution: .hd720))
var advertised: CMFormatDescription?
guard CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA,
    width: 1280, height: 720, extensions: nil, formatDescriptionOut: &advertised) == noErr,
    let advertised else { fatalError("fixture format") }
guard !CMVideoFormatDescriptionMatchesImageBuffer(advertised, imageBuffer: decoded) else {
    fatalError("fixture must exercise decoded metadata mismatch")
}
let now = CMClockGetTime(CMClockGetHostTimeClock())
guard let sample = PeerCamProvider.makeSampleBuffer(pixelBuffer: decoded,
    formatDescription: advertised, presentationTime: now),
    let matched = CMSampleBufferGetFormatDescription(sample),
    CMVideoFormatDescriptionMatchesImageBuffer(matched, imageBuffer: decoded),
    CMSampleBufferGetPresentationTimeStamp(sample) == now else {
    fatalError("decoded frame was dropped or its format/timing changed")
}
print("PASS decoded camera frames retain matching colour metadata and host timestamp")

// A replaced device is deallocated after streaming stops. It must not enqueue
// a callback that tries to form a weak reference to the dying provider.
weak var releasedProvider: PeerCamProvider?
autoreleasepool {
    let provider = try! PeerCamProvider.make()
    releasedProvider = provider
    provider.startOutput()
    provider.stopOutput()
}
guard releasedProvider == nil else { fatalError("replaced provider was not released") }
print("PASS streaming camera provider can be safely replaced")
