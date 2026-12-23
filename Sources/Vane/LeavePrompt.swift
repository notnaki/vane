import AppKit
import WebKit

/// "Leave this page?": a page with unsaved work says so (`beforeunload`), and is asked before
/// it is navigated away from, closed, or lost with its window or a quit. WebKit only asks by
/// itself for a navigation that stays in the page's process, so a link to another site, and
/// every close, dropped the work without a word.
///
/// Costs nothing for a page with no leave handler: WebKit answers for it on the spot. The
/// sheet is VaneTools' `PageDialogSheets`.
@MainActor package enum LeavePrompt {
    /// True when every one of `pages` can go now. Otherwise false, and `answer` hears on a
    /// later turn whether they may: none objected after all, or the user let them go.
    package static func clear(_ pages: [Tab], _ answer: @escaping @MainActor (Bool) -> Void) -> Bool {
        var waiting = 0
        var objecting: [Tab] = []
        for tab in pages where !tab.canLeave({ objects in
            if objects { objecting.append(tab) }
            waiting -= 1
            guard waiting == 0 else { return }
            objecting.removeAll { $0.existingWeb == nil }   // gone meanwhile
            if objecting.isEmpty { answer(true) } else { ask(objecting, answer) }
        }) { waiting += 1 }
        return waiting == 0
    }

    private static func ask(_ pages: [Tab], _ answer: @escaping @MainActor (Bool) -> Void) {
        // Bringing up a page of another profile closes a Peek, so one that objects is the page shown.
        let peeked = Peek.live?.store.tabs ?? []
        let pages = pages.filter { page in peeked.contains { $0 === page } }
            + pages.filter { page in !peeked.contains { $0 === page } }
        // A private page is named only over its own window, and a locked one nowhere.
        let names = pages.map { page -> String? in
            guard page.isPrivate == pages[0].isPrivate, store(of: page)?.isTabLocked(page.id) != true else { return nil }
            return TidyTitles.title(for: page)
        }
        // The question brings its page up. What was there before comes back once it may go.
        let window = store(of: pages[0]).flatMap { $0.window ?? $0.parkedIn }
        let showing = TabStore.all.first { window != nil && $0.window === window }, before = showing?.active
        ToolsHooks.askToLeave(pages[0], names, false) { leave in
            if leave, let showing, let before, showing.window == nil || showing.active !== before {
                Windows.reveal(before, in: showing)
            }
            answer(leave)
        }
    }

    /// The window a page is asked about in: the one in use, else the one drawing it.
    private static func store(of page: Tab) -> TabStore? {
        let owners = TabStore.all.filter { $0.everyTab.contains { $0 === page } }
        return owners.first { $0.window?.isKeyWindow == true } ?? owners.first { $0.windowID == page.presentationOwner }
            ?? owners.first { $0.window != nil } ?? owners.first
    }

    /// Puts the page asked about on screen, behind the question, wherever it is. Its window,
    /// or nil when it has none.
    package static func bringForward(_ page: Tab) -> NSWindow? {
        let store = store(of: page)
        guard let window = store.flatMap({ $0.window ?? $0.parkedIn })
            ?? WebsitePopupWindow.live.first(where: { $0.tab === page })?.window else { return nil }
        if !NSApp.isActive { NSApp.activate() }
        if window.isMiniaturized { window.deminiaturize(nil) }
        if let store, store.window == nil || store.current != page.id, !store.isTabLocked(page.id) {
            Windows.reveal(page, in: store)
        }
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// The pages that go when `window` does: every Space and profile it is holding, and a Peek
    /// over it, less what another window still has.
    static func pages(in window: NSWindow?) -> [Tab] {
        guard let window else { return [] }
        var going = TabStore.all.filter { $0.window === window || $0.parkedIn === window }
        if let peek = Peek.live, peek.parent.window === window { going.append(peek.store) }
        let kept = Set(TabStore.all.filter { store in !going.contains { $0 === store } }
            .flatMap(\.everyTab).map(ObjectIdentifier.init))
        return unique(going.flatMap(\.everyTab)).filter { !kept.contains(ObjectIdentifier($0)) }
    }

    /// Every page a quit takes down.
    static var everyPage: [Tab] { unique(TabStore.all.flatMap(\.everyTab) + WebsitePopupWindow.live.map(\.tab)) }

    static func unique(_ pages: [Tab]) -> [Tab] {
        var seen = Set<ObjectIdentifier>()
        return pages.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// `windowShouldClose` for a window of tabs: true when nothing in it objects. Otherwise the
    /// window closes by itself once the user lets the pages go.
    static func closes(_ window: NSWindow) -> Bool {
        clear(pages(in: window)) { [weak window] leave in if leave { window?.close() } }
    }
}

extension TabStore {
    /// Runs `go` once none of `pages` has unsaved work, or the user lets it go. In this turn,
    /// unless there is a page to ask.
    package func leaving(_ pages: [Tab], _ go: @escaping @MainActor () -> Void) {
        let loaded = pages.filter { $0.existingWeb != nil }
        // Late, and all gone already: a second ⌘W while the first one's question was out. A
        // pinned tab would lose its pin to it.
        if LeavePrompt.clear(pages, { if $0, loaded.contains(where: { $0.existingWeb != nil }) { go() } }) { go() }
    }

    package func leaving(_ ids: [Tab.ID], _ go: @escaping @MainActor () -> Void) {
        leaving(everyTab.filter { ids.contains($0.id) }, go)
    }

    /// `leaving`, for a caller that waits.
    func leaves(_ ids: [Tab.ID]) async -> Bool {
        let pages = everyTab.filter { ids.contains($0.id) }
        return await withCheckedContinuation { waiting in
            if LeavePrompt.clear(pages, { waiting.resume(returning: $0) }) { waiting.resume(returning: true) }
        }
    }

    /// Those of `ids` whose page loads again when moved to `space`: they are asked as a close is.
    func reloading(_ ids: [Tab.ID], movedTo space: UUID, as kind: TabKind) -> [Tab.ID] {
        tabs.filter { ids.contains($0.id) && !SharedTabs.keepsPage($0, from: self, to: space, as: kind) }.map(\.id)
    }

    /// Whether closing `tab` here takes its page down: a pinned pane, or a favourite another
    /// window is showing, stays loaded, unless the close is what sends it back to its home page.
    func closingDrops(_ tab: Tab, asPane: Bool = false) -> Bool {
        !tab.stays || !(TabRowGlyph.isPane(inSplit: split(containing: tab.id) != nil, forced: asPane)
                        || shownInAnotherWindow(tab.id) && tab.atHome)
    }
}

/// One page being asked whether it can be left.
struct LeaveCheck {
    let id = UUID()
    var answers: [@MainActor (_ objects: Bool) -> Void]
}

/// A navigation waiting to hear whether it may take the page's place.
@MainActor final class LeaveRequest {
    var answer: @MainActor (_ leave: Bool) -> Void
    init(_ answer: @escaping @MainActor (_ leave: Bool) -> Void) { self.answer = answer }
}

extension Tab {
    /// How long a page has to answer. Tests raise it: a loaded machine is not a hung page.
    static var leaveLimit = Duration.seconds(1)

    /// Asks the page's leave handlers, showing nothing. True when it has none, or no page.
    /// Otherwise `answer` hears on a later turn whether it objected; a page nobody has clicked
    /// or typed in cannot (WebKit's rule, and every browser's).
    package func canLeave(_ answer: @escaping @MainActor (_ objects: Bool) -> Void) -> Bool {
        guard let w = existingWeb, !tornDown, !suspended else { return true }
        if leaveCheck != nil { leaveCheck?.answers.append(answer); return false }
        let check = LeaveCheck(answers: [answer]), id = check.id
        leaveCheck = check
        if tryClose(w) { leaveCheck = nil; return true }
        // For a page whose process dies meanwhile, or that never answers.
        Task { [weak self] in
            try? await Task.sleep(for: Self.leaveLimit)
            if self?.leaveCheck?.id == id { self?.leaveChecked(objects: false, heard: false) }
        }
        return false
    }

    /// What Safari closes a tab with: the handlers run, then WebKit asks through
    /// `runBeforeUnloadConfirmPanel` or calls `webViewDidClose`. The page stays, though WebKit
    /// forgets what ⌘Z would undo in it. True when there is nothing to ask.
    private func tryClose(_ w: WKWebView) -> Bool {
        let ask = NSSelectorFromString("_tryClose")
        guard w.responds(to: ask) else { return true }
        typealias TryClose = @convention(c) (WKWebView, Selector) -> Bool
        closeAskedAt = .now
        guard unsafeBitCast(w.method(for: ask), to: TryClose.self)(w, ask) else { return false }
        closeAskedAt = nil
        return true
    }

    /// WebKit says the page can go. It says the same of one too busy to answer within 50 ms,
    /// so that one is asked again, until its time is up. Once it is, or the page has objected,
    /// what WebKit says is only late: the page is not closing itself.
    func leaveAllowed(askedAt: ContinuousClock.Instant) {
        closeAskedAt = nil
        guard let check = leaveCheck, .now - askedAt > .milliseconds(45) else { return leaveChecked(objects: false) }
        Task { @MainActor [weak self] in
            guard let self, leaveCheck?.id == check.id, let w = existingWeb else { return }
            if tryClose(w) { leaveChecked(objects: false) }
        }
    }

    /// On a later turn: WebKit is inside this page's own delegate call, and the answer may
    /// close the tab. `heard`: the page answered, rather than running out of time.
    func leaveChecked(objects: Bool, heard: Bool = true) {
        guard let check = leaveCheck else { return }
        leaveCheck = nil
        leaveHeard = heard
        if objects { objectedAt = .now }
        Task { @MainActor in for answer in check.answers { answer(objects) } }
    }

    /// The document on screen is about to be replaced. False means wait: `answer` hears later.
    /// A page out of sight that moves on by itself is not asked about, only one the user sees.
    func canNavigateAway(_ answer: @escaping @MainActor (_ leave: Bool) -> Void) -> Bool {
        guard !leaveAgreed, !displayingNavigationError, existingWeb?.isOutOfSight == false else { return true }
        // One question at a time, and its answer is for the newest navigation: that one has
        // already taken the place of the one before it.
        if let leaving {
            let older = leaving.answer
            leaving.answer = answer
            older(false)
            return false
        }
        let request = LeaveRequest(answer)
        // `heard`: the page or the user said so, and the same page is not asked twice.
        let settle: @MainActor (_ leave: Bool, _ heard: Bool) -> Void = { [weak self] leave, heard in
            if let self, self.leaving === request {   // else its page is gone
                self.leaving = nil
                if leave { leaveAgreed = heard } else { objectedAt = .now }
            }
            request.answer(leave)
        }
        leaving = request
        guard canLeave({ [weak self] objects in
            guard objects, let self else { return settle(true, self?.leaveHeard == true) }
            askToNavigateAway { settle($0, true) }
        }) else { return false }
        leaving = nil
        return true
    }

    private func askToNavigateAway(_ answer: @escaping @MainActor (Bool) -> Void) {
        ToolsHooks.askToLeave(self, [TidyTitles.title(for: self)], true, answer)
    }

    /// WebKit's own question, on its way to a navigation inside the page's process.
    @objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func beforeUnload(_ w: WKWebView, message: String, frame: WKFrameInfo,
                      completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard w === existingWeb, !tornDown else { completionHandler(true); return }
        if leaveCheck != nil {
            completionHandler(false)
            leaveChecked(objects: true)
            // WebKit may still say "close" until it hears that. Later, it is the page closing itself.
            let asked = closeAskedAt
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                if self?.closeAskedAt == asked { self?.closeAskedAt = nil }
            }
            return
        }
        // Already asked (`canNavigateAway`), or nobody is looking.
        guard !leaveAgreed, !w.isOutOfSight else { completionHandler(true); return }
        // Going back, WebKit asks even after the policy refused it, when nothing is leaving.
        // So can a busy page asked twice (`leaveAllowed`).
        if let objectedAt, .now - objectedAt < .seconds(1) { completionHandler(false); return }
        askToNavigateAway { [weak w] leave in
            completionHandler(leave)
            // WebKit leaves the refused load half shown (its url, a progress of 0.1).
            if !leave { w?.stopLoading() }
        }
    }
}
