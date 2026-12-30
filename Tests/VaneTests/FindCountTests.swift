import WebKit
import XCTest
@testable import vane

/// "2 of 3" must name the matches next and previous actually visit.
@MainActor final class FindCountTests: XCTestCase {
    private func steps(_ html: String, _ query: String, forward: [Bool]) async throws -> [String] {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: true, profileID: UUID())
        defer { TabStore.all.removeAll { $0 === store }; SharedTabs.release(store.tabs) }
        let tab = store.newBlankTab(focus: true)
        let web = tab.web
        web.loadSimulatedRequest(URLRequest(url: URL(string: "https://find.test/")!),
                                 responseHTML: "<meta charset=utf-8><body id=ready>" + html)
        try await compatibilityWait {
            try await web.evaluateJavaScript("document.readyState === 'complete' && !!document.getElementById('ready')") as? Bool == true
        }
        let find = Find()
        var out: [String] = []
        for (i, forward) in forward.enumerated() {
            await find.run(query, in: tab, forward: forward, fresh: i == 0)
            out.append(Find.label(index: find.index, count: find.count, query: query))
        }
        return out
    }

    func testCountIsWhatNextVisits() async throws {
        let fourTimes = [true, true, true, true]
        let hidden = try await steps("""
            <div style='display:none'>apple apple</div><p>apple</p><p style='visibility:hidden'>apple</p><p>apple</p>
            """, "apple", forward: fourTimes)
        XCTAssertEqual(hidden, ["1 of 2", "2 of 2", "1 of 2", "2 of 2"], "Text that isn't drawn isn't a match")
        let accents = try await steps("<p>café</p><p>x  cafe</p><p>CAFÉ</p>", "cafe", forward: fourTimes)
        XCTAssertEqual(accents, ["1 of 3", "2 of 3", "3 of 3", "1 of 3"])
        let spaces = try await steps("<p>it\u{2019}s&nbsp;red</p><p>it's\n   red</p>", "it's red", forward: [true, true])
        XCTAssertEqual(spaces, ["1 of 2", "2 of 2"])
        // Split across elements: only WebKit's own total sees both.
        let split = try await steps("<p><b>ap</b>ple</p><p>apple</p>", "apple", forward: [true, true, false])
        XCTAssertEqual(split, ["1 of 2", "2 of 2", "1 of 2"])
        let none = try await steps("<p>pear</p>", "apple", forward: [true])
        XCTAssertEqual(none, ["No results"])
    }

    func testAnotherPageStartsItsOwnCount() async throws {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: true, profileID: UUID())
        defer { TabStore.all.removeAll { $0 === store }; SharedTabs.release(store.tabs) }
        let tab = store.newBlankTab(focus: true), find = Find()
        // Split across elements, so the position is stepped rather than measured.
        for (id, html) in [("one", "<p>apple</p>"), ("two", "<p><b>ap</b>ple</p><p><b>ap</b>ple</p>")] {
            tab.web.loadSimulatedRequest(URLRequest(url: URL(string: "https://find.test/\(id)")!),
                                         responseHTML: "<meta charset=utf-8><body id=\(id)>" + html)
            try await compatibilityWait {
                try await tab.web.evaluateJavaScript("document.readyState === 'complete' && !!document.getElementById('\(id)')") as? Bool == true
            }
            find.pageChanged()
            await find.run("apple", in: tab)
            XCTAssertFalse(find.stale)
            XCTAssertEqual(Find.label(index: find.index, count: find.count, query: "apple"), id == "one" ? "1 of 1" : "1 of 2")
        }
    }

    /// ⌘F and Escape with nothing typed leave the caret in the message being written.
    func testClosingFindBeforeASearchKeepsTheSelection() async throws {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: true, profileID: UUID())
        defer { TabStore.all.removeAll { $0 === store }; SharedTabs.release(store.tabs) }
        let tab = store.newBlankTab(focus: true), web = tab.web, find = Find()
        web.loadSimulatedRequest(URLRequest(url: URL(string: "https://find.test/")!),
                                 responseHTML: "<meta charset=utf-8><body id=ready><p>apple</p>")
        try await compatibilityWait {
            try await web.evaluateJavaScript("document.readyState === 'complete' && !!document.getElementById('ready')") as? Bool == true
        }
        let selected = "String(getSelection()).trim()"
        _ = try await web.evaluateJavaScript("getSelection().selectAllChildren(document.body); 1")
        find.clearHighlight(in: tab)
        let kept = try await web.evaluateJavaScript(selected) as? String
        XCTAssertEqual(kept, "apple")
        await find.run("apple", in: tab, fresh: true)
        find.clearHighlight(in: tab)
        let cleared = try await web.evaluateJavaScript(selected) as? String
        XCTAssertEqual(cleared, "")
    }

    func testPositionTrustsWebKitsTotal() {
        func at(_ measured: (Int, Int)?, _ total: Int?, fresh: Bool = false) -> [Int] {
            let p = Find.position(measured: measured.map { (count: $0.0, index: $0.1) }, total: total,
                                  index: 2, count: 4, forward: true, fresh: fresh)
            return [p.index, p.count]
        }
        XCTAssertEqual(at((5, 3), 5), [3, 5])
        XCTAssertEqual(at((5, 3), 7), [3, 7], "steps on from match 2")
        XCTAssertEqual(at((5, 3), 7, fresh: true), [3, 7])
        XCTAssertEqual(at((9, 9), 4, fresh: true), [4, 4])
        XCTAssertEqual(at(nil, nil), [3, 4])
        XCTAssertEqual(at(nil, 0, fresh: true), [1, 1], "WebKit found one, so there is one")
    }

    /// Google Docs draws its text on a canvas, so only its own find can search it. A page that
    /// takes ⌘F keeps it; one that doesn't hands it back, and the menu opens Vane's.
    func testThePageGetsFindFirstAndVaneOnlyWhatItLeaves() async throws {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: true, profileID: UUID())
        let priorities = Keybindings.state.priorities, bindings = Keybindings.state.bindings, find = Keybindings.actions[.find]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .borderless,
                              backing: .buffered, defer: false)     // never shown
        window.isReleasedWhenClosed = false
        let web = store.newBlankTab(focus: true).web
        window.contentView?.addSubview(web)
        var direct = 0, menu = 0
        let act = Act { menu += 1 }, bar = ShortcutMenu()
        bar.addItem(withTitle: "Find", action: #selector(Act.fire), keyEquivalent: "f").target = act
        Keybindings.actions[.find] = { direct += 1 }
        Keybindings.state.priorities[Command.find.rawValue] = nil
        Keybindings.state.bindings[Command.find.rawValue] = nil
        // What the app's monitor and then AppKit do with a key: Vane, the page, the menu.
        func press(_ event: NSEvent) {
            if !Keybindings.handle(event), !web.performKeyEquivalent(with: event) { _ = bar.performKeyEquivalent(with: event) }
        }
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { press($0); return nil }
        defer {
            monitor.map(NSEvent.removeMonitor)
            Keybindings.actions[.find] = find
            Keybindings.state.priorities = priorities
            Keybindings.state.bindings = bindings
            web.removeFromSuperview()
            TabStore.all.removeAll { $0 === store }; SharedTabs.release(store.tabs)
        }
        func commandF() throws -> NSEvent { try command("f", 3) }
        func command(_ key: String, _ code: UInt16) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: code))
        }
        func seen() async throws -> Int? { try await web.evaluateJavaScript("window.seen") as? Int }
        web.loadSimulatedRequest(URLRequest(url: URL(string: "https://find.test/")!), responseHTML: """
            <body><canvas></canvas><script>window.seen = 0; window.takes = true;
            addEventListener('keydown', e => { if (e.metaKey && e.key === 'f') { seen++; if (takes) e.preventDefault(); } });</script>
            """)
        try await compatibilityWait { try await seen() == 0 }
        XCTAssertTrue(window.makeFirstResponder(web))

        press(try commandF())
        try await compatibilityWait { try await seen() == 1 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual([direct, menu], [0, 0], "the page used it")

        _ = try await web.evaluateJavaScript("window.takes = false")
        press(try commandF())
        try await compatibilityWait { menu == 1 }
        let twice = try await seen()
        XCTAssertEqual(twice, 2, "asked once, not again when the key comes back")

        Keybindings.state.priorities[Command.find.rawValue] = .browser
        press(try commandF())
        XCTAssertEqual([direct, menu], [1, 1], "Prefer Vane, chosen, never asks the page")
        Keybindings.state.priorities[Command.find.rawValue] = nil
        // A key the user chose may be another menu item's too, so it goes straight to Find.
        Keybindings.state.bindings[Command.find.rawValue] = Keybinding("p", .command)
        press(try command("p", 35))
        XCTAssertEqual([direct, menu], [2, 1], "nor does a key the user chose")
        Keybindings.state.bindings = bindings
        window.makeFirstResponder(nil)
        press(try commandF())
        XCTAssertEqual([direct, menu], [3, 1], "nor does a key pressed outside it")
    }
}
