import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneEasel

@MainActor final class PageCaptureTests: XCTestCase {
    func testSelectionWorksInEveryDragDirectionAndClipsToPage() {
        let bounds = CGRect(x: 0, y: 0, width: 500, height: 300)
        XCTAssertEqual(PageCapture.rectangle(from: .init(x: 180, y: 140),
            to: .init(x: 20, y: 30), in: bounds), CGRect(x: 20, y: 30, width: 160, height: 110))
        XCTAssertEqual(PageCapture.rectangle(from: .init(x: 20, y: 30),
            to: .init(x: 180, y: 140), in: bounds), CGRect(x: 20, y: 30, width: 160, height: 110))
        XCTAssertEqual(PageCapture.rectangle(from: .init(x: 400, y: 200),
            to: .init(x: 700, y: 450), in: bounds), CGRect(x: 400, y: 200, width: 100, height: 100))
        XCTAssertNil(PageCapture.rectangle(from: .zero, to: .init(x: 1, y: 100), in: bounds))
        XCTAssertNil(PageCapture.rectangle(from: .zero, to: .init(x: CGFloat.nan, y: 100), in: bounds))
        XCTAssertNil(PageCapture.rectangle(from: .init(x: 600, y: 20),
            to: .init(x: 650, y: 100), in: bounds))
    }

    func testALongPageIsCapturedWithFewerPixelsRatherThanRefused() throws {
        XCTAssertEqual(PageCapture.captureScale(for: .init(width: 1400, height: 4000), backing: 2), 2)
        let long = CGSize(width: 1400, height: 20_000)
        let scale = try XCTUnwrap(PageCapture.captureScale(for: long, backing: 2))
        XCTAssertGreaterThan(scale, 1)
        XCTAssertLessThan(scale, 2)
        XCTAssertLessThanOrEqual(long.width * long.height * scale * scale, 64_000_001)
        XCTAssertNil(PageCapture.captureScale(for: .init(width: 1400, height: 40_000), backing: 2))
        XCTAssertNil(PageCapture.captureScale(for: .init(width: CGFloat.infinity, height: 100), backing: 2))
    }

    private func visiblePage(isPrivate: Bool = true) async throws -> (TabStore, Tab, NSWindow) {
        TestEnvironment.prepare()
        // XCTest pumps WebKit completions for these direct API/responder regressions.
        // Physical foreground input is covered separately by the packaged-app smoke.
        _ = NSApplication.shared
        let store = TabStore(isPrivate: isPrivate, profileID: UUID(), session: [])
        let tab = Tab(isPrivate: isPrivate, profileID: store.profileID)
        store.tabs = [tab]
        store.current = tab.id
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        store.window = window
        window.contentView = tab.web
        window.orderFront(nil)
        tab.web.loadHTMLString("""
        <style>body{margin:0;height:2000px;background:blue}#card{position:absolute;left:20px;top:400px;width:100px;height:80px;background:red}</style>
        <div id='card'></div>
        """, baseURL: URL(string: "https://capture.test"))
        let deadline = Date.now.addingTimeInterval(10)
        while tab.web.isLoading && Date.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(tab.web.isLoading)
        try await compatibilityWait { window.isVisible && tab.web.window === window }
        addTeardownBlock { @MainActor in
            window.close()
            tab.web.stopLoading()
            TabStore.all.removeAll { $0 === store }
        }
        return (store, tab, window)
    }

    func testFullPageRefusesAnUnboundedBitmap() async throws {
        let (_, tab, _) = try await visiblePage()
        _ = try await tab.web.evaluateJavaScript("document.body.style.height = '10000000px'")
        do {
            _ = try await PageCapture.fullPage(in: tab.web)
            XCTFail("An enormous page should fail before allocating a bitmap")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("large"))
        }
    }

    func testCaptureSelectionAndResultCloseWhenTheirProfileIsParked() async throws {
        let (store, tab, _) = try await visiblePage()
        PageCapture.start(tab, fullPage: true)
        try await compatibilityWait { tab.web.subviews.contains { $0.identifier?.rawValue == "page-capture-result" } }
        store.profileVisible = false
        XCTAssertFalse(tab.web.subviews.contains { $0.identifier?.rawValue == "page-capture-result" })
        store.profileVisible = true
        PageCapture.start(tab)
        store.profileVisible = false
        XCTAssertFalse(tab.web.subviews.contains { $0.identifier?.rawValue == "page-capture-selection" })
    }

}
