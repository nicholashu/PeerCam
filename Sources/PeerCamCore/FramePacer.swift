import Foundation

/// Advances a scheduled deadline instead of resetting it to each callback.
/// Small arrival jitter must not discard every other camera frame.
public struct FramePacer {
    private let interval: TimeInterval
    private var next: TimeInterval?
    public init(framesPerSecond: Double = 30) {
        precondition(framesPerSecond.isFinite && framesPerSecond > 0)
        interval = 1 / framesPerSecond
    }
    public mutating func reset() { next = nil }
    public mutating func shouldEmit(at time: TimeInterval) -> Bool {
        guard time.isFinite else { return false }
        guard let deadline = next else { next = time + interval; return true }
        guard time + interval * 0.1 >= deadline else { return false }
        next = time - deadline >= interval ? time + interval : deadline + interval
        return true
    }
}
