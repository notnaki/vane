import AppKit
import SwiftUI
import XCTest
@testable import vane

@MainActor final class StyledAlertLayoutTests: XCTestCase {
    /// The card's hidden titlebar must not push its title down: the panel is exactly as tall
    /// as the card drawn on its own. Never shown, so nothing reaches the screen.
    func testCardHasNoTitlebarGapAboveItsTitle() throws {
        _ = NSApplication.shared
        let alert = StyledAlert()
        alert.messageText = "Review access for “Demo Helper”"
        alert.informativeText = "Website access can let it read and change data on those pages."
        alert.addButton(withTitle: "Allow and Enable")
        alert.addButton(withTitle: "Don’t Allow")
        alert.prepare { _ in }
        let bare = NSHostingView(rootView: alert.content { _ in }).fittingSize
        let shown = try XCTUnwrap(alert.window.contentView).frame.size
        XCTAssertEqual(shown.height, bare.height, accuracy: 1)
        alert.window.contentView = nil
    }
}
