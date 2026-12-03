import Foundation

/// Supported output formats, in stable order shared with the camera extension.
public enum VideoResolution: String, CaseIterable, Codable, Identifiable {
    case vga, xga, hd720, hd1080
    public var id: String { rawValue }
    public var width: Int { switch self { case .vga: 640; case .xga: 1024; case .hd720: 1280; case .hd1080: 1920 } }
    public var height: Int { switch self { case .vga: 480; case .xga: 768; case .hd720: 720; case .hd1080: 1080 } }
    public var label: String { "\(width) × \(height)" }
    public var formatIndex: Int { Self.allCases.firstIndex(of: self)! }
    public init?(width: Int, height: Int) {
        guard let value = Self.allCases.first(where: { $0.width == width && $0.height == height }) else { return nil }
        self = value
    }
}
