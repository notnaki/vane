import WebKit
import XCTest
@testable import vane

/// A page in full screen on another display, while its window shows another tab. WebKit's part,
/// taking the page out and leaving a picture, is done by hand here: no window, no display.
@MainActor final class FullScreenPageHostTests: XCTestCase {
    private final class Page: WKWebView {
        var picture: NSView?
        @objc(_fullScreenPlaceholderView) func fullScreenPlaceholder() -> NSView? { picture }
    }

    func testAPageInFullScreenStaysThereWhileTabsChange() {
        let notes = WKWebView(frame: .zero), slides = Page(frame: .zero, configuration: WKWebViewConfiguration())
        let host = WebHost(notes), projector = NSView(), picture = NSView()
        host.show(slides, keeping: [notes, slides])
        slides.picture = picture
        slides.removeFromSuperview()
        host.addSubview(picture)
        projector.addSubview(slides)

        host.show(notes, keeping: [notes, slides])
        XCTAssertTrue(picture.isHidden, "the picture is above the notes, which were here first")
        XCTAssertFalse(notes.isHidden)
        host.show(slides, keeping: [notes, slides])
        XCTAssertTrue(slides.superview === projector)
        XCTAssertFalse(picture.isHidden)
        XCTAssertTrue(notes.isHidden)

        host.show(notes, keeping: [notes, slides])
        slides.picture = nil
        slides.removeFromSuperview()
        host.addSubview(slides, positioned: .below, relativeTo: picture)
        picture.removeFromSuperview()
        host.fullScreenEnded(slides)
        XCTAssertTrue(slides.isHidden, "the notes are what this window shows")
        host.show(slides, keeping: [notes, slides])
        XCTAssertFalse(slides.isHidden)
        XCTAssertTrue(notes.isHidden)
        host.show(notes, keeping: [notes, slides])
        XCTAssertTrue(slides.isHidden)
    }
}
