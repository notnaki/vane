import AppKit

extension Prefs {
    /// Arc's "Warn before quitting (⌘Q)", on and the same way round. ⌘Q sits next to ⌘W and
    /// a browser is where a slip costs the most; the warning is what a tab-full window is
    /// worth. Stored rather than defaulted so "off" is a real answer that survives a relaunch.
    static var warnBeforeQuit: Bool {
        get { UserDefaults.vane.object(forKey: "warnBeforeQuit") as? Bool ?? true }
        set { UserDefaults.vane.set(newValue, forKey: "warnBeforeQuit") }
    }
}
/// Arc's "Quit Arc?" — the question a stray ⌘Q gets, as pure decisions: which terminate is
/// a keystroke worth asking about, and which is a Dock Quit, a logout or a script that must
/// never be held up.
package enum QuitAsk {
    /// Exactly ⌘Q, and nothing else. ⇧⌘Q is the system's log-out chord and arrives here
    /// through the quit Apple Event it sends us; a terminate that carries any other keystroke
    /// (or none) is not the user's ⌘Q either. Pure: the two fields of the event that matter.
    /// `characters` is read only for a key-down: `charactersIgnoringModifiers` throws on any
    /// other event, and a throw inside `applicationShouldTerminate` makes AppKit exit on the
    /// spot — no saves, and no relaunch after the update toast's Restart, which is a click.
    package nonisolated static func isQuitChord(type: NSEvent.EventType, characters: @autoclosure () -> String?,
                                        flags: NSEvent.ModifierFlags) -> Bool {
        // Only the four modifiers a chord is made of: caps lock, the numeric-pad bit and the
        // fn bit ride along on ordinary keystrokes and say nothing about what was pressed.
        let chord: NSEvent.ModifierFlags = [.command, .shift, .control, .option]
        return type == .keyDown && characters()?.lowercased() == "q"
            && flags.intersection(chord) == .command
    }

    /// The Dock's Quit, a logout and `osascript … quit` all arrive as the core suite's
    /// `quit` Apple Event ('aevt'/'quit'). Pure: the two four-char codes.
    nonisolated static func isQuitAppleEvent(class eventClass: AEEventClass, id: AEEventID) -> Bool {
        eventClass == 0x6165_7674 && id == 0x7175_6974   // 'aevt', 'quit'
    }

    /// A quit event with a reason ('why?') is part of a logout, restart or shutdown. The
    /// Dock's Quit and a script send none.
    static func isLoggingOut(_ event: NSAppleEventDescriptor) -> Bool {
        event.attributeDescriptor(forKeyword: 0x7768_793F) != nil || event.paramDescriptor(forKeyword: 0x7768_793F) != nil
    }

    /// A keystroke counts only if it is the one being answered now — not one AppKit still
    /// reports as current because its keyUp never arrived. Both times are system uptime.
    nonisolated static func isFresh(_ eventTime: TimeInterval, now: TimeInterval) -> Bool {
        now - eventTime < 1
    }

    /// Whether a terminate request has to be refused before it is examined at all.
    ///
    /// The card is answered by `runModal`, so a second request arrives *inside* the first:
    /// AppKit still routes ⌘Q to `terminate:` during a modal session, and so do the Dock's
    /// Quit and a script. Every other way out of `applicationShouldTerminate` ends in
    /// `.terminateNow` — the Apple Event one quits behind the card, and a ⌘Q AppKit no
    /// longer calls fresh does too — and asking again nests a second modal loop on the very
    /// window the first one owns. While the question is up the only answer is the user's.
    nonisolated static func refuses(whileAsking: Bool) -> Bool { whileAsking }
}

/// Arrival order matters when Finder and external links arrive during recovery.
/// Keep ingress closed until main explicitly finishes migrations and initial restore.
@MainActor final class BootstrapIngressGate {
    private(set) var ready = true
    private var pending: [@MainActor () -> Void] = []
    func block() { ready = false }
    func submit(_ action: @escaping @MainActor () -> Void) {
        if ready { action() } else { pending.append(action) }
    }
    func complete() {
        ready = true
        let actions = pending; pending.removeAll()
        for action in actions { action() }
    }
}

/// What the Dock icon does.
///
/// Vane had no `NSApplicationDelegate` at all — `main.swift` is a bare bootstrap — so with
/// every window closed the app was still running and there was no way back into it: clicking
/// the Dock icon did nothing, and the Dock's own menu offered Quit and nothing else. ⌘N was
/// the only route, and only if a window happened to have focus to receive it.
///
/// A small delegate for application events. Everything else
/// `NSApplicationDelegate` can do is already done in `main.swift`, and moving it here would
/// be a refactor rather than a fix.
@MainActor package final class AppLifecycle: NSObject, NSApplicationDelegate {
    package static let shared = AppLifecycle()

    /// Vane › About Vane. The delegate is in the responder chain whatever window is key.
    @objc func showAboutVane(_ sender: Any?) { WindowsHooks.showAbout() }

    /// Edit › Find › Use Selection for Find. Not `performTextFinderAction:`, which a web view
    /// does not answer and which in a field sets a search text nothing in Vane reads.
    @objc func useSelectionForFind(_ sender: Any?) { Find.useSelection() }

    package func applicationWillTerminate(_ notification: Notification) {
        PasswordsHooks.clearClipboardOnTerminate()
        Blocker.closePrivateRules()
        WebNotifications.terminating()
    }

    private final class MinimizedWindow {
        weak var window: NSWindow?
        init(_ window: NSWindow) { self.window = window }
    }
    private var minimized: [MinimizedWindow] = []

    private let openURLs: @MainActor ([URL]) -> Void
    private let reopenAction: (@MainActor (NSApplication) -> Void)?
    private let openWindow: @MainActor (Bool) -> Void
    private let terminationReply: @MainActor (NSApplication, Bool) -> Void
    init(openURLs: @escaping @MainActor ([URL]) -> Void = { URLHandling.open($0) },
         reopenAction: (@MainActor (NSApplication) -> Void)? = nil,
         openWindow: @escaping @MainActor (Bool) -> Void = { Windows.open(isPrivate: $0) },
         terminationReply: @escaping @MainActor (NSApplication, Bool) -> Void = {
        $0.reply(toApplicationShouldTerminate: $1)
    }) {
        self.openURLs = openURLs; self.reopenAction = reopenAction; self.openWindow = openWindow
        self.terminationReply = terminationReply
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didMiniaturize(_:)),
                           name: NSWindow.didMiniaturizeNotification, object: nil)
        for name in [NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(forgetMinimized(_:)), name: name, object: nil)
        }
    }

    @objc private func didMiniaturize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, !(window is NSPanel) else { return }
        forgetMinimized(notification)
        minimized.append(MinimizedWindow(window))
    }

    @objc private func forgetMinimized(_ notification: Notification) {
        let window = notification.object as? NSWindow
        minimized.removeAll { $0.window == nil || $0.window === window }
    }

    /// AppKit's `flag` includes windows in the Dock. Check the actual windows instead;
    /// floating panels (such as PiP) do not count, matching AppKit's reopen behavior.
    /// The offscreen link-preview renderer is excluded from the Window menu and must
    /// not count as an open user window either.
    /// False back means "handled", so AppKit does not raise a second window.
    package func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !bootstrapIngress.ready {
            afterBootstrap { [self] in reopen(in: app) }
            return false
        }
        guard !app.windows.contains(where: {
            !($0 is NSPanel) && !$0.isExcludedFromWindowsMenu && $0.isVisible && !$0.isMiniaturized
        })
        else { return true }
        reopen(in: app)
        return false
    }

    /// Restore the last minimized window, including private, Little Vane and utility
    /// windows. With none minimized, keep the existing browser/session/new-window ladder.
    private func reopen(in app: NSApplication) {
        if let reopenAction { reopenAction(app); return }
        let lastMinimized = minimized.reversed().compactMap(\.window).first { $0.isMiniaturized }
            ?? app.windows.last { !($0 is NSPanel) && $0.isMiniaturized }
        if let last = lastMinimized {
            last.deminiaturize(nil)
            last.makeKeyAndOrderFront(nil)
            return
        }
        if let last = Windows.main?.window {
            // A window in the Dock has to be taken out of it: `makeKeyAndOrderFront` on a
            // miniaturised window orders the Dock tile, not the window.
            if last.isMiniaturized { last.deminiaturize(nil) }
            last.makeKeyAndOrderFront(nil)
            return
        }
        if Session.restore() { return }
        Windows.open()
    }

    /// External Apple Events and Dock commands may arrive while bundle/library
    /// recovery awaits. They must not open a Store or profile before bootstrap finishes.
    package func afterBootstrap(_ action: @escaping @MainActor () -> Void) { bootstrapIngress.submit(action) }

    /// Finder ▸ Open With ▸ Vane, `open -a Vane report.pdf`, and a file dropped on the Dock
    /// icon. Routed through `URLHandling.open` rather than opened here, so a PDF from Finder
    /// lands wherever a link from Mail would — an Air Traffic Control rule, a Little Arc, or
    /// a tab in the front window, per the Open-links-in preference.
    ///
    /// ponytail: the delegate method, which is what URLHandling.swift's note said to do the
    /// day a delegate existed for other reasons. AppKit installs its own `odoc` handler when
    /// it starts up and calls this; the hand-rolled Apple Event handler that used to answer
    /// it is gone with this.
    package func application(_ app: NSApplication, open urls: [URL]) {
        afterBootstrap { [self] in openURLs(urls) }
    }

    /// A page handed over from another device lands where a link from another app would.
    package func application(_ app: NSApplication, continue activity: NSUserActivity,
                             restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard let page = Handoff.received(activity) else { return false }
        afterBootstrap { [self] in openURLs([page]) }
        return true
    }

    // MARK: - Quit Vane?

    /// The dialog has been answered and we are the ones asking to terminate: do not ask again.
    private var confirmed = false
    private var askingAboutUnsavedProfiles = false
    private var terminating = false
    private var waitingForBootstrap = false
    private var askingToLeave = false
    /// A quit has been accepted and is still on its way — waiting out bootstrap, asking about
    /// unsaved pages, or saving.
    package var quitInProgress: Bool { terminating || waitingForBootstrap || askingToLeave }
    /// main.swift installs its asynchronous recovery/bootstrap task before NSApp.run.
    private let bootstrapIngress = BootstrapIngressGate()
    package var bootstrapTask: Task<Void, Never>? {
        didSet { if bootstrapTask != nil { bootstrapIngress.block() } }
    }
    package func completeBootstrap() {
        bootstrapTask = nil
        if !persistenceExitInProgress { bootstrapIngress.complete() }
    }
    package private(set) var persistenceExitInProgress = false
    private var exitEventMonitor: Any?
    private var exitProgress: NSPanel?
    private var exitProgressDelay: DispatchWorkItem?

    /// The last moment an edit is still taken: whatever is being typed is saved on this.
    package static let savesDrafts = Notification.Name("VaneSavesDrafts")
    package static let closesSheets = Notification.Name("VaneClosesSheets")

    /// Quiesce new user intent while accepted writes and recovery handoff finish.
    /// External ingress remains FIFO queued and is released if the handoff is cancelled.
    @discardableResult
    package func beginPersistenceExit() -> Bool {
        guard !persistenceExitInProgress else { return false }
        NotificationCenter.default.post(name: Self.savesDrafts, object: nil)
        persistenceExitInProgress = true
        SyncHooks.quiesceICloud()
        Store.setAdmissionPaused(true)
        bootstrapIngress.block()
        exitEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .keyUp, .flagsChanged, .leftMouseDown, .leftMouseUp,
            .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .scrollWheel, .pressure, .magnify, .rotate, .swipe
        ]) { _ in nil }
        // Most saves finish well inside this, so a quit or a restart-to-update just goes
        // away. The panel is only for a save slow enough that swallowed input would look
        // like a hang.
        let show = DispatchWorkItem { [self] in MainActor.assumeIsolated {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 280, height: 88),
                                styleMask: [.titled], backing: .buffered, defer: false)
            panel.title = "Vane"
            panel.isReleasedWhenClosed = false
            let spinner = NSProgressIndicator(frame: NSRect(x: 24, y: 28, width: 24, height: 24))
            spinner.style = .spinning; spinner.startAnimation(nil)
            let label = NSTextField(labelWithString: "Saving changes…")
            label.frame = NSRect(x: 64, y: 28, width: 200, height: 24)
            panel.contentView?.addSubview(spinner); panel.contentView?.addSubview(label)
            panel.center(); panel.orderFront(nil)
            exitProgress = panel
        } }
        exitProgressDelay = show
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: show)
        return true
    }
    private func allowPersistenceExitDialog() {
        exitProgressDelay?.cancel(); exitProgressDelay = nil
        exitProgress?.orderOut(nil); exitProgress = nil
        if let monitor = exitEventMonitor { NSEvent.removeMonitor(monitor); exitEventMonitor = nil }
    }
    package func endPersistenceExit() {
        allowPersistenceExitDialog()
        persistenceExitInProgress = false
        Store.setAdmissionPaused(false)
        SyncHooks.resumeICloud()
        if bootstrapTask == nil { bootstrapIngress.complete() }
    }

    /// ⌘Q with `Prefs.warnBeforeQuit` on and an open user window puts up Arc's "Quit Vane?"
    /// and quits only on its answer. Only a real, fresh ⌘Q is asked about, and the chord is
    /// checked exactly:
    /// a logout sends ⇧⌘Q to the login window and then a quit Apple Event to us, a Dock Quit
    /// or a script arrives as that same event, and any of them arriving while `currentEvent`
    /// still names an old ⌘Q (AppKit swallows the keyUp under ⌘) would otherwise inherit the
    /// question — refusing any of those is how an app becomes the one that cancelled
    /// somebody's logout, or the Dock's Quit that "does nothing". File ▸ Quit Vane with the
    /// pointer is deliberate too, and quits at once.
    package func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        if let bootstrapTask {
            guard !waitingForBootstrap else { return .terminateCancel }
            waitingForBootstrap = true
            Task { [self] in
                await bootstrapTask.value
                completeBootstrap()
                waitingForBootstrap = false
                let decision = applicationShouldTerminate(app)
                if decision == .terminateCancel { UpdaterHooks.quitCancelled() }
                if decision != .terminateLater { terminationReply(app, decision == .terminateNow) }
            }
            return .terminateLater
        }
        if askingToLeave, let ae = NSAppleEventManager.shared().currentAppleEvent,
           QuitAsk.isQuitAppleEvent(class: ae.eventClass, id: ae.eventID), QuitAsk.isLoggingOut(ae) {
            askingToLeave = false   // a logout does not wait for the question
        }
        guard !terminating, !askingToLeave, !persistenceExitInProgress else { return .terminateCancel }
        // Before every other route out of here, all of which end in a terminate.
        if QuitAsk.refuses(whileAsking: QuitDialog.isUp) { return .terminateCancel }
        guard !askingAboutUnsavedProfiles else { return .terminateCancel }
        var discarded = false
        let savedOrDiscarded = ProfileManager.shared.prepareToQuit {
            askingAboutUnsavedProfiles = true
            defer { askingAboutUnsavedProfiles = false }
            discarded = QuitHooks.askDiscard("Profile changes haven’t been saved",
                "Keep Vane open to retry saving. Quitting now will lose the unsaved profile changes.")
            return discarded
        }
        guard savedOrDiscarded else { return .terminateCancel }
        if discarded { return finishTermination(in: app, discarding: true) }
        if let ae = NSAppleEventManager.shared().currentAppleEvent,
           QuitAsk.isQuitAppleEvent(class: ae.eventClass, id: ae.eventID) {
            return QuitAsk.isLoggingOut(ae) ? finishTermination(in: app) : leavePagesAndTerminate(app)
        }
        // Closed windows can linger in AppKit, and the offscreen preview renderer stays
        // visible. Neither needs a warning; minimized user windows still do.
        guard !confirmed, Prefs.warnBeforeQuit,
              app.windows.contains(where: {
                  !$0.isExcludedFromWindowsMenu && ($0.isVisible || $0.isMiniaturized)
              }), let event = app.currentEvent,
              QuitAsk.isQuitChord(type: event.type, characters: event.chordCharacters,
                                  flags: event.modifierFlags),
              QuitAsk.isFresh(event.timestamp, now: ProcessInfo.processInfo.systemUptime)
        else { return leavePagesAndTerminate(app) }
        switch QuitDialog.ask(over: app.keyWindow) {
        case .cancel: return .terminateCancel
        case .quitForever: Prefs.warnBeforeQuit = false; fallthrough
        case .quit: confirmed = true; return leavePagesAndTerminate(app)
        }
    }

    /// Pages with unsaved work are asked about before the quit starts; see `LeavePrompt`.
    private func leavePagesAndTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard !LeavePrompt.clear(LeavePrompt.everyPage, { [self] leave in
            guard askingToLeave else { return }   // a logout went ahead without the answer
            askingToLeave = false
            let reply = leave ? finishTermination(in: app) : .terminateCancel
            guard reply == .terminateCancel else { return }   // it answers for itself, once saved
            confirmed = false
            UpdaterHooks.quitCancelled()
            terminationReply(app, false)
        }) else { return finishTermination(in: app) }
        askingToLeave = true
        return .terminateLater
    }

    /// ⌘Q while a window has a sheet up. AppKit refuses `terminate:` over a modal sheet
    /// without asking the delegate, so the key did nothing at all. Asked here instead, ahead
    /// of AppKit: Cancel leaves the sheet as it was; Quit closes each sheet the way its own
    /// Cancel would, then quits as already confirmed.
    package func quitOverSheet(_ event: NSEvent) -> Bool {
        guard QuitAsk.isQuitChord(type: event.type, characters: event.chordCharacters,
                                  flags: event.modifierFlags),
              !QuitDialog.isUp, !terminating, !persistenceExitInProgress, NSApp.modalWindow == nil
        else { return false }
        guard NSApp.windows.contains(where: { $0.isVisible && $0.attachedSheet != nil }) else { return false }
        if askingToLeave { return true }    // the sheet is this quit's own question
        if Prefs.warnBeforeQuit {
            switch QuitDialog.ask(over: NSApp.keyWindow) {
            case .cancel: return true
            case .quitForever: Prefs.warnBeforeQuit = false
            case .quit: break
            }
        }
        confirmed = true
        terminateClosingSheets { [self] in if !terminating { confirmed = false } }
        return true
    }

    /// Quit, closing each sheet first the way its own Cancel would. `after` runs back here,
    /// which happens only when the quit did not, or is still finishing its saves.
    package func terminateClosingSheets(then after: @escaping @MainActor () -> Void) {
        NotificationCenter.default.post(name: Self.closesSheets, object: nil)   // a note may be written in one
        for window in NSApp.windows where window.isVisible {
            if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        }
        // Next turn: a sheet leaves its parent as its completion runs, after `endSheet` returns.
        // A run-loop block, not the main queue: terminating waits in a nested loop for the
        // saves, which finish on the main queue, and a main-queue block holds that queue.
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                NSApp.terminate(nil)
                after()
            }
        }
    }

    /// AppKit keeps the event loop alive while ordered workers finish. All accepted
    /// writes are included before acknowledging quit; failed persistence keeps the
    /// existing explicit keep-open / discard choice and dirty recovery marker.
    private func finishTermination(in app: NSApplication, discarding: Bool = false) -> NSApplication.TerminateReply {
        guard beginPersistenceExit() else { return .terminateCancel }
        terminating = true
        Crash.stopAutosave()
        // Read before the Task: a delete can fail on the main actor before the Task starts.
        let passwordDeleteFailures = PasswordsHooks.pendingDeletionFailures()
        Task { [self] in
            // Every accepted write, drained in order (VaneTools' `QuitPersistence`).
            let succeeded = await QuitHooks.drain(discarding, passwordDeleteFailures)
            if !succeeded && !discarding {
                allowPersistenceExitDialog()
                askingAboutUnsavedProfiles = true
                let discard = QuitHooks.askDiscard("Changes couldn’t be saved",
                    "Keep Vane open to retry saving. Quitting now may lose unsaved changes.")
                askingAboutUnsavedProfiles = false
                if !discard {
                    terminating = false; confirmed = false
                    UpdaterHooks.quitCancelled()
                    Crash.resumeAutosave()
                    endPersistenceExit()
                    terminationReply(app, false)
                    return
                }
            }
            // Last, once nothing above can cancel the quit: a worker that reopens Vane
            // must never outlive a quit that did not happen.
            guard await UpdaterHooks.relaunchForQuit() else {
                terminating = false; confirmed = false
                // Running on, so a crash from here must still be recovered as one.
                _ = await Crash.markDirtyAsync()
                Crash.resumeAutosave()
                endPersistenceExit()
                terminationReply(app, false)
                return
            }
            terminationReply(app, true)
        }
        return .terminateLater
    }

    /// App-specific Dock commands. macOS supplies the window list and standard
    /// Options, Show All Windows, Hide and Quit items around this menu.
    package func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        // AppKit must not re-enable the compact-window commands just because their
        // closure target responds to fire(). Reopening the Dock menu refreshes state.
        menu.autoenablesItems = false
        menu.addItem(dockItem("New Window") { [self] in afterBootstrap { self.openWindow(false) } })
        menu.addItem(dockItem("New Incognito Window") { [self] in afterBootstrap { self.openWindow(true) } })
        let show = dockItem("Show Little Vane Windows") { [self] in
            afterBootstrap { LittleArc.showAll() }
        }
        let close = dockItem("Close Little Vane Windows") { [self] in
            afterBootstrap {
                for window in LittleArc.windows { window.performClose(nil) }
            }
        }
        show.isEnabled = !LittleArc.windows.isEmpty
        close.isEnabled = show.isEnabled
        menu.addItem(show)
        menu.addItem(close)
        return menu
    }

    /// ponytail: the same closure-in-an-ObjC-target trick `Menu.swift` uses, kept here rather
    /// than shared, because its version is private and two of these are not worth an
    /// exported type.
    private func dockItem(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem {
        let action = DockAction(run)
        let item = NSMenuItem(title: title, action: #selector(DockAction.fire), keyEquivalent: "")
        item.target = action
        item.representedObject = action // retain the target for this menu's lifetime
        return item
    }
}

@MainActor private final class DockAction: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
    @objc func fire() {
        guard !FirstLaunch.isPresenting else { return }
        run()
    }
}
