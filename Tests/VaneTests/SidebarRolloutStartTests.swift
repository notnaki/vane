import SwiftUI
import XCTest
@testable import vane

/// A folder's rows roll out together once every admitted row has enqueued. A row that
/// never did kept the whole strip folded beneath its header, its slots empty.
@MainActor final class SidebarRolloutStartTests: XCTestCase {
    func testStripStartsWithoutARowThatNeverEnqueues() async throws {
        let start = NativeSidebarRolloutStart(animation: .linear(duration: 0.01))
        let (came, never) = (UUID(), UUID())
        var applied = false
        start.enqueue(came, apply: { applied = true }, completed: {})
        start.admit([came, never])
        try await Task.sleep(for: NativeSidebarRolloutStart.deadline + .seconds(1))
        XCTAssertTrue(applied)
    }

    /// Admitted before any row enqueued, the barrier still starts once one does.
    func testStripStartsWhenRowsEnqueueAfterAdmission() async throws {
        let start = NativeSidebarRolloutStart(animation: .linear(duration: 0.01))
        let (came, never) = (UUID(), UUID())
        var applied = false
        start.admit([came, never])
        try await Task.sleep(for: NativeSidebarRolloutStart.deadline + .milliseconds(100))
        start.enqueue(came, apply: { applied = true }, completed: {})
        try await Task.sleep(for: NativeSidebarRolloutStart.deadline + .seconds(1))
        XCTAssertTrue(applied)
    }
}
