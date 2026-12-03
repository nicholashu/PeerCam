import XCTest
@testable import PeerCamCore

final class FramePacerTests: XCTestCase {
    func testCameraJitterDoesNotHalveThirtyFPS() {
        var pacer = FramePacer()
        let accepted = (0..<120).filter { index in
            let jitter = index % 2 == 0 ? 0.001 : -0.001
            return pacer.shouldEmit(at: Double(index) / 30 + jitter)
        }
        XCTAssertEqual(accepted.count, 120, "Normal sub-frame camera jitter must not discard alternate frames")
    }
    func testFasterCaptureIsLimitedWithoutCatchingUpAfterAStall() {
        var pacer = FramePacer()
        XCTAssertEqual((0..<120).filter { pacer.shouldEmit(at: Double($0) / 60) }.count, 60)
        XCTAssertTrue(pacer.shouldEmit(at: 10))
        XCTAssertFalse(pacer.shouldEmit(at: 10.001))
        XCTAssertTrue(pacer.shouldEmit(at: 10 + 1.0 / 30))
    }
    func testInvalidTimesDoNotPoisonCadenceAndResetStartsANewSession() {
        var pacer = FramePacer()
        XCTAssertFalse(pacer.shouldEmit(at: .nan))
        XCTAssertFalse(pacer.shouldEmit(at: .infinity))
        XCTAssertTrue(pacer.shouldEmit(at: 20))
        XCTAssertFalse(pacer.shouldEmit(at: 19))
        pacer.reset()
        XCTAssertTrue(pacer.shouldEmit(at: 0))
    }
}
