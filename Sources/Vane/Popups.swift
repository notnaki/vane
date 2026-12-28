import AppKit
import WebKit

/// Where a window a page asked for actually goes — and, next door in Engine.swift, what it
/// is made of.
///
/// `window.open` and `target=_blank` have always meant two different things on the web. One
/// is "another page, please": the link that opens a tab. The other is the sign-in popup — a
/// small window with no chrome that talks back to the page that opened it over
/// `window.opener` and closes itself when it is done. Vane answers the first with a tab beside
/// the opener and the second with a temporary website window, distinct from Little Vane.
///
/// The half that matters most is not here: a popup's web view has to be built from the
/// `WKWebViewConfiguration` WebKit hands the delegate, because that configuration is the
/// only thing that links the popup to its opener. Vane used to ignore it and open a plain
/// tab on the popup's url instead, which cost the popup its `window.opener` — so every
/// "Sign in with Google" completed in a window that had nobody to hand the credential back
/// to — left a popup opened as `about:blank` and written into afterwards showing a blank
/// page, and made `window.close()` a no-op. See `Tab.init(popup:isPrivate:profileID:)`.
package enum Popup {
    /// The two shapes a popup can take.
    package enum Placement: Equatable, Sendable {
        /// A tab beside the opener. `focus` false leaves the user where they were.
        case tab(focus: Bool)
        /// A temporary website dialog, outside the sidebar and session.
        case window
    }

    /// The whole decision, as a pure function of what the page asked for. `nonisolated` so
    /// `selfcheck --pure` can prove the table without a window server.
    ///
    /// A size is the tell. A page that asks for 451×600 has drawn a sign-in sheet and wants
    /// a window the shape of one; a page that asks for nothing wants a page, which in Arc is
    /// a tab. `toolbars` is the older way of saying the same thing — `window.open(u, n,
    /// 'toolbar=no')` — and a page that says it means it whatever size it named.
    ///
    /// Without a gesture behind it, nothing floats and nothing takes the focus: a window put
    /// in front of the user by a page they were only reading is the whole reason popup
    /// blockers exist. `createWebViewWith` blocks those before they get here unless the
    /// site's Pop-ups answer is Allow, which passes a gesture; the row stays as the floor.
    ///
    /// `background` is ⌘ held on a `target=_blank` link, which asks for a tab behind this
    /// one and gets exactly that whatever size the page named — a dialog in front of
    /// you is the one thing a ⌘-click is a request *not* to do. `decidePolicyFor` catches
    /// the ordinary ⌘-click before WebKit ever asks for a window, so this is the belt to
    /// that brace.
    package nonisolated static func placement(width: Double?, height: Double?, toolbars: Bool?,
                                      userInitiated: Bool, background: Bool = false) -> Placement {
        guard userInitiated, !background else { return .tab(focus: false) }
        if toolbars == false { return .window }
        if let width, let height,
           width <= Double(Look.popupWidth), height <= Double(Look.popupHeight) { return .window }
        return .tab(focus: true)
    }

    /// The same, over WebKit's own answer. `WKWindowFeatures` leaves every field nil for a
    /// `window.open` with no third argument and for `target=_blank`, which is exactly the
    /// "no size asked for" row.
    @MainActor static func placement(features: WKWindowFeatures, userInitiated: Bool,
                                     background: Bool = false) -> Placement {
        placement(width: features.width?.doubleValue, height: features.height?.doubleValue,
                  toolbars: features.toolbarsVisibility?.boolValue,
                  userInitiated: userInitiated, background: background)
    }

    /// Whether WebKit can tell Vane if a gesture is behind a popup. Only then do tabs let
    /// every `window.open` reach the delegate (`javaScriptCanOpenWindowsAutomatically`), so
    /// a blocked one can be offered back from a toast instead of vanishing in WebKit.
    ///
    /// ponytail: if the accessor is ever renamed this is false, and WebKit goes back to
    /// refusing gesture-less popups itself, silently — Vane as it was, never unblocked.
    package nonisolated static let readsGesture =
        WKNavigationAction.instancesRespond(to: NSSelectorFromString("_isUserInitiated"))

    /// Whether something the user did is behind this popup.
    ///
    /// It reads WebKit's own flag through the one SPI accessor there is, guarded the way
    /// `_close` and `developerExtrasEnabled` are. With no accessor it answers "yes", which
    /// is safe only because `readsGesture` is then false and WebKit is the gate.
    ///
    /// The accessor is called through its own IMP, never through KVC. `WKNavigationAction`
    /// declares the property `getter=_isUserInitiated`, and key-value coding looks for
    /// `getKey`, `key`, `isKey` and `_key` — never `_isKey` — so `value(forKey: "userInitiated")`
    /// found nothing and raised `NSUnknownKeyException`, an Objective-C exception and so
    /// uncatchable from Swift: every popup was a crash. Asking the object for the selector
    /// and calling it is all KVC was ever standing in for here, and it cannot raise.
    ///
    /// Typed `NSObject` rather than `WKNavigationAction` for one reason: the only thing this
    /// asks of its argument is a selector, and `check()` needs a plain object that does *not*
    /// answer to it to drive the branch that comes back "yes" with no SPI at all.
    /// WebKit can report a gesture for every `window.open` in one click handler, so a page
    /// could open a stack of windows off a single click. The first one per input counts as
    /// the user's; the rest fall to the site's Pop-ups answer, as Chrome does. An input stamp
    /// of zero (no input seen yet) is unknown and never consumed.
    nonisolated static func firstForInput(_ gesture: Bool, input: TimeInterval, last: inout TimeInterval?) -> Bool {
        guard gesture, input != 0 else { return gesture }
        if last == input { return false }
        last = input
        return true
    }

    package nonisolated static func userInitiated(_ action: NSObject) -> Bool {
        typealias Getter = @convention(c) (AnyObject, Selector) -> Bool
        let sel = NSSelectorFromString("_isUserInitiated")
        guard action.responds(to: sel), let imp = action.method(for: sel) else { return true }
        return unsafeBitCast(imp, to: Getter.self)(action, sel)
    }

    /// Set for the one synchronous `onPopup` call of a pop-up no click opened (a site's
    /// Allow): a window opens in front but does not take the keyboard. A tab is still
    /// selected — that moves no keyboard focus out of the address bar or a sheet.
    @MainActor static var quiet = false
    /// Set for the one synchronous `onPopup` call of a `target=_blank` link the user
    /// clicked: that is an ordinary tab, not a sign-in or compose page tied to its opener.
    @MainActor static var linkClick = false
    /// Set for the one synchronous `onPopup` call of a pop-up from a site that may manage
    /// windows: the top left corner it asked for, in screen coordinates. See `Tab.popupSpot`.
    @MainActor static var spot: NSPoint?

    /// A window of `size` with its top left corner at `spot`, moved and cut to stay inside `area`.
    nonisolated static func frame(size: NSSize, at spot: NSPoint, in area: NSRect) -> NSRect {
        let width = min(size.width, area.width), height = min(size.height, area.height)
        return NSRect(x: min(max(spot.x, area.minX), area.maxX - width),
                      y: min(max(spot.y - height, area.minY), area.maxY - height), width: width, height: height)
    }

    /// Keep the placement's focus intent when a floating opener has no tab strip.
    package nonisolated static func takesFocus(_ placement: Placement) -> Bool {
        switch placement {
        case .window: true
        case .tab(let focus): focus
        }
    }
}

// MARK: - Where the popup lands

extension Tab {
    /// `popup.focus()`, and a link or `window.open` that names a window already open: WebKit leaves
    /// bringing the page forward to the browser. Only for the page the user is in, about one it
    /// opened, was opened by or was opened with, once for each click or key. ⌘ asks for a tab behind.
    @objc(_focusWebView:)
    func focusWebView(_ w: WKWebView) {
        guard w === existingWeb, !tornDown, !suspended, !isPictureInPictureWindow,
              !AutoDownloads.lastInputOpensElsewhere,
              let front = NSApp.keyWindow?.firstResponder as? WKWebView,
              let asking = LeavePrompt.everyPage.first(where: { $0.existingWeb === front }),
              asking === extensionParent || asking.extensionParent === self
                || asking.extensionParent != nil && asking.extensionParent === extensionParent,
              asking.hasRecentUserInput, !asking.isPictureInPictureWindow,
              Popup.firstForInput(true, input: AutoDownloads.lastInput, last: &asking.popupInput) else { return }
        _ = LeavePrompt.bringForward(self)
    }

    /// Where the page put its pop-up (`left` and `top` count from the main display's top left
    /// corner), if the user lets the site manage windows. Any other site's opens in the middle
    /// of its opener's display, so a page can't put one over something.
    func popupSpot(_ features: WKWindowFeatures, from source: WKFrameInfo) -> NSPoint? {
        let origin = source.securityOrigin
        guard source.isMainFrame, let left = features.x?.doubleValue, let top = features.y?.doubleValue, left.isFinite, top.isFinite,
              let main = NSScreen.screens.first,
              let scope = SitePermissions.Scope(scheme: origin.protocol, host: origin.host, port: origin.port, profileID: profileID,
                                                privateTabID: isPrivate ? id : nil),
              SitePermissions.effective(scope: scope, type: .windowManagement, tabID: id) == true else { return nil }
        return NSPoint(x: left, y: main.frame.maxY - top)
    }
}

extension TabStore {
    /// WebKit is asking this window for a page to put a popup in. It gets a real one, in a
    /// window this decides — and never nil, which is what "the popup was silently dropped"
    /// looks like from the page's side.
    ///
    /// The tab is built first and placed afterwards, because it is the *web view* WebKit
    /// wants back and the placement only decides which window ends up drawing it.
    ///
    /// Out of a Little Vane or a Peek every popup floats, whatever it asked for: there is no
    /// sidebar to put a tab beside, and a page that escaped from a floating window into the
    /// window behind it is not what the user clicked. It floats where the placement said it
    /// should go, though — `Popup.takesFocus` — so a ⌘-click or a gesture-less popup inside
    /// a Little Vane opens *behind* it rather than jumping in front of the page being read.
    func popup(_ cfg: WKWebViewConfiguration, placement: Popup.Placement,
               opener: Tab.ID?, parent: Tab? = nil, features: WKWindowFeatures? = nil) -> WKWebView {
        let tab = Tab(popup: cfg, isPrivate: isPrivate, profileID: profileID)
        tab.extensionParent = parent ?? everyTab.first { $0.id == opener }
        // Only a script's pop-up goes when its opener's folder locks; a clicked link's tab is the user's.
        tab.popupRoot = Popup.linkClick ? nil : everyTab.first { $0.id == opener }?.popupRoot ?? opener
        switch placement {
        case .tab(let focus) where !isLittle:
            if !adoptHidden(tab, opener: opener) { adoptBeside(tab, opener: opener, focus: focus) }
        default:
            let controller = WebsitePopupWindow.open(tab, origin: self, opener: opener, features: features,
                                                     focus: Popup.takesFocus(placement) && !Popup.quiet)
            if Popup.quiet, Popup.takesFocus(placement) { controller.window?.orderFront(nil) }
        }
        return tab.web
    }

    /// Opened by a page in a Space behind this window: it joins that Space, and what is on
    /// screen stays.
    private func adoptHidden(_ tab: Tab, opener: Tab.ID?) -> Bool {
        guard let opener, let space = space(stashing: opener) else { return false }
        // Another window shows that Space: its row is the real one, and reaches the copies.
        if sharesTabs, let live = TabStore.all.first(where: {
            $0 !== self && $0.sharesTabs && $0.profileID == profileID && $0.currentSpaceID == space
        }) {
            live.adoptBeside(tab, opener: opener, focus: false)
            return true
        }
        wire(tab)
        tab.kind = .today
        tab.sharedSpaceID = space
        // Every window keeping this Space, or its copy would be saved over the new tab.
        for store in TabStore.all where store.profileID == profileID
            && store.stashes[space]?.tabs.contains(where: { $0.id == opener }) == true {
            store.stashes[space]?.insert(tab, beside: opener)
        }
        writeStash(space)
        axAnnounce("Opened in a background tab.")
        extensions.sync()
        return true
    }

    /// A page the `vane` tool opens in the background of a Space no window shows: it joins that
    /// Space behind this window, and what is on screen stays. Nil when no window keeps the Space
    /// as it is on disk, unless it is empty, which takes no reading, or when one put away behind
    /// another profile was left in it: that one's rows are what is written down.
    package func openHidden(_ url: URL, in space: Space) -> Tab? {
        guard space.profileID == profileID, sharesTabs,
              !TabStore.all.contains(where: { $0.sharesTabs && $0.profileID == profileID && $0.currentSpaceID == space.id }) else { return nil }
        SharedTabs.flush()
        let saved = fingerprint(of: space.id)
        func keepers() -> [TabStore] {
            TabStore.all.filter { $0.profileID == profileID && $0.stashes[space.id]?.fingerprint == saved }
        }
        if keepers().isEmpty, stashes[space.id] == nil, space.layout == nil, saved.isEmpty {
            stashes[space.id] = Stash(tabs: [], pins: Pins(), todayShape: Pins(), splits: [], fingerprint: saved)
        }
        let keeping = keepers()
        guard let owner = keeping.first(where: { $0 === self }) ?? keeping.first else { return nil }
        let tab = owner.makeBlankTab(as: .today)
        tab.sharedSpaceID = space.id
        tab.go(url)
        for store in keeping { store.stashes[space.id]?.append(tab) }
        owner.writeStash(space.id)
        extensions.sync()
        return tab
    }

    /// The `vane` tool closing a Today tab in a Space behind this window: as `close` does on the
    /// strip, it can be reopened.
    package func closeHidden(_ id: Tab.ID) -> Bool {
        guard let space = space(stashing: id), !isTabLocked(id),
              let tab = stashes[space]?.tabs.first(where: { $0.id == id }), !tab.stays else { return false }
        ClosedTabs.push(tab)
        closedByScript(id)
        return true
    }

    /// A tab that already exists, put into the strip beside `opener`. `newTabBeside` next
    /// door does the same for a tab this window makes itself; a popup's is WebKit's, so it
    /// can only be adopted.
    func adoptBeside(_ tab: Tab, opener: Tab.ID?, focus: Bool) {
        wire(tab)
        tab.kind = .today
        Motion.list {
            let dest = TabStore.insertionIndexBeside(
                current: tabs.firstIndex { $0.id == opener }, kinds: tabs.map(\.kind))
            tabs.insert(tab, at: min(dest, tabs.count))
            // Today is drawn from its shape, so a row the shape has never heard of is a tab
            // the sidebar does not draw at all. `placeBeside` takes it in, beside its opener.
            placeBeside(tab.id, opener: opener)
        }
        if focus {
            current = tab.id
        } else {
            axAnnounce("Opened in a background tab.")
        }
        extensions.sync()
    }

    /// A popup that called `window.close()` on itself — the last thing every OAuth flow on
    /// the web does. It goes without a trace: not archived, and not pushed for Reopen Closed
    /// Tab either, because a sign-in window nobody chose to open is not a page anyone wants
    /// back. Nothing archives it because nothing routes through `archive`; nothing remembers
    /// it because `byScript` tells `close` not to — see `TabStore.remembersClosed`.
    ///
    /// A Little Vane is its one page, so closing that page closes the window, exactly as
    /// ⌘W does — see `closeOrArchive`.
    func closedByScript(_ id: Tab.ID) {
        if let stashed = space(stashing: id) {
            // A delayed download can become ready after its Space left the strip.
            // Remove it from that Space without switching or remembering a closed page.
            guard !isTabLocked(id), let tab = stashes[stashed]?.tabs.first(where: { $0.id == id }),
                  !tab.stays else { return }
            SharedTabs.remove(id, from: self)
            stashes[stashed]?.remove(id)?.tearDown()
            writeStash(stashed)
            extensions.sync()
        } else if isLittle, tabs.count <= 1, tabs.first?.id == id {
            // Not `performClose`, which asks the page: it was its own idea.
            if window is PeekWindow { Peek.close() } else { window?.close() }
        } else {
            close(id, byScript: tabs.first { $0.id == id }?.openedByScript ?? true)
        }
    }
}
