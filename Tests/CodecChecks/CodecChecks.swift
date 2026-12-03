#if PEERCAM_CODEC_CHECKS
import Foundation
import CoreVideo
import CoreMedia
import VideoToolbox
#if SWIFT_PACKAGE
import PeerCamCore
#endif

/// Collects the single output of a raw VideoToolbox encode. Used to build a
/// wire packet at a geometry the product encoder refuses to emit, so the
/// decoder's SPS gate can be exercised on genuinely foreign input.
private final class RawOutcome {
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

@main
struct CodecChecks {
    static var failures: [String] = []

    static func main() {
        do {
            try run()
        } catch {
            print("FAIL harness aborted: \(error)")
            exit(1)
        }
    }

    static func check(_ condition: Bool, _ label: String) {
        if condition {
            print("PASS \(label)")
        } else {
            failures.append(label)
            print("FAIL \(label)")
        }
    }

    static func run() throws {
        try sequenceCheck()
        try resetCheck()
        try malformedCheck()
        try letterboxCheck()
        try entropyCheck()
        try allResolutionsCheck()
        try midStreamResolutionChangeCheck()
        try stalePFrameAfterResetCheck()
        try unsupportedDimensionsCheck()
        print(failures.isEmpty ? "ALL CHECKS PASSED" : "\(failures.count) CHECK(S) FAILED")
        if !failures.isEmpty { exit(1) }
    }

    // MARK: - Fixtures

    /// Magenta 160x160 rectangle sweeping left-to-right over a gray ramp. The
    /// magenta marker keeps the detector unambiguous against the background,
    /// and the per-frame blue ramp guarantees distinct content every frame.
    static func makeFrame(_ index: Int, width: Int = 1280, height: Int = 720) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            attributes as CFDictionary, &pixelBuffer)
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
            throw CodecError.pixelBufferPoolFailed(status)
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw CodecError.pixelBufferPoolFailed(-2)
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let travel = max(1, width - 160)
        let rectX = width == 1280 ? (index * 16) % travel : width / 4
        let rectY = height / 2 - 80
        for y in 0..<height {
            let row = base.assumingMemoryBound(to: UInt8.self) + y * bytesPerRow
            for x in 0..<width {
                let offset = x * 4
                let inRect = x >= rectX && x < rectX + 160 && y >= rectY && y < rectY + 160
                let ramp = UInt8((x * 255) / max(1, width - 1))
                row[offset] = inRect ? 255 : ramp
                row[offset + 1] = inRect ? 0 : ramp
                row[offset + 2] = inRect ? 255 : UInt8((ramp / 2) &+ UInt8((index * 3) % 96))
                row[offset + 3] = 255
            }
        }
        return buffer
    }

    /// Mean x of magenta-marker pixels in a decoded frame; -1 when none found.
    static func rectangleMeanX(_ buffer: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return -1 }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        var sum = 0.0
        var count = 0
        for y in stride(from: 0, to: height, by: 4) {
            let row = base.assumingMemoryBound(to: UInt8.self) + y * bytesPerRow
            for x in stride(from: 0, to: width, by: 4) {
                let offset = x * 4
                if row[offset] > 190 && row[offset + 2] > 190 && row[offset + 1] < 70 {
                    sum += Double(x)
                    count += 1
                }
            }
        }
        return count > 0 ? sum / Double(count) : -1
    }

    /// Order-sensitive hash of a subsampled pixel grid; detects content changes.
    static func pixelHash(_ buffer: CVPixelBuffer) -> UInt64 {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return 0 }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        var hash: UInt64 = 0xcbf29ce484222325
        for y in stride(from: 0, to: height, by: 8) {
            let row = base.assumingMemoryBound(to: UInt8.self) + y * bytesPerRow
            for x in stride(from: 0, to: width, by: 8) {
                let offset = x * 4
                for channel in 0..<3 {
                    hash = (hash ^ UInt64(row[offset + channel])) &* 0x100000001b3
                }
            }
        }
        return hash
    }

    static func geometry(_ buffer: CVPixelBuffer) -> String {
        "\(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer)) "
            + "fmt=\(CVPixelBufferGetPixelFormatType(buffer))"
    }

    static func pixel(_ buffer: CVPixelBuffer, _ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return (0, 0, 0) }
        let row = base.assumingMemoryBound(to: UInt8.self)
            + y * CVPixelBufferGetBytesPerRow(buffer) + x * 4
        return (row[0], row[1], row[2])
    }

    static func percentile(_ values: [Double], _ fraction: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[Int((Double(sorted.count - 1) * fraction).rounded())]
    }

    static func mean(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count)
    }

    // MARK: - Checks

    static func sequenceCheck() throws {
        print("-- sequence: 70 moving 720p frames")
        let encoder = H264Encoder()
        let decoder = H264Decoder()
        let frameCount = 70
        var encodeTimes: [Double] = []
        var decodeTimes: [Double] = []
        var packetSizes: [Double] = []
        var meanXs: [Double] = []
        var hashes: [UInt64] = []
        var geometryFailures = 0
        var iosurfaceBackedCount = 0
        var idrCount = 0

        for index in 0..<frameCount {
            let source = try makeFrame(index)
            let start = DispatchTime.now().uptimeNanoseconds
            let packet = try encoder.encode(source)
            let afterEncode = DispatchTime.now().uptimeNanoseconds
            let decoded = try decoder.decode(packet)
            let afterDecode = DispatchTime.now().uptimeNanoseconds

            encodeTimes.append(Double(afterEncode - start) / 1_000_000)
            decodeTimes.append(Double(afterDecode - afterEncode) / 1_000_000)
            packetSizes.append(Double(packet.count))

            if CVPixelBufferGetWidth(decoded) != 1280
                || CVPixelBufferGetHeight(decoded) != 720
                || CVPixelBufferGetPixelFormatType(decoded) != kCVPixelFormatType_32BGRA {
                geometryFailures += 1
                if geometryFailures == 1 { print("   bad geometry at frame \(index): \(geometry(decoded))") }
            }
            if try Packet.parse(packet).isIDR { idrCount += 1 }
            if CVPixelBufferGetIOSurface(decoded) != nil { iosurfaceBackedCount += 1 }
            meanXs.append(rectangleMeanX(decoded))
            hashes.append(pixelHash(decoded))
        }

        check(geometryFailures == 0, "all \(frameCount) decoded frames are 1280x720 32BGRA")
        check(iosurfaceBackedCount == frameCount,
              "all \(frameCount) decoded frames are IOSurface-backed (\(iosurfaceBackedCount)/\(frameCount))")
        check(meanXs.allSatisfy { $0 >= 0 }, "marker present in every decoded frame")

        let distinctHashes = Set(hashes).count
        check(distinctHashes == frameCount,
              "every decoded frame has distinct pixel content (\(distinctHashes)/\(frameCount) unique)")
        let distinctPositions = Set(meanXs.map { Int($0 / 4) }).count
        check(distinctPositions >= frameCount - 6,
              "marker position changes across frames (\(distinctPositions)/\(frameCount) distinct)")

        let strictlyIncreasing = zip(meanXs, meanXs.dropFirst()).allSatisfy { $0 < $1 }
        check(strictlyIncreasing, "decode preserves encode order (rect mean-x strictly increasing)")

        var maxDelta = 0.0
        for (index, value) in meanXs.enumerated() {
            let travel = 1280 - 160
            let expectedCenter = Double((index * 16) % travel + 80)
            maxDelta = max(maxDelta, abs(value - expectedCenter))
        }
        check(maxDelta < 12,
              "decoded marker tracks source within 12px (max drift \(String(format: "%.2f", maxDelta)))")

        check(idrCount >= 2 && idrCount <= 4, "natural keyframe interval ~30 produced \(idrCount) IDR frames in \(frameCount)")

        // Every packet must be self-contained: same SPS/PPS in each one.
        let parameterSets = try firstAndLastParameterSets(frameCount)
        check(parameterSets.firstSPS == parameterSets.lastSPS,
              "SPS identical across all packets (\(parameterSets.firstSPS.count) bytes)")
        check(parameterSets.firstPPS == parameterSets.lastPPS,
              "PPS identical across all packets (\(parameterSets.firstPPS.count) bytes)")

        print(String(format: "   enc avg %.3f ms  p95 %.3f ms", mean(encodeTimes), percentile(encodeTimes, 0.95)))
        print(String(format: "   dec avg %.3f ms  p95 %.3f ms", mean(decodeTimes), percentile(decodeTimes, 0.95)))
        print(String(format: "   packet avg %.0f bytes (%.2f Mbps at 30fps)",
                     mean(packetSizes), mean(packetSizes) * 30 * 8 / 1_000_000))
    }

    static func firstAndLastParameterSets(_ frameCount: Int)
        throws -> (firstSPS: Data, firstPPS: Data, lastSPS: Data, lastPPS: Data) {
        let encoder = H264Encoder()
        var first: Packet?
        var last: Packet?
        for index in 0..<frameCount {
            let packet = try Packet.parse(try encoder.encode(try makeFrame(index)))
            if first == nil { first = packet }
            last = packet
        }
        guard let first, let last else { throw CodecError.noEncodedFrame("no packets") }
        return (first.sps, first.pps, last.sps, last.pps)
    }

    static func resetCheck() throws {
        print("-- reset: encoder reset emits IDR, decoder reset demands IDR")
        let encoder = H264Encoder()
        let decoder = H264Decoder()

        var lastPacket = Data()
        for index in 0..<20 {
            lastPacket = try encoder.encode(try makeFrame(index))
            _ = try decoder.decode(lastPacket)
        }
        let beforeReset = try Packet.parse(lastPacket).isIDR
        check(!beforeReset, "mid-stream frame before reset is a P-frame (no forced keyframe)")

        encoder.reset()
        let afterResetPacket = try encoder.encode(try makeFrame(20))
        check(try Packet.parse(afterResetPacket).isIDR, "first frame after encoder reset is IDR")

        decoder.reset()
        var rejectedNonIDR = false
        let pFrame = try encoder.encode(try makeFrame(21))
        check(!(try Packet.parse(pFrame).isIDR), "post-reset P-frame is not IDR")
        do {
            _ = try decoder.decode(pFrame)
        } catch CodecError.needsIDR {
            rejectedNonIDR = true
        }
        check(rejectedNonIDR, "decoder after reset rejects a non-IDR frame")

        let restart = try decoder.decode(afterResetPacket)
        check(rectangleMeanX(restart) >= 0, "decoder accepts IDR restart and yields readable content")
        let resumed = try decoder.decode(pFrame)
        check(rectangleMeanX(resumed) >= 0, "decode continues with in-order P-frames after restart")

        var stillRejected = false
        decoder.reset()
        do { _ = try decoder.decode(pFrame) } catch CodecError.needsIDR { stillRejected = true }
        check(stillRejected, "decoder reset is idempotent in requiring IDR")
    }

    static func malformedCheck() throws {
        print("-- malformed packets rejected before any VT work")
        let encoder = H264Encoder()
        let validPacket = try encoder.encode(try makeFrame(0))
        let valid = try Packet.parse(validPacket)

        func rejects(_ label: String, _ data: Data, _ expect: (CodecError) -> Bool) {
            do {
                _ = try Packet.parse(data)
                check(false, "rejects \(label) (accepted instead)")
            } catch let error as CodecError {
                check(expect(error), "rejects \(label) -> \(error)")
            } catch {
                check(false, "rejects \(label) (unexpected error \(error))")
            }
        }

        func isMalformed(_ error: CodecError) -> Bool {
            if case .malformedPacket = error { return true }
            return false
        }

        /// Builds a wire packet from explicit header lengths, independent of the
        /// payload sizes, so header/payload disagreements can be exercised.
        func wire(spsLength: Int, ppsLength: Int, sps: Data, pps: Data, avcc: Data) -> Data {
            var data = Data()
            data.append(contentsOf: [UInt8(spsLength >> 8), UInt8(spsLength & 0xFF)])
            data.append(contentsOf: [UInt8(ppsLength >> 8), UInt8(ppsLength & 0xFF)])
            data.append(sps)
            data.append(pps)
            data.append(avcc)
            return data
        }

        rejects("2-byte packet", Data([0x00, 0x01]), isMalformed)

        rejects("zero spsLength",
                wire(spsLength: 0, ppsLength: valid.pps.count,
                     sps: Data(), pps: valid.pps, avcc: valid.avcc),
                isMalformed)
        rejects("spsLength 4097",
                wire(spsLength: 4097, ppsLength: valid.pps.count,
                     sps: Data(), pps: valid.pps, avcc: valid.avcc),
                isMalformed)
        rejects("ppsLength 4097",
                wire(spsLength: valid.sps.count, ppsLength: 4097,
                     sps: valid.sps, pps: Data(), avcc: valid.avcc),
                isMalformed)
        rejects("truncated parameter sets", Data([0x00, 0x20, 0x00, 0x10]) + valid.sps.prefix(8), isMalformed)
        rejects("zero NAL length",
                wire(spsLength: valid.sps.count, ppsLength: valid.pps.count,
                     sps: valid.sps, pps: valid.pps, avcc: Data([0x00, 0x00, 0x00, 0x00])),
                isMalformed)
        rejects("NAL header type 0",
                wire(spsLength: valid.sps.count, ppsLength: valid.pps.count,
                     sps: valid.sps, pps: valid.pps, avcc: Data([0x00, 0x00, 0x00, 0x02, 0x00, 0x00])),
                isMalformed)
        rejects("NAL header type 31 (reserved)",
                wire(spsLength: valid.sps.count, ppsLength: valid.pps.count,
                     sps: valid.sps, pps: valid.pps, avcc: Data([0x00, 0x00, 0x00, 0x02, 0x1F, 0x00])),
                isMalformed)
        rejects("NAL length beyond buffer",
                wire(spsLength: valid.sps.count, ppsLength: valid.pps.count,
                     sps: valid.sps, pps: valid.pps, avcc: Data([0x00, 0x00, 0x00, 0x40, 0x65, 0x01])),
                isMalformed)
        rejects("declared NAL length overflows 32-bit",
                wire(spsLength: valid.sps.count, ppsLength: valid.pps.count,
                     sps: valid.sps, pps: valid.pps, avcc: Data([0xFF, 0xFF, 0xFF, 0xFF, 0x65, 0x01])),
                isMalformed)

        let oversizedPacket = Data(count: CodecConstants.maxPacketBytes + 1)
        rejects("packet above 2 MiB", oversizedPacket, isMalformed)

        rejects("SPS NAL header type 8 (it is a PPS)",
                wire(spsLength: 3, ppsLength: valid.pps.count,
                     sps: Data([0x68, 0x01, 0x02]), pps: valid.pps, avcc: valid.avcc),
                isMalformed)
        rejects("PPS NAL header type 7 (it is an SPS)",
                wire(spsLength: valid.sps.count, ppsLength: 3,
                     sps: valid.sps, pps: Data([0x67, 0x01, 0x02]), avcc: valid.avcc),
                isMalformed)
        rejects("empty access unit",
                wire(spsLength: valid.sps.count, ppsLength: valid.pps.count,
                     sps: valid.sps, pps: valid.pps, avcc: Data()),
                isMalformed)

        let packet = try Packet.parse(validPacket)
        check(packet.sps.count <= CodecConstants.maxParameterSetBytes
              && packet.pps.count <= CodecConstants.maxParameterSetBytes
              && validPacket.count <= CodecConstants.maxPacketBytes,
              "encoder output stays inside packet/parameter-set bounds (\(validPacket.count) bytes)")
    }

    static func letterboxCheck() throws {
        print("-- letterbox: 640x480 input normalizes to 1280x720 with black bars")
        let encoder = H264Encoder()
        let decoder = H264Decoder()
        let packet = try encoder.encode(try makeFrame(0, width: 640, height: 480))
        let decoded = try decoder.decode(packet)
        check(CVPixelBufferGetWidth(decoded) == 1280 && CVPixelBufferGetHeight(decoded) == 720,
              "non-720 source decodes as 1280x720 (got \(geometry(decoded)))")
        let leftBar = pixel(decoded, 8, 360)
        let rightBar = pixel(decoded, 1272, 360)
        let center = pixel(decoded, 640, 360)
        check(leftBar.0 < 24 && leftBar.1 < 24 && leftBar.2 < 24, "left letterbox bar is black \(leftBar)")
        check(rightBar.0 < 24 && rightBar.1 < 24 && rightBar.2 < 24, "right letterbox bar is black \(rightBar)")
        check(Int(center.0) + Int(center.1) + Int(center.2) > 90, "content is present in the centered image \(center)")
    }

    /// Full-frame pseudo-random noise is worst-case incompressible input; the
    /// encoder must still respect the packet cap and produce decodable frames.
    static func entropyCheck() throws {
        print("-- entropy: 20 frames of incompressible noise")
        let encoder = H264Encoder()
        let decoder = H264Decoder()
        var seed: UInt64 = 0x2545F4914F6CDD1D
        var sizes: [Double] = []
        var maxSize = 0
        var mismatch = 0

        func nextRandom() -> UInt8 {
            seed ^= seed << 13
            seed ^= seed >> 7
            seed ^= seed << 17
            return UInt8(truncatingIfNeeded: seed >> 24)
        }

        for _ in 0..<20 {
            var pixelBuffer: CVPixelBuffer?
            let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            let createStatus = CVPixelBufferCreate(
                kCFAllocatorDefault, 1280, 720, kCVPixelFormatType_32BGRA,
                attributes as CFDictionary, &pixelBuffer)
            guard createStatus == kCVReturnSuccess, let buffer = pixelBuffer else {
                throw CodecError.pixelBufferPoolFailed(createStatus)
            }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<720 {
                    let row = base.assumingMemoryBound(to: UInt8.self) + y * bytesPerRow
                    for x in 0..<(1280 * 4) {
                        row[x] = nextRandom()
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])

            let packet = try encoder.encode(buffer)
            maxSize = max(maxSize, packet.count)
            sizes.append(Double(packet.count))
            let decoded = try decoder.decode(packet)
            if CVPixelBufferGetWidth(decoded) != 1280 || CVPixelBufferGetHeight(decoded) != 720 {
                mismatch += 1
            }
        }

        check(maxSize <= CodecConstants.maxPacketBytes,
              "noise packets stay under 2 MiB cap (max \(maxSize) bytes)")
        check(mismatch == 0, "all noise frames decode at 1280x720")
        print(String(format: "   noise packet avg %.0f bytes, max %d bytes", mean(sizes), maxSize))
    }

    // MARK: - Resolution hardware checks

    /// Every advertised geometry must survive encode -> decode at its own size,
    /// with no rescale to 720p and a scaled bitrate budget. A geometry that
    /// silently produced 720p would look fine in the UI and wrong on the peer.
    static func allResolutionsCheck() throws {
        print("-- resolutions: encode/decode at all four advertised geometries")
        var geometryFailures: [String] = []
        var formatFailures: [String] = []
        var nonIOSurface: [String] = []
        var idrFailures: [String] = []
        var pixelCountMismatch: [String] = []

        for resolution in VideoResolution.allCases {
            let encoder = H264Encoder()
            let decoder = H264Decoder()
            let source = try makeFrame(0, width: resolution.width, height: resolution.height)
            for index in 0..<4 {
                let packet = try encoder.encode(source, resolution: resolution)
                if index == 0, try Packet.parse(packet).isIDR == false {
                    idrFailures.append("\(resolution.label) first frame was not IDR")
                }
                let decoded = try decoder.decode(packet)
                if CVPixelBufferGetWidth(decoded) != resolution.width
                    || CVPixelBufferGetHeight(decoded) != resolution.height {
                    geometryFailures.append("\(resolution.label) -> \(geometry(decoded))")
                }
                if CVPixelBufferGetPixelFormatType(decoded) != kCVPixelFormatType_32BGRA {
                    formatFailures.append("\(resolution.label) -> \(CVPixelBufferGetPixelFormatType(decoded))")
                }
                if CVPixelBufferGetIOSurface(decoded) == nil {
                    nonIOSurface.append(resolution.label)
                }
            }
        }

        // The shared geometry table is the contract; a mismatch here means the
        // codec was built against a different resolution set than the extension.
        for resolution in VideoResolution.allCases {
            guard let round = VideoResolution(width: resolution.width, height: resolution.height) else {
                pixelCountMismatch.append("\(resolution.label) not recoverable from its own dimensions")
                continue
            }
            if round != resolution {
                pixelCountMismatch.append("\(resolution.label) round-trips as \(round.label)")
            }
        }

        check(geometryFailures.isEmpty, "all four geometries decode at their own size \(geometryFailures)")
        check(formatFailures.isEmpty, "all four geometries decode as 32BGRA \(formatFailures)")
        check(nonIOSurface.isEmpty, "all four geometries decode IOSurface-backed \(nonIOSurface)")
        check(idrFailures.isEmpty, "each fresh geometry starts with an IDR \(idrFailures)")
        check(pixelCountMismatch.isEmpty, "dimension table is self-consistent \(pixelCountMismatch)")

        // Bitrate scales with pixel count off the 720p reference and never drops
        // below it, so 1080p is not encoded with a 720p budget.
        check(CodecConstants.averageBitRate(for: .hd720) == CodecConstants.averageBitRate,
              "720p keeps the 2.5 Mbps reference budget")
        check(CodecConstants.averageBitRate(for: .hd1080) > CodecConstants.averageBitRate(for: .hd720),
              "1080p budget exceeds 720p")
        check(CodecConstants.averageBitRate(for: .vga) >= CodecConstants.averageBitRate,
              "sub-reference geometries are floored at the reference budget")
        check(CodecConstants.peakBitRateBytesPerSecond(for: .hd1080)
                > CodecConstants.peakBitRateBytesPerSecond(for: .hd720),
              "1080p data-rate ceiling scales with 720p")

        print("   720p \(CodecConstants.averageBitRate(for: .hd720)) bps"
              + " / 1080p \(CodecConstants.averageBitRate(for: .hd1080)) bps")
    }

    /// Switching target geometry mid-stream must invalidate the old session and
    /// resume with an IDR at the new size; a decoder that silently kept the old
    /// session would error out or emit mis-sized frames.
    static func midStreamResolutionChangeCheck() throws {
        print("-- transition: mid-stream 640x480 -> 1920x1080 requires and accepts IDR")
        let encoder = H264Encoder()
        let decoder = H264Decoder()

        var lastVGA = Data()
        for index in 0..<6 {
            lastVGA = try encoder.encode(
                try makeFrame(index, width: VideoResolution.vga.width, height: VideoResolution.vga.height),
                resolution: .vga
            )
            _ = try decoder.decode(lastVGA)
        }
        check(try Packet.parse(lastVGA).isIDR == false, "pre-change VGA frame is a P-frame")

        let switched = try encoder.encode(
            try makeFrame(6, width: VideoResolution.hd1080.width, height: VideoResolution.hd1080.height),
            resolution: .hd1080
        )
        check(try Packet.parse(switched).isIDR, "first frame at the new geometry is forced to IDR")
        let decoded = try decoder.decode(switched)
        check(CVPixelBufferGetWidth(decoded) == 1920 && CVPixelBufferGetHeight(decoded) == 1080,
              "decoder follows the geometry change to 1920x1080 (got \(geometry(decoded)))")
        check(rectangleMeanX(decoded) >= 0, "switched frame yields readable content")

        // A stale P-frame from the *previous* geometry arriving after the
        // decoder has moved to the new one is a format change carrying a
        // non-IDR; applying it would reference frames that no longer exist.
        // `lastVGA` is the pre-change VGA P-frame captured above.
        let staleVGAP = lastVGA
        var staleRejected = false
        do {
            _ = try decoder.decode(staleVGAP)
        } catch CodecError.needsIDR {
            staleRejected = true
        } catch CodecError.dimensionMismatch {
            staleRejected = true
        }
        check(staleRejected, "stale VGA P-frame after the 1080p switch is refused, not applied")
    }

    /// A P-frame encoded before a reset references frames the decoder no longer
    /// holds. Feeding it to a reset decoder must be refused, and the following
    /// IDR must restore decoding.
    static func stalePFrameAfterResetCheck() throws {
        print("-- stale: P-frame from before a reset is rejected, IDR restores")
        let encoder = H264Encoder()
        let decoder = H264Decoder()

        var staleP = Data()
        var idrBeforeReset = Data()
        for index in 0..<12 {
            let packet = try encoder.encode(try makeFrame(index))
            if try Packet.parse(packet).isIDR { idrBeforeReset = packet }
            _ = try decoder.decode(packet)
            staleP = packet
        }
        check(try Packet.parse(staleP).isIDR == false, "captured pre-reset frame is a P-frame")
        check(idrBeforeReset.isEmpty == false, "captured a pre-reset IDR to restart from")

        decoder.reset()
        var rejected = false
        do {
            _ = try decoder.decode(staleP)
        } catch CodecError.needsIDR {
            rejected = true
        }
        check(rejected, "reset decoder rejects the stale pre-reset P-frame")

        let restart = try decoder.decode(idrBeforeReset)
        check(rectangleMeanX(restart) >= 0, "in-order IDR after the rejection still decodes")
        let resumed = try decoder.decode(staleP)
        check(rectangleMeanX(resumed) >= 0, "the previously rejected P-frame decodes once its IDR is seen")
    }

    /// An SPS naming a geometry outside the four advertised ones must be refused
    /// before any VideoToolbox session is built, and must not disturb the
    /// decoder state used by valid streams.
    static func unsupportedDimensionsCheck() throws {
        print("-- unsupported: SPS geometry outside the advertised four is rejected")
        let decoder = H264Decoder()

        // Warm the decoder with a valid stream, so the rejection can be shown
        // to leave a working session intact.
        let encoder = H264Encoder()
        var idr = Data()
        for index in 0..<3 {
            let packet = try encoder.encode(try makeFrame(index))
            if try Packet.parse(packet).isIDR { idr = packet }
            _ = try decoder.decode(packet)
        }
        let beforeGeometry = geometry(try decoder.decode(idr))

        for (width, height) in [(800, 600), (1920, 800), (640, 360)] {
            let packet = try rawPacket(width: width, height: height)
            var rejected = false
            do {
                _ = try decoder.decode(packet)
            } catch CodecError.dimensionMismatch {
                rejected = true
            }
            check(rejected, "\(width)x\(height) SPS rejected as dimensionMismatch")
        }

        check(VideoResolution(width: 800, height: 600) == nil
                && VideoResolution(width: 1920, height: 800) == nil
                && VideoResolution(width: 640, height: 360) == nil,
              "the rejected geometries are genuinely outside the shared table")

        let afterGeometry = geometry(try decoder.decode(idr))
        check(afterGeometry == beforeGeometry,
              "rejections leave the live session usable (\(beforeGeometry) -> \(afterGeometry))")
    }

    /// Builds a wire packet at an arbitrary geometry using a plain (non
    /// hardware-pinned) VideoToolbox session, because the product encoder only
    /// emits the four advertised sizes. Used purely as decoder input.
    static func rawPacket(width: Int, height: Int) throws -> Data {
        var session: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard createStatus == noErr, let session else {
            throw CodecError.hardwareEncoderUnavailable("fixture session create status \(createStatus)")
        }
        defer { VTCompressionSessionInvalidate(session) }
        _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)

        let outcome = RawOutcome()
        var flags = VTEncodeInfoFlags()
        let encodeStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: try makeFrame(0, width: width, height: height),
            presentationTimeStamp: .zero,
            duration: CMTime(value: 1, timescale: CodecConstants.fps),
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
            infoFlagsOut: &flags
        ) { status, _, sampleBuffer in
            outcome.set(status, sampleBuffer)
            outcome.semaphore.signal()
        }
        guard encodeStatus == noErr else { throw CodecError.encodeFailed(encodeStatus) }
        guard outcome.semaphore.wait(timeout: .now() + CodecConstants.stallTimeoutSeconds) != .timedOut else {
            throw CodecError.noEncodedFrame("fixture encode timed out at \(width)x\(height)")
        }
        let (callbackStatus, sampleBuffer) = outcome.get()
        guard callbackStatus == noErr, let sampleBuffer else {
            throw CodecError.noEncodedFrame("fixture encode status \(callbackStatus) at \(width)x\(height)")
        }
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            throw CodecError.noEncodedFrame("fixture sample buffer incomplete")
        }

        func parameterSet(_ index: Int) throws -> Data {
            var pointer: UnsafePointer<UInt8>?
            var size: size_t = 0
            let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
            guard status == noErr, let pointer, size > 0 else {
                throw CodecError.noEncodedFrame("fixture parameter set \(index) status \(status)")
            }
            return Data(bytes: pointer, count: size)
        }

        var totalLength = 0
        var lengthAtOffset = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let pointerStatus = CMBlockBufferGetDataPointer(
            blockBuffer, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength, dataPointerOut: &dataPointer)
        guard pointerStatus == noErr, totalLength > 0, let dataPointer else {
            throw CodecError.noEncodedFrame("fixture data pointer status \(pointerStatus)")
        }
        let accessUnit = Data(bytes: dataPointer, count: totalLength)
        let sps = try parameterSet(0)
        let pps = try parameterSet(1)

        var packet = Data()
        var spsLength = UInt16(sps.count).bigEndian
        var ppsLength = UInt16(pps.count).bigEndian
        withUnsafeBytes(of: &spsLength) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &ppsLength) { packet.append(contentsOf: $0) }
        packet.append(sps)
        packet.append(pps)
        packet.append(accessUnit)
        return packet
    }
}
#endif
