import XCTest

final class NativeFixtureAdmissionTests: XCTestCase {
    func testReadySamplePastDeadlineIsAdmittedUntilWatchdog() {
        let start = ContinuousClock.now
        var admission = NativeFixtureLaunchAdmission(deadline: start + .seconds(5),
            watchdogDeadline: start + .seconds(12))
        XCTAssertEqual(admission.observe(finished: false, at: start + .seconds(1)), .waiting)
        // CI twice: a stalled heartbeat's first sample after the deadline was ready.
        XCTAssertEqual(admission.observe(finished: true, at: start + .milliseconds(5_050)), .ready)
        XCTAssertEqual(admission.observe(finished: true, at: start + .seconds(12)), .watchdogExpired)
    }

    func testStallPastDeadlineWaitsOneLoopTurnBeforeTimingOut() {
        let start = ContinuousClock.now
        // CI: the main thread stalled across the deadline, and the first sample after it
        // was taken before the loop had delivered the activation that was already queued.
        var stalled = NativeFixtureLaunchAdmission(deadline: start + .seconds(5),
            watchdogDeadline: start + .seconds(12))
        XCTAssertEqual(stalled.observe(finished: false, at: start + .milliseconds(20)), .waiting)
        XCTAssertEqual(stalled.observe(finished: false, at: start + .milliseconds(5_600)), .waiting)
        XCTAssertEqual(stalled.observe(finished: true, at: start + .milliseconds(5_620)), .ready)
        XCTAssertEqual(stalled.samples, 3)
        XCTAssertEqual(stalled.longestGap, .milliseconds(5_580))
        // It is one turn, not a second budget: readiness that withdraws again has had it.
        XCTAssertEqual(stalled.observe(finished: false, at: start + .milliseconds(5_640)), .timedOut)

        var neverReady = NativeFixtureLaunchAdmission(deadline: start + .seconds(5),
            watchdogDeadline: start + .seconds(12))
        XCTAssertEqual(neverReady.observe(finished: false, at: start + .milliseconds(4_990)), .waiting)
        XCTAssertEqual(neverReady.observe(finished: false, at: start + .milliseconds(5_010)), .waiting)
        XCTAssertEqual(neverReady.observe(finished: false, at: start + .milliseconds(5_030)), .timedOut)
        XCTAssertEqual(neverReady.observe(finished: false, at: start + .seconds(12)), .watchdogExpired)
    }
}
