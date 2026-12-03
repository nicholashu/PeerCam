import Foundation

var failures = 0
func check(_ condition: Bool, _ label: String) {
    if condition { print("PASS \(label)") } else { print("FAIL \(label)"); failures += 1 }
}

// 1. Latest-only: an undrained frame is replaced, and exactly one drain is scheduled.
do {
    var policy = PreviewAdmissionPolicy<Int>()
    var scheduled = 0
    for frame in 1...30 where policy.submit(frame, token: policy.generation) { scheduled += 1 }
    check(scheduled == 1, "30 back-to-back frames schedule exactly one main block")
    check(policy.drain() == 30, "undrained frames are replaced by the newest frame")
    check(policy.drain() == nil, "a second drain yields nothing")
}

// 2. Bounded backlog after a replacement cycle.
do {
    var policy = PreviewAdmissionPolicy<Int>()
    _ = policy.submit(1, token: policy.generation)
    _ = policy.drain()
    check(policy.drain() == nil, "drain after an already-consumed frame is empty")
    _ = policy.submit(2, token: policy.generation)
    _ = policy.submit(3, token: policy.generation)
    check(policy.drain() == 3, "second cycle still presents only the newest frame")
    check(policy.isDrainScheduled == false, "drain flag clears after presentation")
    check(policy.submit(4, token: policy.generation), "a later frame schedules a new block")
}

// 3. Stop/reset boundary: a frame captured before clear() must never present after it.
do {
    var policy = PreviewAdmissionPolicy<Int>()
    let token = policy.generation          // caller observed authorization here
    _ = policy.submit(99, token: token)
    let queuedBeforeStop = policy.hasPending
    policy.clear()                          // stop()/reset() lands before drain
    check(queuedBeforeStop, "a frame was genuinely queued before clear()")
    check(policy.drain() == nil, "clear() drops the queued frame")
}

// 4. In-flight submission that lands *after* clear() must also be dropped.
do {
    var policy = PreviewAdmissionPolicy<Int>()
    let staleToken = policy.generation      // captured on the transport queue
    policy.clear()                          // stop() bumps generation first
    _ = policy.submit(7, token: staleToken) // frame offered using the stale token
    check(policy.drain() == nil, "a stale-token frame submitted after clear() cannot replay")
}

// 5. Reconnect: the new stream presents normally and the old token stays dead.
do {
    var policy = PreviewAdmissionPolicy<Int>()
    let oldToken = policy.generation
    policy.clear()
    let newToken = policy.generation
    check(newToken != oldToken, "clear() advances the generation")
    _ = policy.submit(1, token: oldToken)
    check(policy.drain() == nil, "old stream frame stays dead after reconnect")
    _ = policy.submit(2, token: newToken)
    check(policy.drain() == 2, "new stream presents normally after reconnect")
}

// 6. Generation wrap-around must not resurrect an old frame.
do {
    var policy = PreviewAdmissionPolicy<Int>()
    for _ in 0..<8 { policy.clear() }
    let token = policy.generation
    _ = policy.submit(5, token: token)
    check(policy.drain() == 5, "generation survives repeated clears without aliasing")
    policy.clear()
    check(policy.drain() == nil, "clear after presentation leaves nothing queued")
}

// A late old callback cannot erase a fresh frame already waiting after reconnect.
do {
    var policy = PreviewAdmissionPolicy<Int>()
    let old = policy.generation
    policy.clear()
    _ = policy.submit(99, token: policy.generation)
    _ = policy.submit(1, token: old)
    check(policy.drain() == 99, "late stale callback cannot overwrite the new stream's pending frame")
}
print(failures == 0 ? "ALL PASS" : "FAILURES: \(failures)")
exit(failures == 0 ? 0 : 1)
