import Foundation
import CoreVideo
import CoreMedia
import CoreImage
import VideoToolbox
#if SWIFT_PACKAGE
import PeerCamCore
#endif

public enum CodecError: LocalizedError, CustomStringConvertible {
    case sessionCreateFailed(OSStatus, String)
    case propertyFailed(OSStatus, String)
    case hardwareEncoderUnavailable(String)
    case hardwareDecoderUnavailable(String)
    case encodeFailed(OSStatus)
    case noEncodedFrame(String)
    case decodeFailed(OSStatus)
    case noDecodedFrame(String)
    case malformedPacket(String)
    case dimensionMismatch(String)
    case unsupportedPixelFormat(OSType)
    case needsIDR
    case formatDescriptionFailed(OSStatus)
    case pixelBufferPoolFailed(OSStatus)
    case notIOSurfaceBacked(String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .sessionCreateFailed(let s, let what):
            return "\(what): VT session create failed (\(s))"
        case .propertyFailed(let s, let k):
            return "VTSessionSetProperty \(k) failed (\(s))"
        case .hardwareEncoderUnavailable(let d):
            return "hardware H264 encoder unavailable: \(d)"
        case .hardwareDecoderUnavailable(let d):
            return "hardware H264 decoder unavailable: \(d)"
        case .encodeFailed(let s):
            return "encode failed (\(s))"
        case .noEncodedFrame(let d):
            return "no encoded frame: \(d)"
        case .decodeFailed(let s):
            return "decode failed (\(s))"
        case .noDecodedFrame(let d):
            return "no decoded frame: \(d)"
        case .malformedPacket(let d):
            return "malformed packet: \(d)"
        case .dimensionMismatch(let d):
            return "dimension mismatch: \(d)"
        case .unsupportedPixelFormat(let f):
            return "unsupported pixel format \(f)"
        case .needsIDR:
            return "decoder requires an IDR frame after (re)configure"
        case .formatDescriptionFailed(let s):
            return "CMVideoFormatDescriptionCreateFromH264ParameterSets failed (\(s))"
        case .pixelBufferPoolFailed(let s):
            return "CVPixelBufferPoolCreate/PoolCreatePixelBuffer failed (\(s))"
        case .notIOSurfaceBacked(let d):
            return "decoded frame is not IOSurface-backed: \(d)"
        }
    }
}

public enum CodecConstants {
    /// Default geometry retained for compatibility with existing checkers and
    /// any caller that has not adopted the per-resolution API. Internal codec
    /// paths size themselves from the active `VideoResolution` instead.
    public static let width = 1280
    public static let height = 720
    public static let fps: Int32 = 30
    /// Reference bitrate for 1280x720; other geometries scale by pixel count.
    public static let averageBitRate = 2_500_000
    /// Bytes/second ceiling. 500 kB/s is ~4 Mbps at 720p and scales the same
    /// way as `averageBitRate` so larger geometries keep the same headroom.
    public static let peakBitRateBytesPerSecond = 500_000
    public static let keyFrameInterval = 30
    public static let maxPacketBytes = 2 * 1024 * 1024
    public static let maxParameterSetBytes = 4096
    public static let decodeTimeoutSeconds = 2.0

    /// Average bitrate for one geometry, proportional to pixel count against
    /// the 1280x720 reference. Floors at the reference so small geometries are
    /// never starved below the rate the reference stream already proved usable.
    public static func averageBitRate(for resolution: VideoResolution) -> Int {
        let referencePixels = width * height
        let scaled = Double(averageBitRate) * Double(resolution.width * resolution.height)
            / Double(referencePixels)
        return max(averageBitRate, Int(scaled.rounded()))
    }

    /// Data-rate-limit bytes/second for one geometry. Scaled with the average
    /// bitrate and floored at the reference ceiling for the same reason.
    public static func peakBitRateBytesPerSecond(for resolution: VideoResolution) -> Int {
        let referencePixels = width * height
        let scaled = Double(peakBitRateBytesPerSecond) * Double(resolution.width * resolution.height)
            / Double(referencePixels)
        return max(peakBitRateBytesPerSecond, Int(scaled.rounded()))
    }
    /// Upper bound on a single synchronous VT operation. A real-time 720p30
    /// frame must never keep the caller's transport queue blocked past this.
    public static let stallTimeoutSeconds = 2.0
}

/// Wire packet: u16BE spsLength | u16BE ppsLength | SPS | PPS | AVCC access unit.
struct Packet {
    let sps: Data
    let pps: Data
    let avcc: Data
    let nalTypes: [UInt8]

    /// True when the access unit carries an IDR slice. Some encoders emit SEI or
    /// other NALs ahead of the slice, so every NAL in the unit is inspected.
    var isIDR: Bool { nalTypes.contains(5) }

    static func parse(_ data: Data) throws -> Packet {
        guard data.count <= CodecConstants.maxPacketBytes else {
            throw CodecError.malformedPacket("packet length \(data.count) exceeds max \(CodecConstants.maxPacketBytes)")
        }
        return try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Packet in
            let b = raw.bindMemory(to: UInt8.self)
            guard b.count >= 4 else {
                throw CodecError.malformedPacket("packet shorter than 4-byte parameter-set header")
            }
            let spsLength = Int(b[0]) << 8 | Int(b[1])
            let ppsLength = Int(b[2]) << 8 | Int(b[3])
            guard spsLength > 0, spsLength <= CodecConstants.maxParameterSetBytes else {
                throw CodecError.malformedPacket("spsLength \(spsLength) invalid (max \(CodecConstants.maxParameterSetBytes))")
            }
            guard ppsLength > 0, ppsLength <= CodecConstants.maxParameterSetBytes else {
                throw CodecError.malformedPacket("ppsLength \(ppsLength) invalid (max \(CodecConstants.maxParameterSetBytes))")
            }
            let spsEnd = 4 + spsLength
            let ppsEnd = spsEnd + ppsLength
            guard ppsEnd <= b.count else {
                throw CodecError.malformedPacket("truncated parameter sets: need \(ppsEnd) bytes, have \(b.count)")
            }
            guard let base = b.baseAddress else {
                throw CodecError.malformedPacket("no base address")
            }
            let sps = Data(bytes: base + 4, count: spsLength)
            let pps = Data(bytes: base + spsEnd, count: ppsLength)
            guard sps[0] & 0x1F == 7 else {
                throw CodecError.malformedPacket("SPS NAL header type \(sps[0] & 0x1F), expected 7")
            }
            guard pps[0] & 0x1F == 8 else {
                throw CodecError.malformedPacket("PPS NAL header type \(pps[0] & 0x1F), expected 8")
            }

            var index = ppsEnd
            var nalTypes: [UInt8] = []
            var nalCount = 0
            while index < b.count {
                guard index + 4 <= b.count else {
                    throw CodecError.malformedPacket("truncated NAL length at offset \(index)")
                }
                let length = Int(b[index]) << 24 | Int(b[index + 1]) << 16
                    | Int(b[index + 2]) << 8 | Int(b[index + 3])
                index += 4
                guard length > 0 else {
                    throw CodecError.malformedPacket("zero NAL length at offset \(index - 4)")
                }
                guard length <= b.count - index else {
                    throw CodecError.malformedPacket("NAL length \(length) exceeds remaining \(b.count - index)")
                }
                let nalType = b[index] & 0x1F
                guard nalType != 0, nalType < 24 else {
                    throw CodecError.malformedPacket("invalid NAL header type \(nalType) at offset \(index)")
                }
                nalTypes.append(nalType)
                index += length
                nalCount += 1
            }
            guard nalCount > 0 else {
                throw CodecError.malformedPacket("empty access unit")
            }
            let avcc = Data(bytes: base + ppsEnd, count: b.count - ppsEnd)
            return Packet(sps: sps, pps: pps, avcc: avcc, nalTypes: nalTypes)
        }
    }
}

private final class EncodeOutcome {
    private let lock = NSLock()
    private var status: OSStatus = -1
    private var sample: CMSampleBuffer?
    let semaphore = DispatchSemaphore(value: 0)
    func set(_ s: OSStatus, _ sb: CMSampleBuffer?) {
        lock.lock(); status = s; sample = sb; lock.unlock()
    }
    func get() -> (OSStatus, CMSampleBuffer?) {
        lock.lock(); defer { lock.unlock() }; return (status, sample)
    }
}

private final class DecodeOutcome {
    private let lock = NSLock()
    private var status: OSStatus = -1
    private var image: CVImageBuffer?
    let semaphore = DispatchSemaphore(value: 0)
    func set(_ s: OSStatus, _ i: CVImageBuffer?) {
        lock.lock(); status = s; image = i; lock.unlock()
    }
    func get() -> (OSStatus, CVImageBuffer?) {
        lock.lock(); defer { lock.unlock() }; return (status, image)
    }
}

public final class H264Encoder {
    private var session: VTCompressionSession?
    /// Geometry the live session was created for; a change tears it down.
    private var sessionResolution: VideoResolution?
    private var frameIndex: Int64 = 0
    private var forceKeyFrameOnNext = true
    private var verifiedHardware = false
    private var pool: CVPixelBufferPool?
    /// Geometry the scratch pool was created for; a change drops the pool.
    private var poolResolution: VideoResolution?
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private let ciColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    static let supportedInputFormats: Set<OSType> = [
        kCVPixelFormatType_32BGRA,
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    ]

    public init() {}

    deinit { if let session { VTCompressionSessionInvalidate(session) } }

    /// Creates the VT session on first use. Init stays non-throwing so the
    /// caller can construct the codec on the transport queue; a missing
    /// hardware encoder surfaces as a thrown error from `encode`.
    private func ensureSession(for resolution: VideoResolution) throws -> VTCompressionSession {
        if let session, sessionResolution == resolution { return session }
        // A geometry change invalidates the session: the previous SPS/PPS no
        // longer describe the stream, and the encoder has to emit a fresh IDR
        // before the decoder can track the new size.
        if let session {
            VTCompressionSessionInvalidate(session)
            self.session = nil
            sessionResolution = nil
            verifiedHardware = false
            forceKeyFrameOnNext = true
        }
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        var newSession: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(resolution.width),
            height: Int32(resolution.height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &newSession
        )
        guard createStatus == noErr, let created = newSession else {
            throw CodecError.hardwareEncoderUnavailable(
                "VTCompressionSessionCreate status \(createStatus) for \(resolution.label) H264 with RequireHardwareAcceleratedVideoEncoder")
        }
        do {
            try H264Encoder.set(created, kVTCompressionPropertyKey_RealTime, true)
            try H264Encoder.set(created, kVTCompressionPropertyKey_AllowFrameReordering, false)
            try H264Encoder.set(created, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel)
            try H264Encoder.set(created, kVTCompressionPropertyKey_ExpectedFrameRate, CodecConstants.fps)
            try H264Encoder.set(created, kVTCompressionPropertyKey_MaxKeyFrameInterval, CodecConstants.keyFrameInterval)
            try H264Encoder.set(
                created,
                kVTCompressionPropertyKey_AverageBitRate,
                CodecConstants.averageBitRate(for: resolution)
            )
            try H264Encoder.set(created, kVTCompressionPropertyKey_DataRateLimits,
                                [CodecConstants.peakBitRateBytesPerSecond(for: resolution), 1] as CFArray)
        } catch {
            VTCompressionSessionInvalidate(created)
            throw error
        }
        session = created
        sessionResolution = resolution
        verifiedHardware = false
        forceKeyFrameOnNext = true
        return created
    }

    /// Encodes one frame synchronously and returns the wire packet.
    /// Caller must serialize calls on one background queue.
    public func encode(_ buffer: CVPixelBuffer, resolution: VideoResolution = .hd720) throws -> Data {
        let session = try ensureSession(for: resolution)
        let source = try normalized(buffer, resolution: resolution)

        let presentationTime = CMTime(value: CMTimeValue(frameIndex), timescale: CodecConstants.fps)
        var frameProperties: [CFString: Any] = [:]
        if forceKeyFrameOnNext {
            frameProperties[kVTEncodeFrameOptionKey_ForceKeyFrame] = true
        }

        let outcome = EncodeOutcome()
        var infoFlags = VTEncodeInfoFlags()
        let encodeStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: source,
            presentationTimeStamp: presentationTime,
            duration: CMTime(value: 1, timescale: CodecConstants.fps),
            frameProperties: frameProperties.isEmpty ? nil : frameProperties as CFDictionary,
            infoFlagsOut: &infoFlags
        ) { status, _, sampleBuffer in
            outcome.set(status, sampleBuffer)
            outcome.semaphore.signal()
        }
        guard encodeStatus == noErr else { throw CodecError.encodeFailed(encodeStatus) }

        // Bounded wait: never let a stalled encoder pin the caller's transport
        // queue. The output handler is expected to fire before this elapses.
        if outcome.semaphore.wait(timeout: .now() + CodecConstants.stallTimeoutSeconds) == .timedOut {
            // An unbounded CompleteFrames here would reintroduce the stall we
            // are guarding against. Tear the session down instead: the next
            // encode builds a fresh one and starts with an IDR. The captured
            // outcome box stays valid if the old callback lands late.
            VTCompressionSessionInvalidate(session)
            self.session = nil
            sessionResolution = nil
            verifiedHardware = false
            forceKeyFrameOnNext = true
            throw CodecError.noEncodedFrame(
                "encoder produced no frame within \(CodecConstants.stallTimeoutSeconds)s; session rebuilt on next encode")
        }

        let (callbackStatus, sampleBuffer) = outcome.get()
        guard callbackStatus == noErr else { throw CodecError.encodeFailed(callbackStatus) }
        guard let sampleBuffer else {
            throw CodecError.noEncodedFrame("VT output handler produced no sample buffer for pts \(presentationTime.value)")
        }
        if !verifiedHardware { try verifyHardwareAcceleration(session) }
        let packet = try H264Encoder.packet(from: sampleBuffer)
        frameIndex += 1
        forceKeyFrameOnNext = false
        return packet
    }

    /// Discards the previous connection's codec state; the next frame is an IDR.
    public func reset() {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
        sessionResolution = nil
        pool = nil
        poolResolution = nil
        frameIndex = 0
        verifiedHardware = false
        forceKeyFrameOnNext = true
    }

    private func verifyHardwareAcceleration(_ session: VTCompressionSession) throws {
        var value: CFTypeRef?
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            VTSessionCopyProperty(
                session,
                key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                allocator: kCFAllocatorDefault,
                valueOut: pointer
            )
        }
        guard status == noErr, let flag = value as? Bool else {
            throw CodecError.hardwareEncoderUnavailable("kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder unreadable (status \(status))")
        }
        guard flag else {
            throw CodecError.hardwareEncoderUnavailable("session fell back to software H264 encoding")
        }
        verifiedHardware = true
    }

    private static func set(_ session: VTCompressionSession, _ key: CFString, _ value: Any) throws {
        let status = VTSessionSetProperty(session, key: key, value: value as CFTypeRef)
        guard status == noErr else { throw CodecError.propertyFailed(status, key as String) }
    }

    private func normalized(_ buffer: CVPixelBuffer, resolution: VideoResolution) throws -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        if width == resolution.width, height == resolution.height,
           H264Encoder.supportedInputFormats.contains(format) {
            return buffer
        }

        if pool == nil || poolResolution != resolution {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: resolution.width,
                kCVPixelBufferHeightKey: resolution.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            var newPool: CVPixelBufferPool?
            let status = CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary,
                attributes as CFDictionary,
                &newPool
            )
            guard status == kCVReturnSuccess, newPool != nil else {
                throw CodecError.pixelBufferPoolFailed(status)
            }
            pool = newPool
            poolResolution = resolution
        }
        guard let pool else { throw CodecError.pixelBufferPoolFailed(-1) }
        var destination: CVPixelBuffer?
        let poolStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destination)
        guard poolStatus == kCVReturnSuccess, let destination else {
            throw CodecError.pixelBufferPoolFailed(poolStatus)
        }

        let scale = min(CGFloat(resolution.width) / CGFloat(width),
                        CGFloat(resolution.height) / CGFloat(height))
        let scaledWidth = CGFloat(width) * scale
        let scaledHeight = CGFloat(height) * scale
        let bounds = CGRect(x: 0, y: 0, width: resolution.width, height: resolution.height)
        let source = CIImage(cvPixelBuffer: buffer)
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(
                translationX: (CGFloat(resolution.width) - scaledWidth) / 2,
                y: (CGFloat(resolution.height) - scaledHeight) / 2))
        let composed = source.composited(over: CIImage(color: .black).cropped(to: bounds))
        ciContext.render(composed, to: destination, bounds: bounds, colorSpace: ciColorSpace)
        return destination
    }

    private static func packet(from sampleBuffer: CMSampleBuffer) throws -> Data {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else {
            throw CodecError.noEncodedFrame("sample buffer has no format description")
        }
        let (sps, pps) = try parameterSets(from: format)
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            throw CodecError.noEncodedFrame("sample buffer has no data buffer")
        }
        var totalLength = 0
        var lengthAtOffset = 0
        var pointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &pointer
        )
        guard status == noErr, totalLength > 0 else {
            throw CodecError.noEncodedFrame("CMBlockBufferGetDataPointer status \(status)")
        }
        guard sps.count <= CodecConstants.maxParameterSetBytes,
              pps.count <= CodecConstants.maxParameterSetBytes,
              totalLength <= CodecConstants.maxPacketBytes - 4 - sps.count - pps.count else {
            throw CodecError.noEncodedFrame("encoded packet exceeds wire limits")
        }
        let accessUnit = Data(count: totalLength)
        var mutable = accessUnit
        let copyStatus = mutable.withUnsafeMutableBytes { raw -> OSStatus in
            CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: totalLength,
                destination: raw.baseAddress!
            )
        }
        guard copyStatus == noErr else {
            throw CodecError.noEncodedFrame("CMBlockBufferCopyDataBytes status \(copyStatus)")
        }

        var packet = Data(capacity: 4 + sps.count + pps.count + totalLength)
        var spsLength = UInt16(sps.count).bigEndian
        var ppsLength = UInt16(pps.count).bigEndian
        withUnsafeBytes(of: &spsLength) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &ppsLength) { packet.append(contentsOf: $0) }
        packet.append(sps)
        packet.append(pps)
        packet.append(mutable)
        return packet
    }

    private static func parameterSets(from format: CMFormatDescription) throws -> (Data, Data) {
        var count: size_t = 0
        let countStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &count,
            nalUnitHeaderLengthOut: nil
        )
        guard countStatus == noErr, count >= 2 else {
            throw CodecError.noEncodedFrame("parameter set count \(count) (status \(countStatus))")
        }
        var spsPointer: UnsafePointer<UInt8>?
        var spsSize: size_t = 0
        var ppsPointer: UnsafePointer<UInt8>?
        var ppsSize: size_t = 0
        let spsStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: &spsPointer,
            parameterSetSizeOut: &spsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        let ppsStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 1, parameterSetPointerOut: &ppsPointer,
            parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
        guard spsStatus == noErr, ppsStatus == noErr,
              let spsPointer, let ppsPointer, spsSize > 0, ppsSize > 0 else {
            throw CodecError.noEncodedFrame("parameter set extraction failed (\(spsStatus)/\(ppsStatus))")
        }
        return (Data(bytes: spsPointer, count: spsSize), Data(bytes: ppsPointer, count: ppsSize))
    }
}

public final class H264Decoder {
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    /// Geometry the live session and its destination pool were built for.
    private var activeResolution: VideoResolution?
    private var awaitingIDR = true
    private var frameIndex: Int64 = 0
    private var verifiedHardware = false

    public init() {}

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    /// Decodes one wire packet synchronously into a 32BGRA IOSurface buffer
    /// sized to the stream's own geometry. The SPS dimensions must name one of
    /// the four advertised resolutions; anything else is rejected before a
    /// VideoToolbox session or pixel buffer pool is created. A geometry change
    /// mid-stream reconfigure and therefore requires an IDR to resume.
    /// Caller must serialize calls on one background queue.
    public func decode(_ data: Data) throws -> CVPixelBuffer {
        let packet = try Packet.parse(data)
        let newFormat = try H264Decoder.makeFormat(sps: packet.sps, pps: packet.pps)
        let dimensions = CMVideoFormatDescriptionGetDimensions(newFormat)
        // Read the SPS geometry and gate on the supported set before any VT
        // work; an unsupported size must never reach VTDecompressionSessionCreate.
        guard let resolution = VideoResolution(width: Int(dimensions.width), height: Int(dimensions.height)) else {
            throw CodecError.dimensionMismatch(
                "stream is \(dimensions.width)x\(dimensions.height), not one of the supported resolutions")
        }
        if session == nil || format == nil
            || !CMFormatDescriptionEqual(format, otherFormatDescription: newFormat) {
            // Reconfiguring invalidates the session and its pool, and clears
            // the IDR gate: the first frame at the new geometry must be an IDR.
            try configure(newFormat, resolution: resolution)
        }
        guard let session, let activeResolution else { throw CodecError.decodeFailed(-1) }
        guard !awaitingIDR || packet.isIDR else { throw CodecError.needsIDR }
        if !verifiedHardware { try verifyHardwareAcceleration(session) }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: packet.avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: packet.avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else {
            throw CodecError.decodeFailed(blockStatus)
        }
        let fillStatus = packet.avcc.withUnsafeBytes { raw -> OSStatus in
            CMBlockBufferReplaceDataBytes(
                with: raw.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: packet.avcc.count
            )
        }
        guard fillStatus == kCMBlockBufferNoErr else { throw CodecError.decodeFailed(fillStatus) }

        var sampleBuffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CodecConstants.fps),
            presentationTimeStamp: CMTime(value: CMTimeValue(frameIndex), timescale: CodecConstants.fps),
            decodeTimeStamp: .invalid
        )
        var sampleSize = packet.avcc.count
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: newFormat,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else {
            throw CodecError.decodeFailed(sampleStatus)
        }
        if !packet.isIDR {
            CMSetAttachment(sampleBuffer, key: kCMSampleAttachmentKey_NotSync,
                            value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate)
        }

        let outcome = DecodeOutcome()
        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            infoFlagsOut: &infoFlags
        ) { status, _, image, _, _ in
            outcome.set(status, image)
            outcome.semaphore.signal()
        }
        guard decodeStatus == noErr else { throw CodecError.decodeFailed(decodeStatus) }
        // Bounded wait first. Calling VTDecompressionSessionWaitForAsynchronousFrames
        // ahead of this would block unboundedly on a stalled decoder.
        if outcome.semaphore.wait(timeout: .now() + CodecConstants.decodeTimeoutSeconds) == .timedOut {
            // The session is left in an indeterminate state; invalidate so the
            // next decode reconfigures and demands an IDR. The output closure
            // owns its result safely even if completion arrives after timeout.
            reset()
            throw CodecError.noDecodedFrame(
                "decode callback timed out after \(CodecConstants.decodeTimeoutSeconds)s; session reset")
        }
        // Contract-required synchronous drain; the callback has already fired,
        // so this returns immediately on the normal path.
        let waitStatus = VTDecompressionSessionWaitForAsynchronousFrames(session)
        guard waitStatus == noErr else { throw CodecError.decodeFailed(waitStatus) }
        let (callbackStatus, imageBuffer) = outcome.get()
        guard callbackStatus == noErr else { throw CodecError.decodeFailed(callbackStatus) }
        guard let imageBuffer else {
            throw CodecError.noDecodedFrame("VT decode callback returned no image buffer")
        }
        guard let pixelBuffer = imageBuffer as CVPixelBuffer? else {
            throw CodecError.noDecodedFrame("decode callback image buffer is not a CVPixelBuffer")
        }
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard format == kCVPixelFormatType_32BGRA else {
            throw CodecError.unsupportedPixelFormat(format)
        }
        guard CVPixelBufferGetWidth(pixelBuffer) == activeResolution.width,
              CVPixelBufferGetHeight(pixelBuffer) == activeResolution.height else {
            throw CodecError.dimensionMismatch(
                "decoded \(CVPixelBufferGetWidth(pixelBuffer))x\(CVPixelBufferGetHeight(pixelBuffer))")
        }
        // Downstream preview and bridge paths blit through IOSurface; a plain
        // CVPixelBuffer here would silently cost an extra copy per frame.
        guard CVPixelBufferGetIOSurface(pixelBuffer) != nil else {
            throw CodecError.notIOSurfaceBacked(
                "decoded \(activeResolution.label) frame has no IOSurface backing")
        }
        awaitingIDR = false
        frameIndex += 1
        return pixelBuffer
    }

    /// Tears the session down; the next accepted frame must be an IDR.
    public func reset() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        activeResolution = nil
        awaitingIDR = true
        verifiedHardware = false
    }

    private func configure(_ newFormat: CMFormatDescription, resolution: VideoResolution) throws {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        activeResolution = nil

        let specification: [CFString: Any] = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true,
        ]
        let destinationAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: resolution.width,
            kCVPixelBufferHeightKey: resolution.height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: newFormat,
            decoderSpecification: specification as CFDictionary,
            imageBufferAttributes: destinationAttributes as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &newSession
        )
        guard status == noErr, let newSession else {
            throw CodecError.hardwareDecoderUnavailable(
                "VTDecompressionSessionCreate status \(status) for H264 with RequireHardwareAcceleratedVideoDecoder")
        }
        session = newSession
        format = newFormat
        activeResolution = resolution
        verifiedHardware = false
        awaitingIDR = true
    }

    private func verifyHardwareAcceleration(_ session: VTDecompressionSession) throws {
        var value: CFTypeRef?
        let status = withUnsafeMutablePointer(to: &value) { pointer in
            VTSessionCopyProperty(
                session,
                key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                allocator: kCFAllocatorDefault,
                valueOut: pointer
            )
        }
        guard status == noErr, let flag = value as? Bool else {
            throw CodecError.hardwareDecoderUnavailable(
                "kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder unreadable (status \(status))")
        }
        guard flag else {
            throw CodecError.hardwareDecoderUnavailable("session fell back to software H264 decoding")
        }
        verifiedHardware = true
    }

    private static func makeFormat(sps: Data, pps: Data) throws -> CMFormatDescription {
        var format: CMFormatDescription?
        var sizes = [sps.count, pps.count]
        let status = sps.withUnsafeBytes { spsRaw -> OSStatus in
            pps.withUnsafeBytes { ppsRaw -> OSStatus in
                guard let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                let pointers = [spsBase, ppsBase]
                return pointers.withUnsafeBufferPointer { buffer in
                    CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: buffer.baseAddress!,
                        parameterSetSizes: &sizes,
                        nalUnitHeaderLength: 4,
                        formatDescriptionOut: &format
                    )
                }
            }
        }
        guard status == noErr, let format else {
            throw CodecError.formatDescriptionFailed(status)
        }
        return format
    }
}
