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

    /// Escape answers every card: its cancel button, else the one Return answers with.
    func testEscapeAnswersACardWithoutACancelButton() {
        _ = NSApplication.shared
        func escape(_ titles: [String], _ configure: (StyledAlert) -> Void = { _ in }) -> NSApplication.ModalResponse? {
            let alert = StyledAlert()
            titles.forEach { alert.addButton(withTitle: $0) }
            configure(alert)
            var answer: NSApplication.ModalResponse?
            alert.prepare { answer = $0 }
            alert.window.cancelOperation(nil)
            alert.window.contentView = nil
            return answer
        }
        XCTAssertEqual(escape(["OK"]), .alertFirstButtonReturn)
        XCTAssertEqual(escape(["Go Back", "Load Insecurely"]), .alertFirstButtonReturn)
        XCTAssertEqual(escape(["Delete", "Cancel"]), .alertSecondButtonReturn)
        XCTAssertEqual(escape(["Continue", "Cancel"]) { alert in
            alert.buttons[0].keyEquivalent = ""
            alert.buttons[1].keyEquivalent = "\r"
        }, .alertSecondButtonReturn)
    }
}
