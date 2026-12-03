import XCTest
@testable import PeerCamCore

final class WireProtocolTests: XCTestCase {
    func testLengthBoundariesAndEndianEncoding() throws {
        for value in [1, 255, 256, 65_535, 65_536, WireProtocol.maximumFrameSize] {
            XCTAssertEqual(try WireProtocol.frameLength(header: WireProtocol.header(length: value)), value)
        }
        XCTAssertEqual(Array(try WireProtocol.header(length: 65_536).suffix(4)), [0, 1, 0, 0])
        for value in [Int.min, -1, 0, WireProtocol.maximumFrameSize + 1, Int.max] {
            XCTAssertThrowsError(try WireProtocol.header(length: value))
        }
    }
    func testMalformedAndOversizedHeadersRejectedBeforeAllocation() {
        let magic = WireProtocol.magic
        for bytes: [UInt8] in [[], Array(magic.prefix(3)), [0x50, 0x43, 0x41, 1, 0, 0, 0, 1],
                              magic + [0, 0, 0, 0], magic + [255, 255, 255, 255],
                              magic + [0, 32, 0, 1], magic + [0, 0, 0, 1, 0]] {
            XCTAssertThrowsError(try WireProtocol.frameLength(header: Data(bytes)))
        }
    }
    func testPairingKeyNormalizesPasteFormattingButRejectsLookalikes() throws {
        XCTAssertEqual(try WireProtocol.keyBytes("0011-2233-4455-6677-8899-aabb-ccdd-eeff\n"), Data(stride(from: 0, through: 255, by: 17).map(UInt8.init)))
        for key in ["", "123456", String(repeating: "0", count: 31), String(repeating: "0", count: 33),
                    String(repeating: "Ｇ", count: 32), "00112233445566778899AABBCCDDEEGG"] {
            XCTAssertThrowsError(try WireProtocol.keyBytes(key))
        }
    }
}
