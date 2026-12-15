import XCTest

final class NativeFixtureAdmissionTests: XCTestCase {
    func testReadySamplePastDeadlineIsAdmittedUntilWatchdog() {
        let start = ContinuousClock.now
        var admission = NativeFixtureLaunchAdmission(finishedAtEntry: false,
            deadline: start + .seconds(5), watchdogDeadline: start + .seconds(12))
        XCTAssertEqual(admission.observe(finished: false, at: start + .seconds(1)), .waiting)
        // CI twice: a stalled heartbeat's first sample after the deadline was ready.
        XCTAssertEqual(admission.observe(finished: true, at: start + .milliseconds(5_050)), .ready)
        XCTAssertEqual(admission.observe(finished: false, at: start + .seconds(6)), .timedOut)
        XCTAssertEqual(admission.observe(finished: true, at: start + .seconds(12)), .watchdogExpired)
    }
}
