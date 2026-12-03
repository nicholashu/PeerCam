//
//  FrameDecoderChecks.swift
//  PeerCam
//
//  Offline, dependency-free checks for FrameDecoder. The file is inert when
//  built into the app; compile it standalone to re-run the checks:
//
//    DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swiftc \
//      -swift-version 5 -target arm64-apple-macos14.0 -parse-as-library \
//      -DPEERCAM_DECODER_CHECKS FrameDecoder.swift FrameDecoderChecks.swift \
//      -o /tmp/frame-decoder-checks && /tmp/frame-decoder-checks
//

import Foundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

enum FrameDecoderChecks {

    /// Runs every check and returns true when all of them pass.
    @discardableResult
    static func run(report: (String) -> Void = { print($0) }) -> Bool {
        var failures: [String] = []
        var total = 0

        func expect(_ label: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
            total += 1
            if condition {
                report("PASS  \(label)")
            } else {
                let extra = detail()
                failures.append(label)
                report("FAIL  \(label)\(extra.isEmpty ? "" : "  [\(extra)]")")
            }
        }

        func expectThrow(_ label: String, _ data: Data, matching: (FrameDecoderError) -> Bool) {
            do {
                _ = try FrameDecoder.decode(data)
                expect(label, false, "decode succeeded but should have thrown")
            } catch let error as FrameDecoderError {
                expect(label, matching(error), "got \(error)")
            } catch {
                expect(label, false, "unexpected error \(error)")
            }
        }

        // 1. Empty payload fails before any decoding work.
        expectThrow("empty payload rejected", Data()) { $0 == .emptyPayload }

        // 2. Payloads over the 2 MiB ceiling are rejected without decoding.
        expectThrow(
            "payload over 2 MiB rejected",
            Data(count: FrameDecoder.maxBytes + 1)
        ) { $0 == .payloadTooLarge(bytes: FrameDecoder.maxBytes + 1) }

        // 3. Exactly at the ceiling must not be rejected for size (boundary).
        expectThrow(
            "payload exactly 2 MiB is not size-rejected",
            Data(count: FrameDecoder.maxBytes)
        ) { $0 != .payloadTooLarge(bytes: FrameDecoder.maxBytes) }

        // 4. Arbitrary bytes are not an image at all.
        expectThrow("garbage payload rejected", Self.bytes(4096)) {
            $0 == .notAnImage || $0 == .invalidImageSource
        }

        // 5. A structurally valid PNG is a real image but not a JPEG.
        if let png = Self.encode(width: 64, height: 64, type: .png) {
            expectThrow("valid PNG rejected as non-JPEG", png) {
                if case .unsupportedType = $0 { return true }
                return false
            }
            do {
                _ = try FrameDecoder.decode(png)
            } catch let error as FrameDecoderError {
                expect(
                    "non-JPEG error reports a usable message",
                    (error.errorDescription ?? "").contains("not JPEG"),
                    error.errorDescription ?? "nil"
                )
            } catch {
                expect("non-JPEG error reports a usable message", false, "\(error)")
            }
        } else {
            expect("PNG fixture encoded", false, "could not build PNG")
        }

        // 6. A partially truncated JPEG. ImageIO reports `.statusComplete` and
        //    decodes as many scanlines as arrived, so losing the tail is not an
        //    error path. The invariant that must hold is that a truncated
        //    stream still cannot escape the fixed output geometry or trap.
        if let jpeg = Self.encode(width: 320, height: 240, type: .jpeg, colour: (1, 0, 0)) {
            let partial = Data(jpeg.prefix(jpeg.count * 6 / 10))
            expect("partial JPEG fixture is non-empty", partial.count > 0)
            do {
                let buffer = try FrameDecoder.decode(partial).pixelBuffer
                expect(
                    "partial JPEG still yields 1280x720 32BGRA",
                    CVPixelBufferGetWidth(buffer) == 1280
                        && CVPixelBufferGetHeight(buffer) == 720
                        && CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA
                )
            } catch let error as FrameDecoderError {
                expect("partial JPEG handled without trapping", true, "\(error)")
            } catch {
                expect("partial JPEG handled without trapping", false, "\(error)")
            }

            // 7. Severely truncated input loses its dimensions entirely and must
            //    fail as a typed error instead of producing a buffer.
            let severe = Data(jpeg.prefix(max(4, jpeg.count / 5)))
            expectThrow("severely truncated JPEG rejected", severe) {
                $0 == .invalidDimensions(width: 0, height: 0) || $0 == .decodeFailed
            }

            // 8. The header alone must never authorise a decode.
            expectThrow("JPEG header without body rejected", Data(jpeg.prefix(4))) {
                $0 == .notAnImage || $0 == .invalidImageSource || $0 == .decodeFailed
            }
        } else {
            expect("JPEG fixture encoded", false, "could not build JPEG")
        }

        // 9. An oversized header is refused on declared dimensions alone.
        if let oversized = Self.encode(width: 2560, height: 1440, type: .jpeg) {
            expectThrow("oversized declared dimensions rejected", oversized) {
                $0 == .exceedsMaximumDimensions(width: 2560, height: 1440)
            }
        } else {
            expect("oversized fixture encoded", false, "could not build 2560x1440 JPEG")
        }

        // 10. One pixel past either axis fails; the exact maximum passes.
        if let overWide = Self.encode(width: 1281, height: 720, type: .jpeg) {
            expectThrow("1281x720 rejected", overWide) {
                $0 == .exceedsMaximumDimensions(width: 1281, height: 720)
            }
        }
        if let overTall = Self.encode(width: 1280, height: 721, type: .jpeg) {
            expectThrow("1280x721 rejected", overTall) {
                $0 == .exceedsMaximumDimensions(width: 1280, height: 721)
            }
        }

        // 11. The maximum allowed size decodes to the fixed output geometry.
        if let exact = Self.encode(width: 1280, height: 720, type: .jpeg, colour: (1, 0, 0)) {
            do {
                let result = try FrameDecoder.decode(exact)
                let buffer = result.pixelBuffer
                expect(
                    "1280x720 produces a 1280x720 buffer",
                    CVPixelBufferGetWidth(buffer) == 1280 && CVPixelBufferGetHeight(buffer) == 720,
                    "\(CVPixelBufferGetWidth(buffer))x\(CVPixelBufferGetHeight(buffer))"
                )
                expect(
                    "buffer pixel format is 32BGRA",
                    CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
                    "\(CVPixelBufferGetPixelFormatType(buffer))"
                )
                expect(
                    "decoded CGImage keeps source dimensions",
                    result.image.width == 1280 && result.image.height == 720,
                    "\(result.image.width)x\(result.image.height)"
                )
                expect(
                    "no letterbox at the exact maximum",
                    Self.isRed(Self.pixel(buffer, 640, 360))
                        && Self.isRed(Self.pixel(buffer, 1, 1))
                        && Self.isRed(Self.pixel(buffer, 1278, 718))
                )
            } catch {
                expect("1280x720 decodes", false, "\(error)")
            }
        }

        // 12. A wide frame letterboxes into black bands above and below.
        if let wide = Self.encode(width: 200, height: 100, type: .jpeg, colour: (1, 0, 0)) {
            do {
                let buffer = try FrameDecoder.decode(wide).pixelBuffer
                expect("wide frame: top band is black", Self.isBlack(Self.pixel(buffer, 640, 4)))
                expect("wide frame: bottom band is black", Self.isBlack(Self.pixel(buffer, 640, 715)))
                expect("wide frame: centre row is image", Self.isRed(Self.pixel(buffer, 640, 360)))
                expect("wide frame: image spans full width", Self.isRed(Self.pixel(buffer, 1, 360)))
            } catch {
                expect("wide frame decodes", false, "\(error)")
            }
        }

        // 13. A portrait frame letterboxes into black bands left and right.
        if let portrait = Self.encode(width: 100, height: 200, type: .jpeg, colour: (1, 0, 0)) {
            do {
                let buffer = try FrameDecoder.decode(portrait).pixelBuffer
                expect("portrait frame: left band is black", Self.isBlack(Self.pixel(buffer, 4, 360)))
                expect("portrait frame: right band is black", Self.isBlack(Self.pixel(buffer, 1275, 360)))
                expect("portrait frame: image spans full height", Self.isRed(Self.pixel(buffer, 640, 1)))
                expect("portrait frame: centre is image", Self.isRed(Self.pixel(buffer, 640, 360)))
            } catch {
                expect("portrait frame decodes", false, "\(error)")
            }
        }

        // 14. Error text must survive erasure to `Error`, not just the concrete type.
        let erased: Error = FrameDecoderError.emptyPayload
        expect(
            "localizedDescription is not the generic fallback",
            erased.localizedDescription == FrameDecoderError.emptyPayload.description,
            erased.localizedDescription
        )

        report("")
        report("\(total - failures.count)/\(total) checks passed")
        for failure in failures {
            report("failing: \(failure)")
        }
        return failures.isEmpty
    }

    // MARK: - Fixtures

    private static func bytes(_ count: Int) -> Data {
        Data(repeating: 0x41, count: count)
    }

    private static func encode(
        width: Int,
        height: Int,
        type: UTType,
        colour: (CGFloat, CGFloat, CGFloat) = (1, 0, 0)
    ) -> Data? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: colour.0, green: colour.1, blue: colour.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { return nil }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            type.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // MARK: - Pixel inspection

    private static func pixel(_ buffer: CVPixelBuffer, _ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return (255, 255, 255) }
        let row = base.assumingMemoryBound(to: UInt8.self)
            .advanced(by: y * CVPixelBufferGetBytesPerRow(buffer) + x * 4)
        return (row[2], row[1], row[0])
    }

    private static func isBlack(_ p: (r: UInt8, g: UInt8, b: UInt8)) -> Bool {
        p.r < 12 && p.g < 12 && p.b < 12
    }

    private static func isRed(_ p: (r: UInt8, g: UInt8, b: UInt8)) -> Bool {
        p.r > 180 && p.g < 70 && p.b < 70
    }
}

#if PEERCAM_DECODER_CHECKS
@main
struct FrameDecoderChecksMain {
    static func main() {
        exit(FrameDecoderChecks.run() ? 0 : 1)
    }
}
#endif
