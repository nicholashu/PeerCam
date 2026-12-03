import Foundation
import CryptoKit

/// Bounded, nonsecret camera settings sent over CMIO. No pairing material belongs here.
public struct CameraConfiguration: Codable, Equatable {
    public let name: String
    public let resolution: VideoResolution
    public static let fallback = CameraConfiguration(name: "PeerCam", resolution: .hd720)
    public init(name: String, resolution: VideoResolution) {
        let clean = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let text = String(String.UnicodeScalarView(clean)).trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = text.isEmpty ? "Remote Camera" : String(text.prefix(100))
        self.resolution = resolution
    }
    /// AVFoundation caches immutable names/formats by legacy UID. Include both
    /// so a replacement is recognized as a new camera configuration by clients.
    public var deviceUID: String {
        let digest = SHA256.hash(data: Data(name.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "PeerCam.\(resolution.rawValue).\(digest)"
    }
    public static func isPeerCamDevice(_ uid: String) -> Bool { uid == "PeerCam" || uid.hasPrefix("PeerCam.") }
    /// CMIO's public property bridge crosses the camera daemon's role account.
    public static let usagePropertySelector: UInt32 = 0x70757365 // puse
    public static let usagePropertyName = "4cc_puse_glob_0000"
    public static let propertySelector: UInt32 = 0x70636667 // pcfg
    public static let propertyName = "4cc_pcfg_glob_0000"
    public func encoded() throws -> String { String(decoding: try JSONEncoder().encode(self), as: UTF8.self) }
    public static func decode(_ text: String) throws -> CameraConfiguration {
        guard text.utf8.count <= 4096 else { throw CocoaError(.coderInvalidValue) }
        let value = try JSONDecoder().decode(Self.self, from: Data(text.utf8))
        return Self(name: value.name, resolution: value.resolution)
    }
}
