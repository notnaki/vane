import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneDownloads

@MainActor final class LinkContextMenuTests: XCTestCase {
    private func fixture() -> (LinkContextWebView, NSMenu, NSEvent) {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let view = LinkContextWebView(frame: .zero, configuration: WKWebViewConfiguration())
        view.openBackground = { _ in }
        let menu = NSMenu()
        for (title, id) in [("Open Link", "OpenLink"), ("Open Link in New Window", "OpenLinkInNewWindow"),
                            ("Download Linked File", "DownloadLinkedFile"), ("Copy Link", "CopyLink")] {
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            item.identifier = .init("WKMenuItemIdentifier" + id)
        }
        menu.addItem(.separator())
        let inspect = menu.addItem(withTitle: "Inspect Element", action: nil, keyEquivalent: "")
        inspect.identifier = .init("WKMenuItemIdentifierInspectElement")
        let event = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                      timestamp: 0, windowNumber: 0, context: nil,
                                      eventNumber: 1, clickCount: 1, pressure: 1)!
        return (view, menu, event)
    }

    func testEveryOpeningActionKeepsItsCapturedURLAndSplitCannotExceedCapacity() throws {
        let (view, menu, event) = fixture()
        let clicked = URL(string: "https://example.test/clicked?q=one#two")!
        var opened: [(URL, LinkContextWebView.Destination)] = []
        view.openBackground = { opened.append(($0, .tab)) }
        view.openDestination = { opened.append(($0, $1)) }
        var splitAllowed = true
        view.canOpenSplit = { splitAllowed }
        view.contextLink = clicked
        view.willOpenMenu(menu, with: event)
        let openingItems = Array(menu.items.prefix(5))
        view.contextLink = URL(string: "https://example.test/later")!
        for item in openingItems { view.openLink(item) }
        XCTAssertEqual(opened.map(\.0), Array(repeating: clicked, count: 5))
        XCTAssertEqual(opened.map(\.1), [.tab, .window, .split, .little, .privateWindow])
        let split = try XCTUnwrap(openingItems.first { $0.title == "Open Link in Split View" })
        splitAllowed = false
        XCTAssertFalse(view.validateMenuItem(split))
        view.openLink(split)
        XCTAssertEqual(opened.count, 5, "A split that filled while the menu was open must not open another tab")
    }

    /// WebKit starts with spelling unchecked; Safari and Chrome underline as you type.
    func testPagesCheckSpellingAsYouTypeUnlessTurnedOff() {
        WebKitStartup.configureBrowser(WKWebViewConfiguration())
        let key = "WebContinuousSpellCheckingEnabled"
        XCTAssertEqual(UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)[key] as? Bool, true)
    }

    /// Edit ▸ Speech ▸ Stop Speaking and the Spelling and Substitutions ticks are WebKit's to say.
    func testTheEditMenuGetsWebKitsAnswer() {
        let (view, _, _) = fixture()
        let stop = NSMenuItem(title: "", action: NSSelectorFromString("stopSpeaking:"), keyEquivalent: "")
        XCTAssertFalse(view.validateMenuItem(stop), "Nothing is being spoken")
    }

    /// ⌘Z in one page took back what had been typed in another tab of the window, out of sight.
    func testUndoStaysInItsOwnPage() async throws {
        let (left, _, _) = fixture(), (shown, _, _) = fixture()
        // Never ordered in; the pages only have to share it.
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 300, height: 200), styleMask: .borderless,
                              backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let undo = NSMenuItem(title: "", action: NSSelectorFromString("undo:"), keyEquivalent: "")
        for page in [left, shown] { window.contentView?.addSubview(page) }
        _ = left.loadHTMLString("<textarea id=t></textarea>", baseURL: nil)
        try await compatibilityWait {
            (try? await left.evaluateJavaScript("t.focus(); document.execCommand('insertText', false, 'draft')")) as? Bool == true
        }
        try await compatibilityWait { left.validateMenuItem(undo) }
        XCTAssertFalse(shown.validateMenuItem(undo), "Nothing was typed in this one")
        left.undo(nil)
        try await compatibilityWait { (try? await left.evaluateJavaScript("t.value")) as? String == "" }
    }

    /// WebKit's own item searches in Safari; Vane's hands the selected text to `searchText`.
    func testSearchItemSearchesTheSelectionInVane() async throws {
        let (view, menu, event) = fixture()
        let native = menu.addItem(withTitle: "Search with Google", action: nil, keyEquivalent: "")
        native.identifier = .init("WKMenuItemIdentifierSearchWeb")
        var searched: String?
        view.searchText = { searched = $0 }
        view.searchTitle = { "Search with Test" }
        _ = view.loadHTMLString("<p>Gr\u{FC}\u{DF}e &amp; world</p>", baseURL: nil)
        let select = "const p = document.querySelector('p'); if (p) getSelection().selectAllChildren(p); getSelection().toString()"
        for _ in 0..<100 {
            if let text = try? await view.evaluateJavaScript(select) as? String, !text.isEmpty { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        view.willOpenMenu(menu, with: event)
        let item = try XCTUnwrap(menu.items.first { $0.identifier == native.identifier })
        XCTAssertEqual(item.title, "Search with Test")
        let action = try XCTUnwrap(item.action)
        // WebKit tells the app about a new page's first selection with the next frame it draws.
        for _ in 0..<100 where searched?.isEmpty != false {
            _ = view.perform(action, with: item)
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(searched, "Gr\u{FC}\u{DF}e & world")
    }

    private final class NativeMenu: NSObject {
        var chosen: [NSMenuItem] = []
        @objc func choose(_ item: NSMenuItem) { chosen.append(item) }
    }

    /// WebKit opens the picture with no click behind it, which the pop-up blocker would refuse.
    func testAPictureOpenedFromTheMenuCountsAsTheUsersOwnOnce() throws {
        let (view, menu, event) = fixture()
        let native = NativeMenu()
        let item = menu.addItem(withTitle: "Open Image in New Window", action: #selector(NativeMenu.choose(_:)), keyEquivalent: "")
        item.identifier = .init("WKMenuItemIdentifierOpenImageInNewWindow")
        item.target = native
        view.willOpenMenu(menu, with: event)
        view.willOpenMenu(menu, with: event)
        XCTAssertTrue(menu.items.contains(item))
        XCTAssertEqual(item.title, "Open Image in New Tab")
        XCTAssertFalse(view.takeChosenPage())
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        XCTAssertEqual(native.chosen, [item])
        XCTAssertTrue(view.takeChosenPage())
        XCTAssertFalse(view.takeChosenPage())
    }

    func testSaveActionUsesCapturedURLWithoutNavigating() throws {
        let (view, menu, event) = fixture()
        let clicked = URL(string: "https://example.test/report.pdf")!
        var saved: URL?
        var opened = false
        view.saveLink = { url, _ in saved = url }
        view.openBackground = { _ in opened = true }
        view.contextLink = clicked
        view.willOpenMenu(menu, with: event)
        let save = try XCTUnwrap(menu.items.first { $0.title == "Save Link As…" })
        view.contextLink = URL(string: "https://example.test/later")!
        _ = view.perform(try XCTUnwrap(save.action), with: save)
        XCTAssertEqual(saved, clicked)
        XCTAssertFalse(opened)
    }

    func testSaveMenuCapturesAnchorDownloadFilename() throws {
        let (view, menu, event) = fixture()
        view.rightMouseDown(with: event)
        view.receiveContextLink(["url": "https://example.test/export?id=123",
                                 "filename": "statement.csv", "at": Date().timeIntervalSince1970 * 1_000])
        view.willOpenMenu(menu, with: event)
        let save = try XCTUnwrap(menu.items.first { $0.title == "Save Link As…" })
        let request = save.representedObject as? [String: Any]
        XCTAssertEqual(request?["filename"] as? String, "statement.csv")
        var savedName: String?
        view.saveLink = { _, filename in savedName = filename }
        view.contextLink = URL(string: "https://example.test/later")!
        _ = view.perform(try XCTUnwrap(save.action), with: save)
        XCTAssertEqual(savedName, "statement.csv")
    }
    func testSaveFilenameKeepsExtensionAndHonorsServerFilename() {
        XCTAssertEqual(Downloads.saveAsFilename(anchor: "statement.csv", server: "export", disposition: nil), "statement.csv")
        XCTAssertEqual(Downloads.saveAsFilename(anchor: "statement.csv", server: "server.csv", disposition: "attachment; filename=server.csv"), "server.csv")
        XCTAssertEqual(Downloads.saveAsFilename(anchor: "statement.csv", server: "server.csv", disposition: "attachment; filename*=UTF-8''server.csv"), "server.csv")
        XCTAssertEqual(Downloads.saveAsFilename(anchor: "statement.csv", server: "export", disposition: "attachment"), "statement.csv")
        XCTAssertEqual(Downloads.saveAsFilename(anchor: "", server: "report.txt", disposition: nil), "report.txt")
        XCTAssertEqual(Downloads.saveAsFilename(anchor: "../statement.csv", server: "export", disposition: nil), "_statement.csv")
    }

}
