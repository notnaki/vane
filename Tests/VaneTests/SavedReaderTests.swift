import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneReader

@MainActor final class SavedReaderTests: XCTestCase {
    func testEscapingLabelAndNoNetworkImages() {
        TestEnvironment.prepare()
        let article = makeReadingArticle(text: "<script>window.bad=true</script>")
        let html = SavedReaderDocument.html(article: article)
        XCTAssertTrue(html.contains("&lt;script&gt;"))
        XCTAssertTrue(html.contains("Saved copy"))
        XCTAssertTrue(html.contains("Content-Security-Policy"))
        XCTAssertTrue(html.contains("default-src 'none'"))
        XCTAssertTrue(html.contains("img-src 'self';"))
        XCTAssertFalse(html.contains("file:"))
        XCTAssertFalse(html.contains("<script>"))
        XCTAssertFalse(html.contains("src=\"https://"))
    }
    func testLiveSourceReopensClosedProfileWindow() throws {
        TestEnvironment.prepare()
        let manager = ProfileManager.shared, previous = ProfileManager.shared.active
        let profile = manager.create(name: "Saved source closure")
        let original = Windows.open(profile: profile, focus: false)
        let oldWindow = try XCTUnwrap(original.window)
        var newWindow: NSWindow?
        defer { newWindow?.close(); oldWindow.close(); _ = manager.delete(profile.id); manager.active = previous }
        oldWindow.close()
        XCTAssertFalse(TabStore.all.contains { $0 === original })
        let url = URL(string: "https://example.test/closed-origin")!
        let reopened = try XCTUnwrap(SavedReaderLivePage.open(url, profileID: profile.id))
        newWindow = reopened.window
        XCTAssertEqual(reopened.profileID, profile.id)
        XCTAssertFalse(reopened.isPrivate); XCTAssertFalse(reopened.isParked)
        XCTAssertNotNil(newWindow); XCTAssertTrue(newWindow?.isVisible == true)
        XCTAssertFalse(newWindow === oldWindow)
        XCTAssertEqual(reopened.active?.address, url.absoluteString)
    }
    func testLiveSourceRevealsParkedProfileInsteadOfCreatingHiddenTab() throws {
        TestEnvironment.prepare()
        let manager = ProfileManager.shared, previous = ProfileManager.shared.active
        let first = manager.create(name: "Saved first"), second = manager.create(name: "Saved second")
        let a = manager.createSpace(name: "Article", in: first.id), b = manager.createSpace(name: "Other", in: second.id)
        let origin = Windows.open(profile: first, space: a, focus: false)
        let window = try XCTUnwrap(origin.window)
        defer { window.close(); _ = manager.delete(first.id); _ = manager.delete(second.id); manager.active = previous }
        let other = try XCTUnwrap(Windows.hop(origin, to: b))
        XCTAssertTrue(origin.isParked); XCTAssertNil(origin.window)
        let url = URL(string: "https://example.test/parked-origin")!
        let shown = try XCTUnwrap(SavedReaderLivePage.open(url, profileID: first.id))
        XCTAssertTrue(shown === origin); XCTAssertTrue(shown.window === window)
        XCTAssertFalse(shown.isParked); XCTAssertTrue(other.isParked)
        XCTAssertEqual(shown.active?.address, url.absoluteString)
        XCTAssertTrue(window.isVisible)
    }
}
