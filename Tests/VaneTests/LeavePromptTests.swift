import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneLibrary
@testable import VaneTools

/// A page with unsaved work is asked before it goes. Real WebKit, no windows: the sheet is
/// stood in for by `answer`, which also counts how often it came up.
@MainActor final class LeavePromptTests: XCTestCase {
    private var server: NavigationHTTPFixture!
    private var store: TabStore!
    private var profile: Profile!
    private var asked: [[String?]] = []
    private var leave = false
    private var sheet: ((Tab, [String?], Bool, @escaping @MainActor (Bool) -> Void) -> Void)!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        WebKitStartup.prepare()
        server = try NavigationHTTPFixture()
        try await compatibilityWait { self.server.port != nil }
        // Objects to being left while `dirty`, and says how often it was asked.
        server.pages["/edit"] = """
            <title>Draft</title><a id=here href="/next">same site</a>
            <script>window.dirty = false; window.kept = 1; window.asks = 0; window.busy = 0;
            addEventListener('beforeunload', e => {
              window.asks++;
              for (const end = Date.now() + window.busy; Date.now() < end;);
              if (window.dirty) e.preventDefault();
            });</script>
            """
        server.pages["/next"] = "<title>Next</title>"
        server.pages["/framed"] = "<title>Framed</title><iframe src='/edit'></iframe>"
        server.pages["/first"] = "<title>First</title>"
        profile = ProfileManager.shared.create(name: "Leave \(UUID())")
        store = TabStore(profileID: profile.id, session: [])
        sheet = ToolsHooks.askToLeave
        ToolsHooks.askToLeave = { [unowned self] _, names, _, done in asked.append(names); done(leave) }
        Tab.leaveLimit = .seconds(15)
    }

    override func tearDown() async throws {
        ToolsHooks.askToLeave = sheet
        Tab.leaveLimit = .seconds(1)
        SharedTabs.release(store.everyTab)
        TabStore.all.removeAll { $0 === store }
        store = nil
        server.stop()
        server = nil
        try await NativeFixtureProfileCleanup.release([profile.id])
    }

    private func open(_ path: String, dirty: Bool = false) async throws -> Tab {
        let tab = store.newBlankTab(focus: false)
        try await show(path, in: tab, dirty: dirty)
        return tab
    }

    private func show(_ path: String, in tab: Tab, dirty: Bool = false) async throws {
        let url = try server.url(path)
        tab.go(url)
        try await settle(tab, at: url)
        guard dirty else { return }
        _ = try await tab.web.evaluateJavaScript("window.dirty = true")
        tab.touched = true
    }

    private func settle(_ tab: Tab, at url: URL) async throws {
        try await compatibilityWait { tab.web.url == url && !tab.loading && !tab.web.isLoading }
    }

    private func stillEditing(_ tab: Tab) async throws {
        try await settle(tab, at: try server.url("/edit"))
        XCTAssertEqual(tab.address, try server.url("/edit").absoluteString)
        let kept = try await tab.web.evaluateJavaScript("window.kept") as? Int
        XCTAssertEqual(kept, 1, "the document itself stayed")
    }

    func testStayKeepsThePageWhateverIsLeavingItAndLeaveGoesOnce() async throws {
        let elsewhere = try server.url("/next", host: "localhost")
        let ways: [(String, URL, (Tab) -> Void)] = [
            ("a link on the site", try server.url("/next"), { $0.web.evaluateJavaScript("document.getElementById('here').click()") }),
            ("a script to another site", elsewhere, { $0.web.evaluateJavaScript("location.href = '\(elsewhere)'") }),
            ("a typed address", elsewhere, { $0.go(elsewhere) }),
            ("back", try server.url("/first"), { $0.back() }),
            ("reload", try server.url("/edit"), { $0.reload() })
        ]
        for (name, target, move) in ways {
            let tab = try await open("/first")
            try await show("/edit", in: tab, dirty: true)
            asked = []; leave = false
            move(tab)
            try await compatibilityWait { self.asked.count == 1 }
            XCTAssertEqual(asked, [["Draft"]], name)
            try await stillEditing(tab)
            try await Task.sleep(for: .milliseconds(150))   // room for WebKit to ask as well
            XCTAssertEqual(asked.count, 1, "\(name): asked once")
            XCTAssertEqual(tab.web.backForwardList.currentItem?.url, try server.url("/edit"), name)

            _ = try await tab.web.evaluateJavaScript("window.kept = 2")
            leave = true
            move(tab)
            try await compatibilityWait { tab.web.url == target && !tab.loading && !tab.web.isLoading && tab.web.title != nil }
            let old = try await tab.web.evaluateJavaScript("window.kept || 0") as? Int
            XCTAssertNotEqual(old, 2, "\(name): a new document")
            XCTAssertEqual(asked.count, 2, "\(name): asked once, not again by WebKit")
        }
    }

    func testAPageWithNothingToLoseIsNeverAskedAbout() async throws {
        leave = false
        let plain = try await open("/first")
        _ = try await plain.web.evaluateJavaScript("1")
        XCTAssertTrue(plain.canLeave { _ in XCTFail("answered twice") }, "no leave handler: at once")
        let clean = try await open("/edit")
        try await show("/next", in: clean)
        try await show("/edit", in: clean, dirty: true)
        _ = try await clean.web.evaluateJavaScript("window.dirty = false")
        clean.go(try server.url("/next", host: "localhost"))
        try await settle(clean, at: try server.url("/next", host: "localhost"))
        // A part of the same page.
        try await show("/edit", in: clean, dirty: true)
        let part = URL(string: try server.url("/edit").absoluteString + "#part")!
        clean.go(part)
        try await compatibilityWait { clean.web.url == part }
        _ = try await clean.web.evaluateJavaScript("window.dirty = false")
        // A page the user has not touched, whatever scripts of Vane's ran in it.
        for target in [try server.url("/next"), try server.url("/next", host: "localhost")] {
            try await show("/first", in: clean)
            try await show("/edit", in: clean)
            _ = try await clean.web.evaluateJavaScript("window.dirty = true")
            XCTAssertTrue(clean.canLeave { _ in XCTFail("answered twice") })
            clean.go(target)
            try await settle(clean, at: target)
        }
        XCTAssertEqual(asked.count, 0)
    }

    /// A window that is never ordered in, for real events.
    private func window(for tab: Tab) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        tab.web.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
        window.contentView?.addSubview(tab.web)
        return window
    }

    func testOnlyRealInputCountsAsTheUsers() async throws {
        let tab = try await open("/edit"), window = window(for: tab)
        defer { tab.web.removeFromSuperview() }
        func press(_ flags: NSEvent.ModifierFlags) throws {
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13))
            tab.web.keyDown(with: key)
        }
        _ = try await tab.web.evaluateJavaScript("""
            window.keys = 0; addEventListener('keydown', () => { window.keys++; });
            const field = document.body.appendChild(document.createElement('input'));
            field.value = 'draft'; field.dispatchEvent(new Event('input', {bubbles: true}));
            field.dispatchEvent(new KeyboardEvent('keydown', {bubbles: true}));
            """)
        try press(.command)
        try await compatibilityWait { try await tab.web.evaluateJavaScript("window.keys") as? Int == 2 }
        XCTAssertFalse(tab.touched, "the page's own events, and a shortcut")
        try press([])
        try await compatibilityWait { tab.touched }
        try await show("/first", in: tab)
        XCTAssertFalse(tab.touched, "another document")
    }

    /// WebKit answers for a page with no leave handler of its own without asking its frames.
    func testAnEditorInAFrameIsAskedToo() async throws {
        let tab = try await open("/framed")
        try await compatibilityWait { tab.web.title == "Framed" }
        _ = try await tab.web.evaluateJavaScript("frames[0].dirty = true")
        tab.touched = true
        XCTAssertTrue(tab.canLeave { _ in XCTFail("answered twice") }, "the user was never in the frame")
        tab.touched = false
        let window = window(for: tab)
        defer { tab.web.removeFromSuperview() }
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: 100, y: 320), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { tab.web.mouseDown(with: click) } else { tab.web.mouseUp(with: click) }
        }
        try await compatibilityWait { tab.touched }
        store.archive(tab.id)
        try await compatibilityWait { self.asked.count == 1 }
        XCTAssertEqual(store.tabs.map(\.id), [tab.id])
    }

    func testAPageWithUnsavedWorkIsNotUnloaded() async throws {
        let draft = try await open("/edit", dirty: true), clean = try await open("/edit", dirty: true)
        _ = try await clean.web.evaluateJavaScript("window.dirty = false")
        store.current = try await open("/first").id
        let previous = Prefs.suspendTabs
        Prefs.suspendTabs = true
        defer { Prefs.suspendTabs = previous }
        for tab in [draft, clean] {
            tab.lastActive = .now - 60   // idle, and not long enough for the app's own sweep to archive it
            await Suspension.suspendIfEligible(tab, underPressure: true, draftCheck: { _ in false })
        }
        XCTAssertEqual([draft.suspended, clean.suspended], [false, true])
        // One that has not said, as after a long sleep, is not taken to have nothing.
        draft.lastActive = .now
        _ = try await draft.web.evaluateJavaScript("window.dirty = false; window.busy = 1500")
        Tab.leaveLimit = .milliseconds(100)
        let alone = await draft.canLeaveAlone()
        XCTAssertFalse(alone)
        XCTAssertEqual(asked.count, 0)
    }

    func testClosingAsksFirst() async throws {
        let draft = try await open("/edit", dirty: true), other = try await open("/first")
        store.archive(draft.id)
        try await compatibilityWait { self.asked.count == 1 }
        XCTAssertEqual(store.tabs.map(\.id), [draft.id, other.id])
        try await stillEditing(draft)
        store.archive(other.id)
        XCTAssertEqual(store.tabs.map(\.id), [draft.id], "nothing to ask: closed in the same turn")

        let second = try await open("/edit", dirty: true)
        asked = []; leave = true
        store.leaving(store.tabs) { [store] in store?.archiveToday([draft.id, second.id]) }
        try await compatibilityWait { self.store.tabs.isEmpty }
        XCTAssertEqual(asked, [["Draft", "Draft"]], "one question for all of them")
    }

    func testMovingSeveralTabsToASpaceAsksOnceAndStayMovesNone() async throws {
        let there = Space(name: "There", profileID: profile.id)
        XCTAssertTrue(ProfileManager.shared.saveSpaces([Space(name: "Here", profileID: profile.id), there], for: profile.id))
        let ids = [try await open("/first"), try await open("/edit", dirty: true), try await open("/edit", dirty: true)].map(\.id)
        func moved() -> [URL] { ProfileManager.shared.spaces(for: profile.id).first { $0.id == there.id }?.tabURLs ?? [] }
        store.moveTabs(ids, toSpace: there.id, as: .today)
        try await compatibilityWait { self.asked.count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.tabs.map(\.id), ids)
        XCTAssertEqual(moved(), [])

        leave = true
        store.moveTabs(ids, toSpace: there.id, as: .today)
        try await compatibilityWait { self.store.tabs.isEmpty }
        XCTAssertEqual(asked, [["Draft", "Draft"], ["Draft", "Draft"]], "one question for the run, each time")
        XCTAssertEqual(moved().map(\.path), ["/first", "/edit"], "one address is one saved row")
    }

    func testGivingASpaceAnotherProfileAsksFirst() async throws {
        let here = Space(name: "Here", profileID: profile.id)
        XCTAssertTrue(ProfileManager.shared.saveSpaces([here], for: profile.id))
        store.switchTo(space: here)
        let draft = try await open("/edit", dirty: true)
        let move = SpaceToolsHooks.moveSpaceAsync
        defer { SpaceToolsHooks.moveSpaceAsync = move }
        var moves = 0
        SpaceToolsHooks.moveSpaceAsync = { _, _, _ in moves += 1 }
        await moveSpaceAsync(here, to: profile, from: store)
        XCTAssertEqual(asked.count, 0, "it is in that one already")
        await moveSpaceAsync(here, to: Profile(name: "Other"), from: store)
        XCTAssertEqual(asked, [["Draft"]])
        XCTAssertEqual(moves, 0)
        try await stillEditing(draft)
        leave = true
        await moveSpaceAsync(here, to: Profile(name: "Other"), from: store)
        XCTAssertEqual(moves, 1)
    }

    func testTheErrorPageOfTheNavigationAgreedToDoesNotAskAgain() async throws {
        let draft = try await open("/edit", dirty: true)
        leave = true
        draft.go(URL(string: "http://127.0.0.1:2/")!)   // nothing listens there
        try await compatibilityWait { draft.displayingNavigationError && !draft.web.isLoading }
        XCTAssertEqual(asked.count, 1)
        XCTAssertFalse(draft.leaveAgreed, "it was for that one navigation")
    }

    func testASecondCloseWhileThePageIsAskedDoesNotTakeThePinToo() async throws {
        let draft = try await open("/edit", dirty: true)
        store.move(draft.id, to: .pinned)
        leave = true
        store.archive(draft.id)
        store.archive(draft.id)
        try await compatibilityWait { draft.existingWeb == nil }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.tabs.map(\.kind), [.pinned])
        XCTAssertEqual(asked.count, 1)
    }

    func testAutoArchiveLeavesAPageWithUnsavedWork() async throws {
        let draft = try await open("/edit", dirty: true), clean = try await open("/edit", dirty: true)
        _ = try await clean.web.evaluateJavaScript("window.dirty = false")
        let other = try await open("/first")
        store.current = other.id
        let day: TimeInterval = 86_400
        store.archiveIdleToday(now: .now + 2 * day, after: day)
        try await compatibilityWait { !self.store.tabs.contains { $0 === clean } }
        XCTAssertEqual(store.tabs.map(\.id), [draft.id, other.id])
        XCTAssertEqual(asked.count, 0)
        let asks = try await draft.web.evaluateJavaScript("window.asks") as? Int
        XCTAssertEqual(asks, 1, "not again for each page that goes")
        store.archiveIdleToday(now: .now + 2 * day, after: day)
        try await Task.sleep(for: .milliseconds(100))
        let later = try await draft.web.evaluateJavaScript("window.asks") as? Int
        XCTAssertEqual(later, 1, "nor every minute")
    }

    func testAPageSlowToAnswerIsStillHeardAndNeverClosesItself() async throws {
        let slow = try await open("/edit", dirty: true)
        _ = try await slow.web.evaluateJavaScript("window.busy = 200")   // WebKit gives it 50 ms
        store.archive(slow.id)
        try await compatibilityWait { self.asked.count == 1 }
        // One that runs out of time is let go, and what WebKit says after that is only late.
        Tab.leaveLimit = .milliseconds(100)
        _ = try await slow.web.evaluateJavaScript("window.busy = 1500")
        var answers: [Bool] = []
        XCTAssertFalse(slow.canLeave { answers.append($0) })
        try await compatibilityWait { !answers.isEmpty }
        XCTAssertEqual(answers, [false])
        _ = try await slow.web.evaluateJavaScript("1")   // it is through with its handlers
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(store.tabs.map(\.id), [slow.id], "nobody closed it")
        XCTAssertEqual(asked.count, 1)
    }

    func testTheAnswerIsForTheNewestNavigation() async throws {
        let draft = try await open("/edit", dirty: true)
        var answer: (@MainActor (Bool) -> Void)?
        var asks = 0
        ToolsHooks.askToLeave = { _, _, _, done in asks += 1; answer = done }
        draft.go(try server.url("/first"))
        try await compatibilityWait { answer != nil }
        var arrived = false
        draft.navigationStageObserver = { if $0.stage == "action-received" { arrived = true } }
        draft.go(try server.url("/next", host: "localhost"))
        try await compatibilityWait { arrived }
        answer?(true)
        try await settle(draft, at: try server.url("/next", host: "localhost"))
        XCTAssertEqual(asks, 1)
        XCTAssertFalse(draft.leaveAgreed)
    }

    func testABoardTakesThePlaceOfAPageThatAgrees() async throws {
        let page = try await open("/edit", dirty: true)
        let board = EaselAddress.url(UUID())
        page.go(board)
        try await compatibilityWait { self.asked.count == 1 }
        try await stillEditing(page)
        _ = try await page.web.evaluateJavaScript("window.dirty = false")
        page.go(board)
        try await compatibilityWait { page.easelSession != nil }
        XCTAssertEqual(asked.count, 1)
        XCTAssertFalse(page.leaveAgreed)
    }

    func testStayingWhenAFileIsOpenedKeepsThePagesName() async throws {
        let page = try await open("/edit", dirty: true)
        page.go(URL(fileURLWithPath: "/tmp/Other.txt"))
        try await compatibilityWait { self.asked.count == 1 }
        XCTAssertEqual(asked, [["Draft"]], "the page being left, not the file")
        try await stillEditing(page)
        XCTAssertEqual(page.title, "Draft")
    }

    func testQuittingAsksFirstAndStayingCancelsIt() async throws {
        _ = try await open("/edit", dirty: true)
        var replies: [Bool] = []
        let lifecycle = AppLifecycle(terminationReply: { replies.append($1) })
        XCTAssertEqual(lifecycle.applicationShouldTerminate(NSApp), .terminateLater)
        XCTAssertTrue(lifecycle.quitInProgress)
        XCTAssertEqual(lifecycle.applicationShouldTerminate(NSApp), .terminateCancel, "already asking")
        try await compatibilityWait { !replies.isEmpty }
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(asked.count, 1)
        XCTAssertFalse(lifecycle.quitInProgress)
    }

    func testTheQuestionNamesWhatItMay() {
        XCTAssertEqual(PageDialogSheets.leaveText(["Draft"]), "Changes you made on “Draft” may not be saved.")
        XCTAssertEqual(PageDialogSheets.leaveText([nil]), "Changes you made may not be saved.")
        XCTAssertEqual(PageDialogSheets.leaveText(["A", nil]), "Changes you made on “A” and 1 more may not be saved.")
        XCTAssertEqual(PageDialogSheets.leaveText(["A", "B", "C", "D", "E", "F"]),
                       "Changes you made on “A”, “B”, “C”, “D”, and 2 more may not be saved.")
    }

    /// Little Vane's and a Peek's ⌘O: the tab itself, so nothing on the page has to be asked
    /// about, and a private page keeps its cookies.
    func testAFloatingPageBecomesATabWithoutLoadingAgain() async throws {
        for isPrivate in [false, true] {
            let profileID: UUID = isPrivate ? Profile.incognito.id : profile.id
            let floating = LittleArc.floatingStore(nil, profileID: profileID, isPrivate: isPrivate)
            let target = TabStore(isPrivate: isPrivate, profileID: profileID, session: [])
            defer { TabStore.all.removeAll { $0 === floating || $0 === target } }
            let opener = target.newBlankTab()
            let tab = floating.active ?? floating.newBlankTab()
            try await show("/edit", in: tab, dirty: true)
            let web = try XCTUnwrap(tab.existingWeb)
            XCTAssertTrue(LittleArc.give(from: floating, to: target, beside: opener.id, saying: "") === tab)
            floating.tabs.forEach { $0.tearDown() }     // its window closing
            XCTAssertEqual(target.tabs.map(\.id), [opener.id, tab.id])
            XCTAssertEqual(target.current, tab.id)
            XCTAssertTrue(tab.existingWeb === web)
            let kept = try await web.evaluateJavaScript("window.dirty && window.kept") as? Int
            XCTAssertEqual(kept, 1)
            if isPrivate { XCTAssertNil(LittleArc.give(from: target, to: store, saying: ""), "another kind of window") }
            target.tabs.forEach { $0.tearDown() }
        }
        XCTAssertEqual(asked.count, 0)
    }
}
