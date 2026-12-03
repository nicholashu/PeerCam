import Foundation
import Security

public enum PeerCamError: LocalizedError {
    case invalidHeader, invalidLength, invalidKey, randomFailure, directUnavailable
    public var errorDescription: String? {
        switch self {
        case .directUnavailable: return "Direct Wi-Fi is not available yet. Keep both Macs nearby with Wi-Fi on, or turn off Direct Wi-Fi to use your network."
        case .invalidHeader: return "The other device is using an incompatible PeerCam protocol."
        case .invalidLength: return "The camera frame exceeds the permitted size."
        case .invalidKey: return "Enter the 32-character pairing key shown on the sending Mac."
        case .randomFailure: return "macOS could not create a secure pairing key."
        }
    }
}

public enum WireProtocol {
    public static let serviceType = "_peercam3._tcp"
    public static let maximumFrameSize = 2 * 1024 * 1024
    public static let headerSize = 8
    // Version 2 carries H.264 access units. Each frame requires one acknowledgement.
    public static let magic: [UInt8] = [0x50, 0x43, 0x41, 0x03]
    public static let acknowledgement = Data([0x06])
    public static let demandOn = Data([0x10])
    public static let demandOff = Data([0x11])
    public static let heartbeat = Data(magic + [0, 0, 0, 0])

    public static func header(length: Int) throws -> Data {
        guard (1...maximumFrameSize).contains(length) else { throw PeerCamError.invalidLength }
        let n = UInt32(length)
        return Data(magic + [UInt8(n >> 24), UInt8((n >> 16) & 255), UInt8((n >> 8) & 255), UInt8(n & 255)])
    }

    public static func frameLength(header: Data) throws -> Int {
        let bytes = [UInt8](header)
        guard bytes.count == headerSize, Array(bytes.prefix(4)) == magic else { throw PeerCamError.invalidHeader }
        let n = bytes[4...7].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard n > 0, n <= maximumFrameSize else { throw PeerCamError.invalidLength }
        return Int(n)
    }

    public static func generateKey() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw PeerCamError.randomFailure
        }
        return bytes.map { String(format: "%02X", $0) }.joined()
    }

    public static func keyBytes(_ text: String) throws -> Data {
        let clean = text.filter { $0 != "-" && !$0.isWhitespace }
        guard clean.utf8.count == 32, clean.unicodeScalars.allSatisfy({
            (48...57).contains($0.value) || (65...70).contains($0.value) || (97...102).contains($0.value)
        }) else { throw PeerCamError.invalidKey }
        let chars = Array(clean)
        return Data(stride(from: 0, to: 32, by: 2).map { UInt8(String(chars[$0...($0 + 1)]), radix: 16)! })
    }
}
