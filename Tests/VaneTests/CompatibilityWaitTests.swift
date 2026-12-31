import XCTest

@MainActor final class CompatibilityWaitTests: XCTestCase {
    /// The wait's own report, and nothing else that fails here.
    private func expectTimeout() {
        let only = XCTExpectedFailure.Options()
        only.issueMatcher = { $0.compactDescription.contains("Compatibility fixture timed out") }
        XCTExpectFailure("the wait reports its timeout", options: only)
    }

    func testABlockedMainThreadDoesNotUseUpTheTime() async throws {
        var turns = 0
        try await compatibilityWait(limit: .seconds(2)) {
            turns += 1
            if turns == 2 { usleep(2_500_000) } // delay: the block itself
            return turns == 4
        }
    }

    func testAPageThatNeverGetsThereStillTimesOut() async {
        let start = ContinuousClock.now
        expectTimeout()
        do {
            try await compatibilityWait(limit: .milliseconds(400)) { false }
            XCTFail("returned")
        } catch { XCTAssertEqual((error as NSError).domain, "CompatibilityTimeout") }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(35))   // however often the thread is blocked
    }

    func testAConditionSlowToAnswerCounts() async {
        expectTimeout()
        do {
            try await compatibilityWait(limit: .milliseconds(400)) {
                try await Task.sleep(for: .milliseconds(700)) // delay: a slow page, not a blocked thread
                return false
            }
            XCTFail("returned")
        } catch { XCTAssertEqual((error as NSError).domain, "CompatibilityTimeout") }
    }
}
