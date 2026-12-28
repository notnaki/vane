import AppKit
import WebKit
import vane
import VaneMedia
import VaneLinks

/// A live enabled-state for a closure-backed item: asked every time the menu opens, rather
/// than frozen into `isEnabled` when the bar was built.
@discardableResult @MainActor private func validated(_ entry: NSMenuItem,
                                  _ enabled: @escaping @MainActor () -> Bool) -> NSMenuItem {
    (entry.target as? Act)?.enabled = enabled
    return entry
}

/// A toggle whose title says what choosing it will do now; nil is its ordinary title.
@MainActor private func retitled(_ entry: NSMenuItem,
                                  enabled: @escaping @MainActor () -> Bool = { true },
                                  _ title: @escaping @MainActor () -> String?) -> NSMenuItem {
    let ordinary = entry.title
    return validated(entry) { [weak entry] in
        entry?.title = title() ?? ordinary
        return enabled()
    }
}

/// Reload does nothing on an empty tab, an Easel or one of Vane's own pages.
@MainActor private func canReload() -> Bool {
    navigationTab().map { $0.currentURL != nil && Find.searchable($0) } ?? false
}

/// Find looks in a web page, or in the Library while that is open.
@MainActor private func canFind() -> Bool {
    Windows.current.map { $0.libraryOpen || Find.searchable($0.active) } ?? false
}

/// Greyed in a window showing no page (no tabs, or every tab closed), where it does nothing.
@MainActor private func onPage(_ entry: NSMenuItem) -> NSMenuItem {
    validated(entry) { Windows.current?.active?.currentURL != nil }
}

@MainActor private func item(_ title: String, _ key: String,
                  _ mods: NSEvent.ModifierFlags = .command,
                  _ run: @escaping () -> Void) -> NSMenuItem {
    let act = Act(run)
    let i = NSMenuItem(title: title, action: #selector(Act.fire), keyEquivalent: key)
    i.target = act
    i.representedObject = act
    i.keyEquivalentModifierMask = mods
    return i
}

/// Bindings come from the registry, and the same closure is handed to the event monitor,
/// so a rebound key and the menu item can never disagree about what they run.
@MainActor private func item(_ command: Command, _ run: @escaping @MainActor () -> Void) -> NSMenuItem {
    Keybindings.actions[command] = run
    let act = Act(run)
    let binding = Keybindings.binding(for: command)
    let entry = NSMenuItem(title: command.title, action: #selector(Act.fire),
                           keyEquivalent: binding.menuKeyEquivalent)
    entry.target = act
    entry.representedObject = act
    entry.keyEquivalentModifierMask = binding.menuModifierMask
    return entry
}

/// File ▸ Print… prints the page, not the window. `printView:` down the responder chain
/// reached whatever view was first responder — the sidebar's chrome, or the command bar's
/// field — so this asks the active tab's web view for its own print operation instead.
@MainActor private func printPage() {
    // A website pop-up's own page first: receipts and tickets are often opened in one to print.
    guard let web = navigationTab()?.existingWeb else { return }
    ToolsHooks.printPage(web)
}

/// Archive ▸ Reopen Last Peek. Greyed out unless there is one to bring back, which is only
/// true for the moment after a Peek is closed. See `Peek.reopen`.
@MainActor private func peekAgain() -> NSMenuItem {
    let entry = item("Reopen Last Peek", "") { _ = Peek.reopen() }
    return validated(entry) { Peek.canReopen }
}

private func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
    let m = ShortcutMenu(title: title)
    items.forEach(m.addItem)
    let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    holder.submenu = m
    return holder
}

/// An item AppKit already implements: it is dispatched down the responder chain, so it
/// greys out on its own and works in a web view, a text field and the address bar alike.
/// Deliberately outside the registry — nobody rebinds Copy, and forty spelling toggles in
/// the Shortcuts pane would bury the shortcuts anybody actually looks for.
///
/// Keyless by construction. Everything with a chord goes through `Standard.item`, so the
/// shortcuts a Mac app must honour are written down in exactly one place — see Standard.swift.
private func standard(_ title: String, _ action: Selector) -> NSMenuItem {
    NSMenuItem(title: title, action: action, keyEquivalent: "")
}

/// Chrome's and Arc's ⇧⌘V, beside Safari's ⌥⇧⌘V, which is the one the menu shows.
@MainActor private func pasteAndMatchStyleAsInChrome() -> NSMenuItem {
    let twin = Standard.item("Paste and Match Style")
    twin.keyEquivalentModifierMask = [.command, .shift]
    twin.isHidden = true
    twin.allowsKeyEquivalentWhenHidden = true
    return twin
}

/// The window ⌘M would put in the Dock right now, or nil when there is none. The key window
/// when it can go in the Dock, the window behind it when a Peek — borderless, key, and a
/// child of that window — is in front, and the frontmost browser window when there is no key
/// window at all. `performMiniaturize:` on a borderless window does nothing, which is what
/// ⌘M did while a Peek was up. The rule itself is `Standard.minimizeTarget`, proved offline.
@MainActor func minimizeVictim() -> NSWindow? {
    let key = NSApp.keyWindow
    let browser = Windows.main?.window
    switch Standard.minimizeTarget(hasKey: key != nil,
                                   keyMiniaturizable: key?.styleMask.contains(.miniaturizable) ?? false,
                                   keyHasParent: key?.parent != nil,
                                   hasBrowser: browser != nil,
                                   modal: NSApp.modalWindow != nil) {
    case .key:     return key
    case .parent:  return key?.parent
    case .browser: return browser
    case .none:    return nil
    }
}

/// The window ⌃⌘F is about: a Peek is borderless and has no full screen, the window under it has.
@MainActor private func fullScreenVictim() -> NSWindow? { NSApp.keyWindow?.parent ?? NSApp.keyWindow }

/// ⌘M, from wherever it was pressed — the keystroke through the monitor, and the Window
/// menu's own item, which runs this rather than `performMiniaturize:` so the two can never
/// disagree about which window is meant.
@MainActor private func minimizeWindow() { minimizeVictim()?.performMiniaturize(nil) }

/// ⌘W. Arc's rule inside a browser window — a Today tab is archived rather than destroyed,
/// and a favourite or a pinned tab just loses its page — every Mac app's rule outside one: a
/// window that holds no tabs closes — and Arc's rule with the Library up: it shuts the panel
/// in front rather than a tab behind it. The ladder is `Windows.closeTarget`, proved offline.
@MainActor private func closeTab() {
    let key = NSApp.keyWindow
    let store = Windows.current
    // Every window in the Dock: the tab this would archive is one nobody can see.
    if key == nil, store?.window?.isMiniaturized == true { return }
    switch Windows.closeTarget(hasKey: key != nil,
                               keyHoldsTabs: key.map { k in
                                   TabStore.all.contains { $0.window === k }
                               } ?? false,
                               keyIsAttached: key?.parent != nil || key?.sheetParent != nil,
                               libraryOpen: store.map { $0.librarySwipeMonitor.intendsOpen(in: $0) } == true) {
    case .tab:     store?.closeOrArchive()
    case .window:  key?.performClose(nil)
    case .library: store.map { Library.close($0, paintFirst: true) }
    }
}

@MainActor private func developItems() -> [NSMenuItem] {
    let inspector = item(.showWebInspector) {
        Inspector.show(navigationTab()?.existingWeb)
    }
    let console = item(.showJavaScriptConsole) {
        Inspector.showConsole(navigationTab()?.existingWeb)
    }
    let developer = item(.toggleDeveloperMode) {
        if let tab = Windows.current?.active { DeveloperMode.toggle(tab) }
    }
    // A per-tab mode: the tick says whether the page in front has it, as the command bar's
    // Turn On / Turn Off does.
    validated(developer) { [weak developer] in
        let tab = Windows.current?.active
        developer?.state = tab?.developer == true ? .on : .off
        return tab?.existingWeb != nil
    }
    // The SPI is the only way in from a menu item; without it, say so rather than
    // offering a item that quietly does nothing.
    for i in [inspector, console] {
        validated(i) { [weak i] in
            // Developer Mode makes its own page inspectable whatever the setting says. The page the
            // item acts on: a website pop-up's own, as ⌥⌘I does.
            let tab = navigationTab(), allowed = Settings.inspectorEnabled || tab?.developer == true
            i?.toolTip = !allowed ? "Turn on “Allow Web Inspector” first"
                : Inspector.available ? nil : "Unavailable on this macOS — use right-click → Inspect Element"
            return allowed && Inspector.available && tab?.existingWeb != nil
        }
    }

    let agents = NSMenu(title: "User Agent")
    for ua in Settings.userAgents {
        let entry = item(ua.name, "") { Settings.userAgent = ua.value; rebuild() }
        entry.state = Settings.userAgent == ua.value ? .on : .off
        agents.addItem(entry)
    }
    let agentHolder = NSMenuItem(title: "User Agent", action: nil, keyEquivalent: "")
    agentHolder.submenu = agents

    let allow = item(.allowWebInspector) {
        Settings.inspectorEnabled.toggle(); rebuild()
    }
    allow.state = Settings.inspectorEnabled ? .on : .off

    return [
        inspector,
        console,
        developer,
        validated(item(.viewSource) {
            if let s = Windows.current { s.active?.viewSource(into: s) }
        }) { Windows.current?.active?.existingWeb != nil },
        .separator(),
        agentHolder,
        .separator(),
        allow,
    ]
}

@MainActor private func toolbarItem() -> NSMenuItem {
    let entry = item(.toggleToolbar) { MainToolbar.toggle() }
    entry.state = MainToolbar.shown ? .on : .off
    return entry
}

/// Translate Page reads as Show Original while the page is translated, asked each time the
/// View menu opens rather than rebuilt on every tab switch.
@MainActor private func translatePageItem() -> NSMenuItem {
    let entry = item(.translatePage) { PageTranslation.toggle(Windows.current?.active) }
    return validated(entry) { [weak entry] in
        let tab = Windows.current?.active
        entry?.title = PageTranslation.title(for: tab)
        return tab?.existingWeb != nil && tab?.easelID == nil
    }
}

@MainActor private func readerTypefaceItem() -> NSMenuItem {
    let entry = item(.readerSerif) {
        Reader.setSerif(!Reader.serif, in: Windows.current?.active)
        rebuild()
    }
    entry.state = Reader.serif ? .on : .off
    return entry
}

@MainActor private func readerPreferencesItem() -> NSMenuItem {
    let spacing = Reader.spacingChoices.map { title, value in
        let entry = item(title, "") { Reader.setLineSpacing(value, in: Windows.current?.active); rebuild() }
        entry.state = Reader.lineSpacing == value ? .on : .off
        return entry
    }
    let widths = Reader.widthChoices.map { title, value in
        let entry = item(title, "") { Reader.setReadingWidth(value, in: Windows.current?.active); rebuild() }
        entry.state = Reader.readingWidth == value ? .on : .off
        return entry
    }
    return menu("Reading Preferences", [menu("Line Spacing", spacing), menu("Reading Width", widths)])
}

/// Arc keeps passwords and per-site controls in Settings, not in the menu bar; Vane's live
/// as submenus of the app menu so the bar stays Arc's ten menus wide.
@MainActor private func passwordItems() -> [NSMenuItem] {
    [

        item(.fillPassword) {
            navigationTab()?.fillPassword(announcing: true)
        },
        item(.importPasswords) { ImportHooks.choosePasswords(ProfileManager.activeProfileID) },
        .separator(),
        item("Export Passwords…", "") { ToolsHooks.export(.passwords, ProfileManager.activeProfileID) },
        item(.manageSavedPasswords) {
            VanePages.open(.settings(.passwords), profileID: Windows.current?.profileID, from: Windows.current)
        },
    ]
}

@MainActor private func siteItems() -> [NSMenuItem] {
    let profileID = Windows.current?.profileID ?? ProfileManager.activeProfileID
    let blocking = item(.blockAds) {
        Blocker.setEnabled(!Blocker.enabled(for: profileID), for: profileID)
        rebuild()
    }
    blocking.state = Blocker.enabled(for: profileID) ? .on : .off
    let tidyDownloads = item("Tidy Download Filenames", "") {
        TidyHooks.setDownloadsEnabled(!TidyHooks.downloadsEnabled()); rebuild()
    }
    tidyDownloads.state = TidyHooks.downloadsEnabled() ? .on : .off
    let httpsOnly = item("HTTPS-Only Mode", "") { HTTPSOnly.enabled.toggle(); rebuild() }
    httpsOnly.state = HTTPSOnly.enabled ? .on : .off
    return [
        httpsOnly,
        item("Forget HTTPS-Only Exceptions…", "") {
            let a = NSAlert()
            a.messageText = "Forget every site you allowed to load without encryption?"
            a.informativeText = "Those sites will be upgraded to https again, and will ask "
                + "before ever loading in the clear."
            a.addButton(withTitle: "Forget"); a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn { HTTPSOnly.forgetAll() }
        },
        .separator(),
        tidyDownloads,
        blocking,
        item(.addFilterList) { Blocker.chooseAndAddList() },
        .separator(),
        item(.forgetCertificateExceptions) {
            let a = NSAlert()
            a.messageText = "Forget every certificate you chose to trust anyway?"
            a.informativeText = "Those sites will ask again the next time you visit them."
            a.addButton(withTitle: "Forget"); a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn { CertificateTrust.forgetAll() }
        },
        item(.resetMediaPermissions) {
            let a = NSAlert()
            a.messageText = "Forget camera, microphone, location, notification, pop-up, font, display, link, MIDI, serial port, HID, USB and Bluetooth device permissions for every site?"
            a.addButton(withTitle: "Reset"); a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn {
                SitePermissions.resetAll()
                DevicesHooks.forgetAll(nil)
                SiteChanges.shared.bump()
            }
        },
    ]
}

@MainActor private func profileItems() -> [NSMenuItem] {
    let manager = ProfileManager.shared
    let incognito = Windows.current?.isPrivate == true
    let switchers = manager.profiles.map { profile in
        let entry = item(profile.name, "") {
            let held = Windows.current(in: profile.id) == nil
                ? TabStore.all.first { $0.isParked && $0.profileID == profile.id } : nil
            Peek.leaves(for: held) {
                _ = Windows.switchTo(profile: profile)
                rebuild()          // switchTo does not rebuild, and every checkmark below moved
            }
        }
        entry.state = !incognito && manager.active.id == profile.id ? .on : .off
        return entry
    }
    // delete() refuses on the last profile; disable rather than let it fail in an alert.
    let remove = item(.deleteProfile) {
        let active = manager.active
        let alert = NSAlert()
        alert.messageText = "Delete the profile “\(active.name)”?"
        alert.informativeText = "Its history, bookmarks, saved passwords, cookies and "
            + "extensions are deleted with it. This cannot be undone." + ProfileManager.recoveryNote
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete")
        alert.buttons.last?.hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn {
            Task { @MainActor in
                if await manager.deleteAsync(active.id) {
                    _ = Windows.switchTo(profile: manager.active)
                    rebuild()
                } else {
                    Toasts.show("Couldn’t delete profile", kind: .error, detail: "Its data was kept.")
                }
            }
        }
    }
    validated(remove) { manager.profiles.count > 1 }

    var identities = switchers
    if incognito {
        let entry = NSMenuItem(title: Profile.incognito.name, action: nil, keyEquivalent: "")
        entry.image = NSImage(systemSymbolName: "eyeglasses", accessibilityDescription: "Incognito")
        entry.state = .on
        identities.insert(contentsOf: [entry, .separator()], at: 0)
    }
    return identities + [
        .separator(),
        item(.newProfile) {
            guard let name = askForName("Name the new profile") else { return }
            _ = manager.create(name: name)
            rebuild()
        },
        item(.renameProfile) {
            guard let name = askForName("Rename profile", manager.active.name) else { return }
            manager.rename(manager.active.id, to: name)
            rebuild()
        },
        remove,
    ]
}

/// ponytail: one in-flight tidy per app, cancelled by invoking it again — the model call
/// runs ~12s, and a second one would only contend for the single session.
@MainActor private var tidyTask: Task<Void, Never>?

/// Tidy Tabs, from wherever it was asked for: the menu item, its shortcut, the sidebar's
/// Tidy row and the command bar all land here, so all four cancel the same run and share one
/// spinner.
///
/// Every exit says something. The old version had three silent ones — no plan, nothing
/// moved, and cancelled — and "I pressed Tidy, waited thirty seconds and nothing happened"
/// is what they add up to. Now the only quiet exit is a cancel, which the user asked for.
@MainActor func startTidy() {
    // Already running: this press is the cancel, and it is answered here rather than left to
    // the task on its way out. `AppleAI.group` is not cancellation aware — `cancel()` only
    // sets a flag the run reads once its await finally returns — so waiting for that task's
    // own `ended` kept the spinner up for the rest of a twelve-second model call, and every
    // press in the meantime landed back in this branch and was swallowed. `TidyProgress`
    // bumps its stamp, so the cancelled run's late `ended` cannot put away the spinner of
    // whatever is started next.
    if let s = Windows.commandTarget, TidyProgress.shared.isRunning(s) {
        tidyTask?.cancel()
        tidyTask = nil                       // the next press starts a run, not another cancel
        TidyProgress.shared.cancelled()
        rebuild()                            // and Tidy is pressable again this instant
        return
    }
    tidyTask?.cancel()
    guard let s = Windows.commandTarget else { return }
    // The deadline hand-back cancels the task as well as clearing the spinner: a model
    // session that never returns must not leave the sidebar's Tidy disabled for the life of
    // the window. `AppleAI` races its own 30s sleep inside every call, so this only ever
    // fires for an await that has stopped answering altogether.
    let preview = TidyPreview(store: s)
    let stamp = TidyProgress.shared.began(s) { tidyTask?.cancel() }
    tidyTask = Task { @MainActor [s] in
        defer {
            TidyProgress.shared.ended(stamp)
            rebuild()                     // so Undo Tidy Tabs enables, and Tidy re-enables
        }
        let groups = await TidyHooks.plan(s)
        // Cancelled is the one silent exit: the user asked for it, and the spinner going
        // away is the answer.
        guard !Task.isCancelled else { return }
        var proposal = preview
        proposal.groups = groups ?? []
        proposal.finish(in: s)
    }
}

/// The window whose tab Pin and Favourite change. None over a Peek or a Little Vane: ⌘D there
/// is meant for the page in it, and took the pin off the one behind.
@MainActor private func pinTarget() -> TabStore? {
    Windows.commandTarget.flatMap { $0 === Windows.current ? $0 : nil }
}

@MainActor private func tidyItems() -> [NSMenuItem] {
    // `Windows.commandTarget`, not `current`: every item here moves rows around a sidebar, and a
    // Little Arc in front of the browser window has none. See LittleArc.swift.
    // Asked as the menu opens: a tab switch or a pin does not rebuild the menu bar.
    let tidy = item(.tidyTabs) { startTidy() }
    // A second invocation while one is running cancels it — the sidebar's row says so by
    // being a spinner — so the item stays live for as long as there is something to cancel.
    validated(tidy) {
        Windows.commandTarget.map { TidyTabs.shouldOffer($0) || TidyProgress.shared.isRunning($0) } ?? false
    }
    let undo = item(.undoTidyTabs) {
        guard let s = Windows.commandTarget else { return }
        TidyTabs.undo(s)
        rebuild()
    }
    validated(undo) { Windows.commandTarget.map(TidyTabs.canUndo) ?? false }
    let clear = item(.clearTabs) { clearTabs() }
    validated(clear) { Windows.commandTarget?.tabs.contains { $0.kind == .today } ?? false }
    let favourite = item(.favouriteTab) {
        guard let s = pinTarget(), let c = s.current else { return }
        s.toggleFavourite(c)
    }
    let pin = item(.pinTab) {
        guard let s = pinTarget(), let c = s.current else { return }
        s.togglePinned(c)
    }
    // The titles say what the item will do to *this* tab, the way Arc's do.
    validated(favourite) { [weak favourite] in
        guard let store = pinTarget(), let tab = store.active else { return false }
        favourite?.title = tab.kind == .favourite ? "Unfavourite Tab" : "Favourite Tab"
        return !store.isPrivate  // no grid in a private window
    }
    validated(pin) { [weak pin] in
        guard let tab = pinTarget()?.active else { return false }
        pin?.title = tab.kind == .pinned ? "Unpin Tab" : "Pin Tab"
        return true
    }
    // Arc walks the sidebar with ⌥⌘↑/↓ and holds ⌃⇥ for the switcher: the MRU row in
    // TabSwitcher.swift, which every further ⌃⇥ steps through until ⌃ comes up.
    let navigation = [
        item(.previousTab) { Windows.current?.cycle(-1) },
        item(.nextTab) { Windows.current?.cycle(1) },
        item(.tabSwitcher) { TabSwitching.shared.step(1) },
        item(.tabSwitcherBackwards) { TabSwitching.shared.step(-1) },
    ]
    let selection = (1...9).map { n in
        let command = n == 9 ? Command.selectLastTab : Command(rawValue: "selectTab\(n)")!
        return item(command) {
            guard let store = Windows.current else { return }
            let tabs = store.accessibleTabs
            let index = n == 9 ? tabs.count - 1 : n - 1
            guard tabs.indices.contains(index) else { return }
            let previousPage = store.activePageResponder
            store.selection.clear()
            store.current = tabs[index].id
            store.focusPage(from: previousPage)
            // The name the sidebar row shows, as the ⌃⇥ switcher says it.
            axAnnounce("\(TidyTitles.title(for: tabs[index])), tab \(index + 1) of \(tabs.count)")
        }
    }
    let search = [
        item(.commandPalette) { openCommandBar(.all) },
        item(.searchTabs) { openCommandBar(.tabs) },
    ]
    // Split View. Arc keeps these in the Tabs menu, and their enabled state is what says
    // whether there is a split to act on at all. `Windows.commandTarget` throughout, never
    // `Windows.current`: a Little Arc has no sidebar and no strip to hold a split, and ⌃⇧=
    // over one used to split the popup rather than the window behind it — which is also the
    // window whose state greyed these items out.
    let addSplit = item(.addSplit) { Windows.commandTarget?.addSplit() }
    validated(addSplit) { Windows.commandTarget?.active != nil }
    let removeSplit = item(.removeSplit) { Windows.commandTarget?.removeSplitPane() }
    let nextPane = item(.nextPane) { Windows.commandTarget?.focusNextPane() }
    let separate = item("Separate All Tabs", "", []) {
        guard let s = Windows.commandTarget, let split = s.activeSplit else { return }
        s.separateSplit(split)
    }
    for entry in [removeSplit, nextPane, separate] {
        validated(entry) { Windows.commandTarget?.activeSplit != nil }
    }
    let split = [addSplit, removeSplit, nextPane, separate]
    let organize = item("Organize Tabs…", "", []) {
        guard let s = Windows.commandTarget else { return }
        s.organizationSheet = true
    }
    validated(organize) { Windows.commandTarget.map { !$0.isPrivate && !$0.isLittle } ?? false }
    let undoOrganization = item("Undo Tab Organization", "", []) {
        guard let s = Windows.commandTarget else { return }
        let model = TabOrganization(store: s)
        if !model.undo() { Toasts.show("Couldn’t undo tab organization", kind: .error, detail: model.message, in: s) }
    }
    validated(undoOrganization) { Windows.commandTarget.map(TabOrganization.hasUndo) ?? false }
    return [favourite, pin, .separator(), tidy, undo, clear, organize, undoOrganization, .separator()]
        + split + [.separator()] + navigation + [menu("Select Tab", selection), .separator()] + search
}

// MARK: - File

/// ⌘T, ⌘L, Search… and Search Tabs…. With no window they open one, which already has its bar
/// up if its Space is empty: asking for the bar again would close it.
@MainActor private func openCommandBar(_ mode: PaletteMode?) {
    let existing = Windows.current
    guard let store = existing ?? Windows.openIfNone(), existing != nil || store.palette == nil else { return }
    if let mode { store.shown.openPalette(mode) } else { store.shown.newTab(nil) }
}

/// ⌘O. A local file opens in a tab of its own; `loadFileURL` is the only load a WKWebView
/// will accept for a file url, and it needs the read access spelled out.
@MainActor private func openFile() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.message = "Open a file in a new tab"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    (Windows.current ?? Windows.open()).shown.newTab(url)
}

/// ⇧⌘S. ponytail: one format — a web archive, the same single file Safari's Save As
/// defaults to, written by WebKit itself. A "Page Source"/"PDF" picker is three more code
/// paths for a menu item nobody visits twice.
@MainActor private func savePageAs() {
    guard let tab = navigationTab() else { return }
    PageSaving.save(tab)
}

/// File ▸ Share. ponytail: the system picker anchored to the window, not a submenu built
/// from `NSSharingService.sharingServices(forItems:)` — that call is deprecated, and the
/// picker is the one macOS keeps up to date with whatever the user has enabled.
@MainActor private func sharePage() {
    guard let url = navigationTab()?.currentURL,
          let view = NSApp.keyWindow?.contentView else { return }
    let picker = NSSharingServicePicker(items: [CleanLink.shareURL(for: url)])
    picker.show(relativeTo: .zero, of: view, preferredEdge: .minY)
}

// MARK: - Archive

/// Arc's Archive menu opens the Library at a section, and each row means a different one.
@MainActor private func showLibrary(_ section: LibrarySection) {
    Library.open(section, in: Windows.current ?? Windows.openIfNone())
}

/// The page Back, Forward and Zoom act on: a website pop-up's own, like Reload's, or the one in full screen.
@MainActor private func navigationTab() -> Tab? {
    Windows.fullScreenTab ?? WebsitePopupWindow.tab(in: NSApp.keyWindow) ?? Windows.current?.active
}

/// ⇧⌘L, which is a toggle in Arc: the keystroke that opened the Library closes it again.
/// It reopens on whichever section was last looked at.
@MainActor private func toggleLibrary() {
    Library.toggle(Library.shared.section, in: Windows.current ?? Windows.openIfNone())
}

/// ⇧⌘C. Arc's, and the one browser shortcut everybody misses when it is missing.
@MainActor private func copyPageURL() {
    guard let store = Windows.current, let u = store.active?.currentURL else { return }
    if store.isLittle { store.barReveal += 1 }
    CleanLink.copy(u)
    store.feedback.copied(u)
    Toasts.show("Copied URL", icon: .symbol("link"))
}

/// ⇧⌘K, and the sidebar's `Clear`: today's tabs go to the archive, not to the bin.
/// With every Today tab gone the window shows the most recently used open pinned tab, and
/// goes bare when none is open — see `openPinHandover`. Favourites and pinned tabs are
/// untouched.
@MainActor private func clearTabs() {
    guard let s = Windows.commandTarget else { return }
    let doomed = s.tabs.filter { $0.kind == .today }
    guard !doomed.isEmpty else { return }
    s.leaving(doomed) {
        let count = s.archiveToday(doomed.map(\.id))
        s.announceArchived(count)
    }
}

/// The window a Space menu item acts on: the frontmost *ordinary* browser window. A Little
/// Arc is in no Space and neither is a private window — Arc's incognito has none — and
/// `Windows.main` in front of a private window handed back the private store, which built a
/// full list of Spaces with no checkmark on any of them, every row of which did nothing when
/// picked. Resolved when the item fires rather than captured, so a key equivalent never acts
/// on the window it was built for after that window has closed.
@MainActor private func spaceStore() -> TabStore? {
    Windows.main.flatMap { $0.isPrivate ? nil : $0 }
}

/// The same as the item fires: nil over a website's dialog, a new window when none is left.
@MainActor private func spaceTarget() -> TabStore? {
    guard Windows.main != nil else { return Windows.openIfNone() }
    return Windows.commandTarget.flatMap { $0.isPrivate ? nil : $0 }
}

@MainActor private final class SpaceTicks: NSObject, NSMenuDelegate {
    static let shared = SpaceTicks()
    var refresh: [@MainActor () -> Void] = []
    func menuNeedsUpdate(_ menu: NSMenu) { refresh.forEach { $0() } }
}

@MainActor private func spaceItems() -> [NSMenuItem] {
    let store = spaceStore()
    // The strip, not the front window's profile: Arc's Spaces menu lists every profile's
    // Spaces in one run, and picking one of another profile's moves that window there.
    let spaces = store?.strip ?? []
    // Arc's order: New Space, Manage Spaces…, the two arrows, then the Spaces themselves
    // wearing ⌃1…⌃9 — the shortcut sits on the row it switches to, not on a hidden twin.
    let switchers = spaces.enumerated().map { n, space in
        let entry = item(space.name, "") { spaceTarget()?.shown.selectSpace(space); rebuild() }
        entry.state = store?.currentSpaceID == space.id ? .on : .off
        if let command = Command(rawValue: "goToSpace\(n + 1)") {
            let binding = Keybindings.binding(for: command)
            entry.keyEquivalent = binding.menuKeyEquivalent
            entry.keyEquivalentModifierMask = binding.menuModifierMask
            Keybindings.actions[command] = { spaceTarget()?.shown.switchTo(spaceNumber: n + 1); rebuild() }
        }
        return entry
    }
    // Ticked again as the menu opens: a Space reached from the media tray or by reopening an
    // archived tab switches without a rebuild, and left the tick on the Space walked out of.
    SpaceTicks.shared.refresh = []
    for (entry, space) in zip(switchers, spaces) {
        let id = space.id
        SpaceTicks.shared.refresh.append { [weak entry] in entry?.state = spaceStore()?.currentSpaceID == id ? .on : .off }
    }
    let nav = [
        item(.previousSpace) { spaceTarget()?.shown.cycleSpace(-1); rebuild() },
        item(.nextSpace) { spaceTarget()?.shown.cycleSpace(1); rebuild() },
    ]
    for entry in nav { entry.isEnabled = spaces.count > 1 }
    let new = item(.newSpace) {
        // Arc's New Space appears first and is named in place — see `NewSpaceButton`.
        _ = spaceTarget()?.newSpace()
        rebuild()
    }
    // Greyed rather than silently doing nothing, the way Little Arc's own items are: with
    // no ordinary window in front there is no Space to make one beside.
    new.isEnabled = store != nil
    return [
        new,
        // Arc's "Manage Spaces…" is the Library's Spaces view, not a settings pane.
        item("Manage Spaces…", "") { showLibrary(.spaces) },
        .separator(),
    ] + nav + [.separator()] + switchers + [
        .separator(),
        // Arc has no Profiles menu: a profile is a property of a Space, so this is where
        // the switcher lives.
        menu("Profiles", profileItems()),
    ]
}

/// Arc's Window ▸ Show All Little Arc Windows: they all come to the front together, or they
/// all get out of the way together. The title says which of the two it will do, so "Show"
/// never hides. The windows themselves are in the list below it, because AppKit files every titled window
/// into this menu on its own.
/// Titled and greyed as the menu opens, not when it was built: windows un-minimised from the
/// Dock, or a first Little Vane opened, change `allShowing` without a rebuild, and a stale
/// "Show All" then hid them.
@MainActor private func littleArcWindows() -> NSMenuItem {
    let entry = item("Show All Little Vane Windows", "") { LittleArc.toggleAll() }
    return validated(entry) { [weak entry] in
        entry?.title = "\(LittleArc.allShowing ? "Hide" : "Show") All Little Vane Windows"
        return !LittleArc.windows.isEmpty
    }
}

/// Menus carry live state (checkmarks, the bookmarks and history lists), so they are
/// rebuilt rather than mutated in place: vane's `rebuild()` lands here through `MenuHooks`.
@MainActor package func buildMenu() -> NSMenu {
    WebApps.installPage = { AddToDock.addToDock($0) }
    let root = ShortcutMenu()
    let bookmarkProfileID = BookmarkManager.currentActionProfile
    let makeDefaultApp = item(.makeDefaultBrowser) { URLHandling.makeDefaultBrowser() }
    validated(makeDefaultApp) { !URLHandling.isDefaultBrowser }
    // macOS fills this in itself once it is `NSApp.servicesMenu`: what the Services submenu
    // offers depends on what is selected and on what the user has enabled in Settings, and
    // an app that never sets it is the one with a Services menu that is always empty.
    let services = NSMenu(title: "Services")
    let servicesHolder = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
    servicesHolder.submenu = services
    root.addItem(menu("Vane", [
        Standard.item("About Vane"),
        // The loud check: it answers even when there is nothing to say, and it runs however
        // recently the background one did. See Updater.swift.
        // It answers with a toast, which only a browser window draws: one is opened when there is none.
        item("Check for Updates…", "") {
            _ = (Windows.current ?? Windows.openIfNone())?.shown
            UpdaterHooks.check(false)
        },
        .separator(),
        item(.settings) { SettingsWindow.show() },
        .separator(),
        // Arc keeps both of these in the app menu; Vane had them filed under Passwords and
        // Sites, where nobody looking for them would think to open.
        item(.importHistoryAndBookmarks) { ImportHooks.chooseBrowser() },
        // Beside it rather than under Passwords: this is the item someone switching from Arc
        // comes looking for, and it brings across everything the one above it does and more.
        item(.importFromArc) { ImportHooks.chooseArc() },
        // For an Arc that is gone from this Mac: what its Export Data saved.
        item("Import Arc Export File…", "") { ImportHooks.chooseArcExport() },
        makeDefaultApp,
        .separator(),
        menu("Passwords", passwordItems()),
        menu("Sites", siteItems()),
        .separator(),
        servicesHolder,
        .separator(),
        Standard.item("Hide Vane"),
        Standard.item("Hide Others"),
        Standard.item("Show All"),
        .separator(),
        Standard.item("Quit Vane"),
    ]))
    NSApp.servicesMenu = services
    root.addItem(menu("File", [
        // `.shown` throughout this menu: a command that makes or shows a tab brings the
        // window it lands in forward, so the tab is not opened behind Settings. See
        // `TabStore.shown`.
        item(.newTab) { openCommandBar(nil) },
        item(.newWindow) { Windows.open() },
        item(.newPrivateWindow) { Windows.open(isPrivate: true) },
        validated(item(.newEasel) { EaselWindow.open(in: Windows.current, create: true) }) { EaselWindow.canOpen },
        validated(item(.captureToEasel) { EaselHooks.captureToEasel(Windows.current) }) {
            EaselWindow.canCapture(in: Windows.current)
        },
        // Arc's ⌥⌘N: a search that is not in any window yet. `open(nil)` is the whole of it
        // — a Little Arc with no url comes up with its command bar over an empty page.
        item(.newLittleArc) { LittleArc.open(nil) },
        .separator(),
        item(.openLocation) { openCommandBar(.address) },
        item(.openFile) { openFile() },
        .separator(),
        // Arc's ⌘W: a Today tab is archived rather than destroyed, and a favourite or a
        // pinned tab just loses its page and stays in the sidebar. Over Settings, History or
        // Extensions it closes that window instead, and with the Library up it shuts the
        // Library — see `closeTab`.
        item(.closeTab) { closeTab() },
        // ⇧⌘W used to be a targetless `performClose:`, dispatched down the responder chain
        // — which a modal session does not stop, so it closed the window under the "Quit
        // Vane?" card's scrim while the question was still standing on it. A closure-backed
        // item is refused while a session is up (`Act.validateMenuItem`), and says here what
        // the responder chain used to say for it: nothing to close, nothing to enable.
        validated(item(.closeWindow) { NSApp.keyWindow?.performClose(nil) }) {
            NSApp.keyWindow?.styleMask.contains(.closable) ?? false
        },
        .separator(),
        validated(item(.capturePage) { EaselHooks.capture(Windows.current?.active, false) }) {
            PageCapture.available(Windows.current?.active)
        },
        validated(item(.captureFullPage) { EaselHooks.capture(Windows.current?.active, true) }) {
            PageCapture.available(Windows.current?.active)
        },
        validated(item(.savePageAs) { savePageAs() }) { navigationTab()?.currentURL != nil },
        validated(item(.printPage) { printPage() }) { navigationTab()?.existingWeb != nil },
        validated(item(.sharePage) { sharePage() }) { navigationTab()?.currentURL != nil },
        validated(item(.addToDock) { AddToDock.addToDock(Windows.current?.active) }) {
            AddToDock.canAdd(Windows.current?.active)
        },
        validated(item("Update Dock Apps…", "") { AddToDock.updateApps() }) {
            WebApps.reindex()   // renamed or trashed in Finder since the last look
            return !AddToDock.oldApps().isEmpty
        },
    ]))
    // Every one of these is a standard selector with no target, which is what carries ⌘Z,
    // ⌘X, ⌘C, ⌘V and ⌘A down the responder chain into the address bar, a rename field and
    // the page's own editing — WebKit implements them all, and only ever sees them because
    // nothing here claims them first.
    root.addItem(menu("Edit", [
        Standard.item("Undo"),
        Standard.item("Redo"),
        .separator(),
        Standard.item("Cut"),
        Standard.item("Copy"),
        Standard.item("Paste"),
        Standard.item("Paste and Match Style"),
        pasteAndMatchStyleAsInChrome(),
        standard("Delete", #selector(NSText.delete(_:))),
        Standard.item("Select All"),
        .separator(),
        menu("Find", [
            validated(item(.find) { Windows.current?.openFind() }) { canFind() },
            // Vane's find bar is WebKit's search, not an NSTextFinder, so these run the bar's
            // own next/previous — which is also what the ⌘G the event monitor sees runs. See
            // Find.advance.
            validated(item(.findNext) { Find.advance(forward: true) }) { canFind() },
            validated(item(.findPrevious) { Find.advance(forward: false) }) { canFind() },
            Standard.item("Use Selection for Find"),
        ]),
        menu("Spelling and Grammar", [
            Standard.item("Show Spelling and Grammar"),
            Standard.item("Check Document Now"),
            .separator(),
            standard("Check Spelling While Typing", NSSelectorFromString("toggleContinuousSpellChecking:")),
            standard("Check Grammar With Spelling", NSSelectorFromString("toggleGrammarChecking:")),
            standard("Correct Spelling Automatically", NSSelectorFromString("toggleAutomaticSpellingCorrection:")),
        ]),
        menu("Substitutions", [
            standard("Show Substitutions", NSSelectorFromString("orderFrontSubstitutionsPanel:")),
            .separator(),
            standard("Smart Copy/Paste", NSSelectorFromString("toggleSmartInsertDelete:")),
            standard("Smart Quotes", NSSelectorFromString("toggleAutomaticQuoteSubstitution:")),
            standard("Smart Dashes", NSSelectorFromString("toggleAutomaticDashSubstitution:")),
            standard("Smart Links", NSSelectorFromString("toggleAutomaticLinkDetection:")),
            standard("Data Detectors", NSSelectorFromString("toggleAutomaticDataDetection:")),
            standard("Text Replacement", NSSelectorFromString("toggleAutomaticTextReplacement:")),
        ]),
        menu("Transformations", [
            standard("Make Upper Case", NSSelectorFromString("uppercaseWord:")),
            standard("Make Lower Case", NSSelectorFromString("lowercaseWord:")),
            standard("Capitalize", NSSelectorFromString("capitalizeWord:")),
        ]),
        menu("Speech", [
            standard("Start Speaking", NSSelectorFromString("startSpeaking:")),
            standard("Stop Speaking", NSSelectorFromString("stopSpeaking:")),
        ]),
        .separator(),
        Standard.item("Emoji & Symbols"),
        standard("Start Dictation…", NSSelectorFromString("startDictation:")),
    ]))
    root.addItem(menu("View", [
        // A website pop-up's own page: `current` is nil over it so nothing behind is touched.
        validated(item(.reload) { navigationTab()?.reload() }) { canReload() },
        validated(item(.hardReload) { navigationTab()?.hardReload() }) { canReload() },
        // A Little Vane or a Peek has no sidebar to show, as the command bar already knows.
        validated(item(.toggleSidebar) { Windows.current.flatMap { $0.isLittle ? nil : $0 }?.toggleSidebar() }) {
            Windows.current.map { !$0.isLittle } ?? false
        },
        toolbarItem(),
        validated(item(.nextFocusArea) {
            guard let store = Windows.current, store.window === NSApp.keyWindow else { return }
            store.focusNextArea()
        }) { NSApp.keyWindow != nil && Windows.current?.window === NSApp.keyWindow },
        onPage(item(.copyPageURL) { copyPageURL() }),
        .separator(),
        validated(item(.actualSize) { navigationTab().map(Zoom.reset) }) { navigationTab() != nil },
        validated(item(.zoomIn) { navigationTab().map(Zoom.zoomIn) }) { navigationTab() != nil },
        validated(item(.zoomOut) { navigationTab().map(Zoom.zoomOut) }) { navigationTab() != nil },
        .separator(),
        retitled(item(.fullScreen) { fullScreenVictim()?.toggleFullScreen(nil) }, enabled: {
            // Settings and its like have no full screen.
            fullScreenVictim().map { $0.styleMask.contains(.resizable) && !$0.collectionBehavior.contains(.fullScreenNone) } ?? false
        }) {
            fullScreenVictim()?.styleMask.contains(.fullScreen) == true ? "Exit Full Screen" : nil
        },
        .separator(),
        retitled(item(.showReader) { Windows.current?.active.map(Reader.toggle) }, enabled: { Windows.current?.active != nil }) {
            Windows.current?.active.map(Reader.isOn) == true ? "Hide Reader" : nil
        },
        translatePageItem(),
        validated(item(.saveForOffline) {
            if let store = Windows.current, let tab = store.active { Task { await ReaderHooks.saveForOffline(tab, store) } }
        }) { Reader.canSaveForOffline(tab: Windows.current?.active, in: Windows.current) },
        validated(item(.readingQueue) { Library.open(.readingQueue, in: Windows.current) }) { Windows.current.map { !$0.isPrivate } ?? false },
        validated(item(.pictureInPicture) { PictureInPicture.toggle(Windows.current?.active) }) { Windows.current?.active != nil },
        retitled(item(.muteTab) { navigationTab().map(TabAudio.toggleMute) }, enabled: { navigationTab() != nil }) {
            navigationTab().map(TabAudio.isMuted) == true ? "Unmute Tab" : nil
        },
        item(.pauseAllMedia) { PauseAllMedia.run() },
        item(.biggerReaderText) { Reader.adjustFontSize(1, in: Windows.current?.active) },
        item(.smallerReaderText) { Reader.adjustFontSize(-1, in: Windows.current?.active) },
        readerTypefaceItem(),
        readerPreferencesItem(),
        .separator(),
        // Arc files its developer tools under View; a top-level Develop menu is Safari's.
        menu("Developer", developItems()),
    ]))
    let spacesMenu = menu("Spaces", spaceItems())
    // The one menu that greys its own items. `NSMenu.autoenablesItems` is on by default and
    // re-enables anything whose target answers the action, which quietly undid every
    // `isEnabled = false` here — so "Previous Space" looked live with one Space, and
    // "New Space" looked live in front of a private window, which has none to make.
    spacesMenu.submenu?.autoenablesItems = false
    spacesMenu.submenu?.delegate = SpaceTicks.shared
    root.addItem(spacesMenu)
    root.addItem(menu("Tabs", tidyItems()))
    // Arc's Archive menu, in Arc's order — the recent-pages list it replaces now lives in
    // the History window, where it can be searched instead of being the last 25 rows of a
    // menu nobody can scroll.
    root.addItem(menu("Archive", [
        // Like Reload: a website pop-up's own page, and greyed with nowhere to go.
        validated(item(.back) { navigationTab()?.back() }) { navigationTab()?.canGoBack == true },
        validated(item(.forward) { navigationTab()?.forward() }) { navigationTab()?.canGoForward == true },
        .separator(),
        item(.viewArchive) { showLibrary(.archived) },
        item(.viewHistory) { HistoryWindow.show() },
        item(.showDownloads) { showLibrary(.downloads) },
        .separator(),
        validated(item(.reopenClosedTab) {
            if let shown = Windows.main?.shown {
                if let closed = ClosedTabs.pop(profileID: shown.isPrivate ? nil : shown.profileID) { closed.reopen(in: shown) }
            } else if let closed = ClosedTabs.pop() { closed.reopen(in: Windows.open()) }
        }) {
            // Greyed by the same rule `pop` picks by: nothing closed in this profile, nothing to reopen.
            // Not `.shown`: only asking must not bring the browser window over Settings or History.
            guard let store = Windows.main, !store.isPrivate else { return !ClosedTabs.stack.isEmpty }
            return ClosedTabs.stack.contains { $0.profileID == store.profileID }
        },
        // Deliberately without a key equivalent: the shortcuts that would fit — ⌘Z, ⇧⌘T —
        // already mean something the user would rather keep, and a page's own undo is not
        // ours to take. Settings ▸ Shortcuts can bind one. See Peek.swift.
        peekAgain(),
        .separator(),
        item("Export History (JSON)…", "") { ToolsHooks.export(.historyJSON, ProfileManager.activeProfileID) },
        item("Export History (CSV)…", "") { ToolsHooks.export(.historyCSV, ProfileManager.activeProfileID) },
        .separator(),
        validated(item(.clearArchive) {
            guard let store = Windows.main else { return }
            let archive = Archive.shared(for: store.profileID)
            let a = NSAlert()
            a.messageText = "Clear the archive?"
            a.informativeText = "\(archive.entries.count) archived tab"
                + (archive.entries.count == 1 ? "" : "s")
                + " will be forgotten. The pages stay in your history."
            a.addButton(withTitle: "Clear"); a.addButton(withTitle: "Cancel")
            a.buttons.first?.hasDestructiveAction = true
            if a.runModal() == .alertFirstButtonReturn { archive.clear() }
        }) { Windows.main.map { !Archive.shared(for: $0.profileID).entries.isEmpty } ?? false },
        item(.clearHistory) {
            let a = NSAlert()
            a.messageText = "Clear all browsing history?"
            a.informativeText = HistoryWindow.clearAllText
            a.addButton(withTitle: "Clear"); a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn {
                // A private window has no history of its own to clear.
                let window = Windows.current.flatMap { $0.isPrivate ? nil : $0 }
                let history = Store.store(for: window?.profileID ?? ProfileManager.activeProfileID)
                Task { if await HistoryWindow.clearAll(history) { axAnnounce("History cleared.") } }
            }
        },
        .separator(),
        // Arc has no Bookmarks menu; what Vane imports from other browsers lives here.
        menu("Bookmarks", [

            retitled(item(.bookmarkPage) {
                let profileID = Windows.current?.profileID ?? ProfileManager.activeProfileID
                Windows.current?.active?.toggleBookmark(); rebuild()
                BookmarkManager.refresh(profileID: profileID)
            }, enabled: { Windows.current?.active?.currentURL != nil }) { Windows.current?.active?.bookmarked == true ? "Remove Bookmark" : nil },
            item("Manage Bookmarks…", "") { BookmarkManager.show(profileID: BookmarkManager.currentActionProfile) },
            item("Import Bookmarks…", "") { ImportHooks.chooseBookmarks(BookmarkManager.currentActionProfile) },
            item("Export Bookmarks…", "") { ToolsHooks.export(.bookmarks, BookmarkManager.currentActionProfile) },
            .separator(),
        ] + Store.store(for: bookmarkProfileID).bookmarks(limit: 15).map { b in
            item(b.title.isEmpty ? b.url : b.title, "") {
                guard let url = URL(string: b.url) else { return }
                let profileID = BookmarkManager.currentActionProfile
                let target = BookmarkManager.browserWindow(for: profileID)
                if let store = target?.shown {
                    if let tab = store.active { tab.navigate(to: url) } else { store.newTab(url) }
                }
            }
        }),
    ]))
    let extensionHost = Windows.main?.extensions ?? ExtensionHost.shared
    root.addItem(menu("Extensions", [
        item("Manage Extensions…", "") {
            VanePages.open(.extensions, profileID: extensionHost.profileID, from: Windows.main)
        },
        validated(item("Install from Chrome Web Store…", "") { extensionHost.chooseStoreInstall(); rebuild() }) {
            extensionHost.profileID != Profile.incognito.id
        },
        validated(item(.installExtension) { extensionHost.chooseAndInstall(); rebuild() }) {
            extensionHost.profileID != Profile.incognito.id
        },
    ]))
    // Standard, and standard is the point: ⌘M was dead until this menu existed, and the
    // window list is AppKit's to fill in once it knows which menu is the Window menu.
    let window = menu("Window", [
        // Not a targetless `performMiniaturize:` item: that is dispatched down the responder
        // chain, so with a Peek up — borderless, and so not miniaturisable — AppKit found
        // nobody to answer it and greyed the item out, while ⌘M itself went through the
        // monitor and worked. Mouse and VoiceOver users got a dead item for a keystroke that
        // was alive. It runs the same ladder the keystroke does, and greys itself out only
        // when that ladder has no window to give.
        validated(item(.minimizeWindow) { minimizeWindow() }) { minimizeVictim() != nil },
        Standard.item("Zoom"),
        .separator(),
        item(.showLibrary) { toggleLibrary() },
        validated(item(.showEasels) { EaselWindow.open(in: Windows.current) }) { EaselWindow.canOpen },
        .separator(),
        littleArcWindows(),
        Standard.item("Bring All to Front"),
    ])
    root.addItem(window)
    NSApp.windowsMenu = window.submenu
    // AppKit files a window into this menu as it is ordered front — and the menu is thrown
    // away and rebuilt every time a checkmark moves, taking the list with it. Saying it
    // again about every window is what keeps the list there; `changeWindowsItem` adds or
    // updates, so repeating it cannot double anything up.
    for w in NSApp.windows where !w.isExcludedFromWindowsMenu && !w.title.isEmpty {
        NSApp.changeWindowsItem(w, title: w.title, filename: false)
    }
    let help = menu("Help", [
        item("Report a Problem…", "") { WindowsHooks.showIssueReport(Windows.current) },
        .separator(),
        item(.vaneHelp) {
            if let u = URL(string: "https://github.com/notnaki/vane") { NSWorkspace.shared.open(u) }
        },
        item(.keyboardShortcutsHelp) { SettingsWindow.show(tab: "shortcuts") },
    ])
    root.addItem(help)
    NSApp.helpMenu = help.submenu
    return root
}
