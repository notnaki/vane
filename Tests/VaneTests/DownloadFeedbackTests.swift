import AppKit
import SwiftUI
import XCTest
@testable import vane

@MainActor final class DownloadFeedbackTests: XCTestCase {

    func testFeedbackStaysInOriginWindowAndPrivateDownloadsStayPrivate() {
        let window = NSWindow()
        let other = NSWindow()
        let feedback = DownloadFeedback()
        let start = DownloadFeedback.Start(name: "report.pdf", profileID: UUID(), window: window)
        feedback.receive(start, in: other, isPrivate: false, reduced: false)
        XCTAssertNil(feedback.start)
        feedback.receive(start, in: window, isPrivate: true, reduced: false)
        XCTAssertNil(feedback.start)
        feedback.receive(start, in: window, isPrivate: false, reduced: false)
        XCTAssertEqual(feedback.start?.id, start.id)
        XCTAssertFalse(feedback.landed)

        let privateStart = DownloadFeedback.Start(name: "private.zip", profileID: Profile.incognito.id, window: window)
        feedback.receive(privateStart, in: window, isPrivate: false, reduced: false)
        XCTAssertEqual(feedback.start?.id, start.id)
        feedback.receive(privateStart, in: window, isPrivate: true, reduced: false)
        XCTAssertEqual(feedback.start?.id, privateStart.id)
    }
}
