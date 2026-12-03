import XCTest
@testable import PeerCamCore

final class CameraConfigurationTests: XCTestCase {
    func testControlPayloadRejectsUnknownResolutionAndOversizeBeforeDecode() throws {
        XCTAssertThrowsError(try CameraConfiguration.decode("{\"name\":\"iMac\",\"resolution\":\"8k\"}"))
        XCTAssertThrowsError(try CameraConfiguration.decode(String(repeating: " ", count: 4097)))
        XCTAssertThrowsError(try CameraConfiguration.decode("{\"name\":[],\"resolution\":\"hd720\"}"))
    }
    func testPeerNameRemovesControlCharactersAndBoundsUnicode() throws {
        let name = "\n\u{0}" + String(repeating: "🎥", count: 101) + "\t"
        let roundtrip = try CameraConfiguration.decode(CameraConfiguration(name: name, resolution: .xga).encoded())
        XCTAssertEqual(roundtrip.name, String(repeating: "🎥", count: 100))
        XCTAssertEqual(try CameraConfiguration.decode("{\"name\":\"\\n\\t\",\"resolution\":\"vga\"}").name, "Remote Camera")
    }
}
