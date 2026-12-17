import AppKit
import WebKit
import XCTest
@testable import vane

/// A link that opens a new tab selects it, and the card must show that tab's page. The card
/// once read the store from the environment and missed exactly this selection.
@MainActor final class PageCardAndTrayTests: XCTestCase {
    private var window: NSWindow?
    private var server: CompatibilityServer!
    private var oldHTTPS = false

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        oldHTTPS = HTTPSOnly.enabled
        HTTPSOnly.enabled = false
        server = try CompatibilityServer()
        try await compatibilityWait { self.server.port != nil }
    }

    override func tearDown() async throws {
        window?.close(); window?.contentView = nil; window = nil
        server.stop(); server = nil
        HTTPSOnly.enabled = oldHTTPS
    }

    private func cardPages(in view: NSView) -> [WKWebView] {
        var found: [WKWebView] = []
        if let host = view as? WebHost, !host.offscreen, let web = host.web { found.append(web) }
        for sub in view.subviews { found += cardPages(in: sub) }
        return found
    }

    private func loaded(_ path: String, html: String, in store: TabStore) async throws -> Tab {
        server.pages[path] = html
        let tab = store.newBlankTab()
        store.palette = nil
        let url = try server.url(path)
        tab.navigate(to: url)
        try await compatibilityWait { !tab.web.isLoading && tab.web.url == url }
        return tab
    }

    func testPopupTabShowsInCard() async throws {
        let store = Windows.open(isPrivate: false, profile: nil, focus: false, session: [])
        window = try XCTUnwrap(store.window)
        let opener = try await loaded("/opener", html: "<title>Opener</title>", in: store)
        try await compatibilityWait { self.cardPages(in: self.window!.contentView!).contains { $0 === opener.web } }
        let web = store.popup(opener.web.configuration, placement: .tab(focus: true), opener: opener.id)
        XCTAssertNotEqual(store.current, opener.id)
        try await compatibilityWait { self.cardPages(in: self.window!.contentView!).contains { $0 === web } }
        XCTAssertFalse(web.isHiddenOrHasHiddenAncestor)
    }

    /// A muted video nobody started (a hero loop, an autoplaying ad) is not a player; unmuted, it is.
    func testMutedAutoplayVideoIsNotOnTheTray() async throws {
        let store = Windows.open(isPrivate: false, profile: nil, focus: false, session: [])
        window = try XCTUnwrap(store.window)
        let tab = try await loaded("/ad", html: """
        <title>Ad</title><canvas id=c width=8 height=8></canvas><video id=v muted autoplay playsinline></video>
        <script>var c=document.getElementById('c'),x=c.getContext('2d'),v=document.getElementById('v');
        setInterval(function(){x.fillStyle='#'+((Math.random()*0xffffff)|0).toString(16).padStart(6,'0');x.fillRect(0,0,8,8)},50);
        v.srcObject=c.captureStream(20);v.play();</script>
        """, in: store)
        try await compatibilityWait {
            (try? await tab.web.evaluateJavaScript("!v.paused && v.currentTime > 0") as? Bool) == true
        }
        try await compatibilityWait { MediaState.shared.info(for: tab.id) != nil }
        XCTAssertNotEqual(MediaState.shared.info(for: tab.id)?.playing, true)
        _ = try await tab.web.evaluateJavaScript("v.muted = false; true")
        try await compatibilityWait { MediaState.shared.info(for: tab.id)?.playing == true }
        // Heard once, it stays a player: muting what you are watching keeps its card.
        _ = try await tab.web.evaluateJavaScript("v.muted = true; true")
        _ = try await tab.web.evaluateJavaScript("1")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(MediaState.shared.info(for: tab.id)?.playing, true)
    }
}
