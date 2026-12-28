import AppKit
import XCTest
@testable import vane

final class LinkInteractionTests: XCTestCase {
    private let page = URL(string: "https://example.com/page")!
    private let other = URL(string: "https://other.test/article")!

    private func route(_ modifiers: NSEvent.ModifierFlags, kind: TabKind = .today,
                       target: LinkInteraction.Target = .main,
                       floating: Bool = false, split: Bool = true,
                       preferences: LinkInteraction.Preferences = .init(),
                       button: Int = 1) -> LinkInteraction.Action {
        LinkInteraction.route(to: other,
            context: .init(kind: kind, source: page, target: target,
                           canPeek: !floating, canSplit: split && !floating, floating: floating),
            modifiers: modifiers, button: button, preferences: preferences)
    }

    func testCommandPreservesBackgroundAndShiftCommandFocuses() {
        XCTAssertEqual(route(.command), .tab(focus: false))
        XCTAssertEqual(route([.command, .shift]), .tab(focus: true))
        XCTAssertEqual(route(.command, kind: .pinned), .tab(focus: false))
    }

    func testOptionSplitsWebpageLinksAndWinsOverShift() {
        XCTAssertEqual(route(.option), .split)
        XCTAssertEqual(route([.option, .shift]), .split)
        XCTAssertEqual(route(.option, target: .newWindow), .split)
        XCTAssertEqual(route(.option, target: .subframe), .navigate)
    }

    func testLittleWindowPreferenceAndCombinationPrecedence() {
        XCTAssertEqual(route([.option, .command]), .little)
        XCTAssertEqual(route([.option, .command, .shift]), .little)
        XCTAssertEqual(route([.option, .command], preferences: .init(littleLinks: false)), .tab(focus: false))
        XCTAssertEqual(route([.option, .command, .shift], preferences: .init(littleLinks: false)), .tab(focus: true))
        XCTAssertEqual(route([.option, .command], target: .newWindow), .little)
    }

    func testShiftPeeksFromEveryTabKindAndCanBeDisabled() {
        for kind in [TabKind.today, .pinned, .favourite] {
            XCTAssertEqual(route(.shift, kind: kind), .peek)
        }
        XCTAssertEqual(route(.shift, preferences: .init(shiftPeek: false)), .navigate)
        XCTAssertEqual(route(.shift, kind: .pinned, preferences: .init(shiftPeek: false)), .peek)
        XCTAssertEqual(route([], kind: .pinned, preferences: .init(automaticPeek: false)), .tab(focus: true))
    }

    func testKeyboardActivationKeepsModifierAndPinnedLinkRouting() {
        XCTAssertEqual(route(.command, button: 0), .tab(focus: false))
        XCTAssertEqual(route(.shift, button: 0), .peek)
        XCTAssertEqual(route([], kind: .pinned, button: 0), .peek)
    }

    func testOrdinaryFloatingPopupIsDelegatedToWebKit() {
        XCTAssertEqual(route([], target: .newWindow, floating: true), .popup(floating: true),
                          "Ordinary popups need WebKit's configuration, opener and scripted close")
    }

    func testCrossSiteNewWindowLinksFromKeptTabsHonorAutomaticPeek() {
        for kind in [TabKind.pinned, .favourite] {
            XCTAssertEqual(route([], kind: kind, target: .newWindow), .peek)
            XCTAssertEqual(route(.command, kind: kind, target: .newWindow), .tab(focus: false))
            XCTAssertEqual(route([.command, .shift], kind: kind, target: .newWindow), .tab(focus: true))
            XCTAssertEqual(route([], kind: kind, target: .newWindow,
                                 preferences: .init(automaticPeek: false)), .popup(floating: false))
            XCTAssertEqual(LinkInteraction.route(to: URL(string: "https://example.com/next")!,
                context: .init(kind: kind, source: page, target: .newWindow),
                modifiers: []), .popup(floating: false))
        }
    }

    func testOutboundRedirectLinksFromKeptTabsPeekLikeOtherSites() {
        let news = URL(string: "https://news.google.com/home?hl=en-US")!
        let headline = URL(string: "https://news.google.com/read/CBMiWkFVX3lxTE1?hl=en-US")!
        let section = URL(string: "https://news.google.com/topics/CAAqJggKIiBDQkFTRWdvSUwyMHZNRGx")!
        for kind in [TabKind.pinned, .favourite] {
            for target in [LinkInteraction.Target.main, .newWindow] {
                XCTAssertEqual(LinkInteraction.route(to: headline,
                    context: .init(kind: kind, source: news, target: target), modifiers: []), .peek)
            }
            XCTAssertEqual(LinkInteraction.route(to: section,
                context: .init(kind: kind, source: news), modifiers: []), .navigate,
                "Moving around Google News is still using Google News")
        }
        XCTAssertEqual(LinkInteraction.route(to: headline,
            context: .init(kind: .today, source: news, target: .newWindow), modifiers: []),
            .popup(floating: false))
        XCTAssertTrue(Peek.leavesSite(URL(string: "https://www.google.com/url?q=https://example.com")!))
        XCTAssertFalse(Peek.leavesSite(URL(string: "https://www.google.com/search?q=url")!))
        XCTAssertFalse(Peek.leavesSite(URL(string: "https://example.com/read/thing")!))
    }

    func testTargetsAndFloatingWindowsKeepTheirOwnNavigation() {
        XCTAssertEqual(route([], target: .newWindow), .popup(floating: false))
        XCTAssertEqual(route(.shift, target: .newWindow), .peek)
        XCTAssertEqual(route([], kind: .pinned, target: .subframe), .navigate)
        XCTAssertEqual(route(.shift, floating: true), .navigate)
        XCTAssertEqual(route(.option, floating: true), .navigate)
        XCTAssertEqual(route(.command, floating: true), .little)
    }

    func testMiddleClickIgnoresModifiersAndControlOpensTheContextMenu() {
        XCTAssertEqual(route([.command, .option, .shift, .control], button: TabActions.middleButton), .tab(focus: false))
        XCTAssertEqual(route([.control, .command, .option]), .navigate)
    }

    func testExternalAndScriptLinksNeverPromiseBrowserTabs() {
        for raw in ["mailto:me@example.com", "javascript:alert(1)", "vane://oauth/github"] {
            XCTAssertEqual(LinkInteraction.route(to: URL(string: raw)!,
                context: .init(kind: .pinned, source: page),
                modifiers: [.command, .option, .shift]), .navigate)
        }
    }

    func testHoverPayloadPreservesTargetsAndRejectsMalformedMessages() {
        let hover = StatusBar.hover(from: ["url": other.absoluteString, "target": "newWindow"])
        XCTAssertEqual(hover?.url, other.absoluteString)
        XCTAssertEqual(hover?.target, .newWindow)
        XCTAssertEqual(StatusBar.hover(from: page.absoluteString)?.target, .main)
        XCTAssertNil(StatusBar.hover(from: ["url": "", "target": "main"]))
        XCTAssertNil(StatusBar.hover(from: ["url": 17, "target": "main"]))
        XCTAssertNil(StatusBar.hover(from: ["url": other.absoluteString, "target": "unknown"]))
    }
}

@MainActor final class LinkSplitTests: XCTestCase {
    func testOpeningAWebpageLinkSplitsBesideItsSourceAndFullSplitCreatesNoTab() {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: true, profileID: UUID(), session: [])
        let source = store.newBlankTab()
        let destination = URL(string: "about:blank")!
        defer {
            store.tabs.forEach { $0.tearDown() }
            TabStore.all.removeAll { $0 === store }
            Store.forget(store.profileID)
        }
        store.openLinkInSplit(destination, beside: source.id)
        XCTAssertEqual(store.tabs.count, 2)
        XCTAssertEqual(store.activeSplit?.tabs.first, source.id)
        XCTAssertEqual(store.activeSplit?.activeTab, store.current)
        XCTAssertTrue(store.tabs.allSatisfy { $0.isPrivate && $0.profileID == store.profileID })
        store.openLinkInSplit(destination, beside: source.id)
        store.openLinkInSplit(destination, beside: source.id)
        let selected = store.current
        XCTAssertEqual(store.tabs.count, 4)
        store.openLinkInSplit(destination, beside: source.id)
        XCTAssertEqual(store.tabs.count, 4)
        XCTAssertEqual(store.current, selected)
        XCTAssertEqual(store.activeSplit?.tabs.count, 4)
    }

    func testStatusBarNeverElidesTheRegistrableDomain() {
        let lookalike = "https://accounts.google.com.secure-login.verify-session.attacker.test/path/to/a/page"
        let shown = StatusBar.display(lookalike)
        XCTAssertLessThanOrEqual(shown.count, Look.statusMaxChars)
        XCTAssertTrue(shown.hasPrefix("accounts.google.com.secure-login.verify-session.attacker.test/"),
                      "The whole host stays when it fits: \(shown)")
        let longer = "https://accounts.google.com." + String(repeating: "sub.", count: 20) + "attacker.test/login?next=%2F"
        let cut = StatusBar.display(longer)
        XCTAssertEqual(cut.count, Look.statusMaxChars)
        XCTAssertTrue(cut.hasPrefix("…"), "An overlong host loses its start, as in the pill: \(cut)")
        XCTAssertTrue(cut.hasSuffix(".attacker.test"), cut)
        let labels = String(repeating: "a.", count: 45)
        XCTAssertEqual(StatusBar.display("http://" + labels + "evil.test/"),
                       "http://…" + String(labels.suffix(55)) + "evil.test", "http:// stays in front")
        XCTAssertTrue(StatusBar.display("https://example.com/r?u=http://" + labels).hasPrefix("example.com/r?u="),
                      "A scheme inside the query is not the url's own")
        let path = StatusBar.display("https://example.com/" + String(repeating: "p", count: 100) + "/file.pdf")
        XCTAssertEqual(path.count, Look.statusMaxChars)
        XCTAssertTrue(path.hasPrefix("example.com/"), path)
        XCTAssertTrue(path.hasSuffix("/file.pdf"), path)
        XCTAssertEqual(StatusBar.display("https://example.com/"), "example.com")
        XCTAssertEqual(StatusBar.display("http://example.com/a"), "http://example.com/a")
        XCTAssertEqual(StatusBar.display("https://tr.wikipedia.org/wiki/T%C3%BCrkiye%20Tarihi"), "tr.wikipedia.org/wiki/Türkiye%20Tarihi")
        XCTAssertEqual(StatusBar.display("https://example.com/%E0%B8%97%E0%B8%A3%E0%B9%8C"), "example.com/ทร์")
        XCTAssertEqual(StatusBar.display("https://example.com/%E2%80%AEa%2Fb%FC%C3%A7"), "example.com/%E2%80%AEa%2Fb%FC%C3%A7",
                       "what reorders text, a slash and another encoding stay as they are")
        let script = "javascript:" + String(repeating: "void(0);", count: 20)
        XCTAssertEqual(StatusBar.display(script).count, Look.statusMaxChars, "Hostless urls keep head and tail")
    }
}
