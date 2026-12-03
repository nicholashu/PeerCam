//
//  FrameDecoder.swift
//  PeerCam
//
//  Decodes a JPEG frame received from a peer into a CGImage and a 32BGRA
//  CVPixelBuffer letterboxed to 1280x720.
//

import Foundation
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers

enum FrameDecoderError: Error, CustomStringConvertible, LocalizedError, Equatable {
    case emptyPayload
    case payloadTooLarge(bytes: Int)
    case notAnImage
    case invalidImageSource
    case unsupportedType(String?)
    case missingDimensions
    case invalidDimensions(width: Int, height: Int)
    case exceedsMaximumDimensions(width: Int, height: Int)
    case decodeFailed
    case pixelBufferCreationFailed(status: CVReturn)
    case contextCreationFailed

    var description: String {
        switch self {
        case .emptyPayload:
            return "Frame payload is empty."
        case .payloadTooLarge(let bytes):
            return "Frame payload is \(bytes) bytes, which exceeds the 2 MiB limit."
        case .notAnImage:
            return "Frame payload is not a decodable image."
        case .invalidImageSource:
            return "Frame payload is not a valid JPEG."
        case .unsupportedType(let type):
            return "Frame payload is \(type ?? "an unknown type"), not JPEG."
        case .missingDimensions:
            return "Frame payload does not declare pixel dimensions."
        case .invalidDimensions(let width, let height):
            return "Frame declares non-positive dimensions (\(width)x\(height))."
        case .exceedsMaximumDimensions(let width, let height):
            return "Frame is \(width)x\(height), which exceeds the 1280x720 limit."
        case .decodeFailed:
            return "Frame JPEG could not be decoded to a complete image."
        case .pixelBufferCreationFailed(let status):
            return "Could not allocate a 1280x720 pixel buffer (CVReturn \(status))."
        case .contextCreationFailed:
            return "Could not create a 1280x720 32BGRA drawing context."
        }
    }

    /// `Error` erases `localizedDescription` to a generic message, so expose
    /// the real text through `LocalizedError` as well.
    var errorDescription: String? { description }
}

enum FrameDecoder {

    static let maxWidth = 1280
    static let maxHeight = 720
    static let maxBytes = 2 * 1024 * 1024
    private static let jpegTypeIdentifier = UTType.jpeg.identifier as CFString

    /// Decodes `data` as a JPEG, validates its declared dimensions before the
    /// expensive full decode, then draws it aspect-fit on black into a fixed
    /// 1280x720 32BGRA `CVPixelBuffer`.
    static func decode(_ data: Data) throws -> (image: CGImage, pixelBuffer: CVPixelBuffer) {
        guard data.isEmpty == false else { throw FrameDecoderError.emptyPayload }
        guard data.count <= maxBytes else {
            throw FrameDecoderError.payloadTooLarge(bytes: data.count)
        }

        let source = CGImageSourceCreateWithData(data as CFData, nil)
        guard let source else { throw FrameDecoderError.invalidImageSource }
        guard CGImageSourceGetCount(source) > 0 else { throw FrameDecoderError.notAnImage }

        // The contract is JPEG only: a structurally valid PNG must be rejected
        // here rather than silently decoded.
        let type = CGImageSourceGetType(source)
        guard let type, CFStringCompare(type, jpegTypeIdentifier, []) == .compareEqualTo else {
            throw FrameDecoderError.unsupportedType(type as String?)
        }
        guard CGImageSourceGetStatus(source) == .statusComplete else {
            throw FrameDecoderError.decodeFailed
        }

        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            throw FrameDecoderError.missingDimensions
        }
        let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard width > 0, height > 0 else {
            throw FrameDecoderError.invalidDimensions(width: width, height: height)
        }
        guard width <= maxWidth, height <= maxHeight else {
            throw FrameDecoderError.exceedsMaximumDimensions(width: width, height: height)
        }
        guard CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw FrameDecoderError.decodeFailed
        }

        // Dimensions are trustworthy at this point, so the full decode is safe.
        guard let image = CGImageSourceCreateImageAtIndex(
            source,
            0,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else {
            throw FrameDecoderError.decodeFailed
        }
        // Defense in depth: the header can lie, so re-check the materialised image.
        guard image.width > 0, image.height > 0 else {
            throw FrameDecoderError.invalidDimensions(width: image.width, height: image.height)
        }
        guard image.width <= maxWidth, image.height <= maxHeight else {
            throw FrameDecoderError.exceedsMaximumDimensions(width: image.width, height: image.height)
        }

        let pixelBuffer = try makePixelBuffer()
        try draw(image, into: pixelBuffer)
        return (image, pixelBuffer)
    }

    // MARK: - Pixel buffer

    private static func makePixelBuffer() throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            maxWidth,
            maxHeight,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else {
            throw FrameDecoderError.pixelBufferCreationFailed(status: status)
        }
        return buffer
    }

    private static func draw(_ image: CGImage, into pixelBuffer: CVPixelBuffer) throws {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw FrameDecoderError.contextCreationFailed
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let context = CGContext(
            data: baseAddress,
            width: maxWidth,
            height: maxHeight,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ) else {
            throw FrameDecoderError.contextCreationFailed
        }

        let bounds = CGRect(x: 0, y: 0, width: maxWidth, height: maxHeight)
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(bounds)

        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        let scale = min(CGFloat(maxWidth) / imageWidth, CGFloat(maxHeight) / imageHeight)
        let drawWidth = imageWidth * scale
        let drawHeight = imageHeight * scale
        let target = CGRect(
            x: (CGFloat(maxWidth) - drawWidth) / 2,
            y: (CGFloat(maxHeight) - drawHeight) / 2,
            width: drawWidth,
            height: drawHeight
        )
        context.interpolationQuality = .high
        context.draw(image, in: target)
    }
}
