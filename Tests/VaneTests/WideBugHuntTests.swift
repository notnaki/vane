import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneSync
@testable import VaneControl
@testable import VaneExtensions
import VaneCommands
import VaneCore

/// Regression checks for the December 2026 bug hunt. Windowless.
@MainActor final class WideBugHuntTests: XCTestCase {
    private func store(session: [Session.Entry]? = []) -> TabStore {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let profile = ProfileManager.shared.create(name: "Bug hunt \(UUID())")
        let space = Space(name: "Source", profileID: profile.id)
        XCTAssertTrue(ProfileManager.shared.saveSpaces([space], for: profile.id))
        return open(profile.id, space, session: session)
    }

    private func open(_ profile: UUID, _ space: Space?, session: [Session.Entry]?) -> TabStore {
        let store = TabStore(profileID: profile, space: space, session: session)
        addTeardownBlock { @MainActor in
            self.close(store)
            ProfileManager.shared.delete(profile)
        }
        return store
    }

    private func close(_ store: TabStore) {
        let owned = store.everyTab
        store.dropStashes()
        TabStore.all.removeAll { $0 === store }
        SharedTabs.release(owned)
    }

    /// iCloud or an import changed the grid while the profile had no window.
    func testFavouritesChangedWithNoWindowSurviveTheOldSessionRow() throws {
        let kept = "https://kept.example/", gone = "https://gone.example/", added = "https://added.example/"
        let first = store()
        let profile = first.profileID, space = try XCTUnwrap(first.currentSpace)
        close(first)
        let ids = [UUID(), UUID(), UUID()]
        let entries = zip(ids, [kept, kept, gone]).map {
            Session.Entry(id: $0.uuidString, url: $1, title: "Old", kind: .favourite, home: $1)
        // Its home was a local file, which neither the row nor the saved list can hold.
        } + [Session.Entry(id: UUID().uuidString, url: "https://wandered.example/", title: "Old", kind: .favourite)]
        let key = TabStore.defaultsKey(.favourite, profile)
        UserDefaults.vane.set([added, kept, kept], forKey: key)
        defer { UserDefaults.vane.removeObject(forKey: key) }
        let one = open(profile, space, session: entries)
        let grid = one.tabs.filter { $0.kind == .favourite }
        XCTAssertEqual(grid.compactMap(\.pinnedURL?.absoluteString), [added, kept, kept, "https://wandered.example/"])
        XCTAssertEqual(grid.dropFirst().prefix(2).map(\.id), [ids[0], ids[1]], "a saved favourite keeps its own row and state")
        let two = open(profile, space, session: entries)
        XCTAssertEqual(two.tabs.filter { $0.kind == .favourite }.map(\.id), grid.map(\.id), "windows share one grid")
    }

    /// A pinned row reading a page that can't be saved keeps its identity, name and folder.
    func testAPinnedRowOnAnExtensionPageStaysInTheSpaceLayout() throws {
        let store = self.store()
        let home = try XCTUnwrap(URL(string: "https://docs.example/"))
        let tab = store.makeBlankTab(as: .pinned)
        tab.restore(url: try XCTUnwrap(URL(string: "webkit-extension://abc/blocked.html")), home: home, parked: Parked())
        tab.workspaceName = "Docs"
        store.tabs = [tab]
        store.syncShapes()
        let page = try XCTUnwrap(store.workspaceLayout().tabs.first)
        XCTAssertEqual(page.id, tab.id)
        XCTAssertEqual(page.url, home)
        XCTAssertEqual(page.customName, "Docs")
    }

    /// Every sync applies every record, so what a live folder remembers has to outlive one.
    func testASyncKeepsWhatALiveFolderRemembers() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vane-hunt-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let suite = "vane.hunt.\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { try? FileManager.default.removeItem(at: dir); UserDefaults.dropScratchSuite(suite) }
        let manager = ProfileManager(directory: dir, sandboxed: true)
        let adapter = ICloudLibraryAdapter(directory: dir, defaults: defaults, deviceID: "hunt", profiles: manager)
        let pid = manager.profiles[0].id, space = manager.createSpace(name: "Work", in: pid)
        var folder = Folder(name: "Pull requests")
        folder.dismissed = ["https://github.com/a/b/pull/1"]
        folder.owned = ["https://github.com/a/b/pull/2"]
        let key = TabStore.shapeKey(.pinned, space: space.id, profileID: pid)
        defaults.set(try JSONEncoder().encode(Pins(entries: [.init(row: .folder(folder), parent: nil)])), forKey: key)
        let records = try await adapter.capture([.sidebarFolders])
        XCTAssertNil(records.first?.fields["dismissed"], "never sent")
        try await adapter.apply(records, deleted: [], enabled: [.sidebarFolders])
        let saved = try JSONDecoder().decode(Pins.self, from: XCTUnwrap(defaults.data(forKey: key)))
        XCTAssertEqual(saved.folder(folder.id)?.dismissed, folder.dismissed)
        XCTAssertEqual(saved.folder(folder.id)?.owned, folder.owned)
    }

    /// Spaces lost with an unreadable file are not deletions for iCloud to repeat everywhere.
    func testAnUnreadableSpacesFileMarksItsSpacesAsLost() throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vane-hunt-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let manager = ProfileManager(directory: dir, sandboxed: true)
        let pid = manager.profiles[0].id, marker = ICloudJournal.lostMarker(in: dir)
        try Data("[{\"new\":1}]".utf8).write(to: ProfileManager.spacesURL(for: pid, in: dir))
        XCTAssertTrue(manager.saveSpaces([Space(name: "First", profileID: pid)], for: pid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "iCloud was never on")
        try Data("[{\"new\":1}]".utf8).write(to: ProfileManager.spacesURL(for: pid, in: dir))
        try Data("{}".utf8).write(to: ICloudJournal.file(in: dir))
        XCTAssertTrue(manager.saveSpaces([Space(name: "First", profileID: pid)], for: pid))
        XCTAssertEqual(try ICloudJournal.lost(in: dir), [pid: ICloudJournal.inSpaces])
    }

    /// Two Spaces, a pinned page and a Today page in the first, and the adapter the app uses.
    private func synced() async throws -> (store: TabStore, pin: Tab, spaces: [Space], adapter: ICloudLibraryAdapter, records: [ICloudItem]) {
        let store = self.store()
        let profile = store.profileID
        let pin = store.makeBlankTab(as: .pinned), page = store.makeBlankTab(as: .today)
        let home = try XCTUnwrap(URL(string: "https://pin.example/"))
        pin.restore(url: home, home: home, parked: Parked(title: "Inbox (3)"))
        page.restore(url: try XCTUnwrap(URL(string: "https://today.example/")), home: nil, parked: Parked(title: "Today"))
        store.tabs = [pin, page]
        store.syncShapes()
        XCTAssertTrue(store.saveCurrentSpace())
        let other = ProfileManager.shared.createSpace(name: "Other", in: profile)
        let first = try XCTUnwrap(store.currentSpace)
        let adapter = ICloudLibraryAdapter(deviceID: "hunt")
        let records = try await adapter.capture([.pinnedTabs, .sidebarFolders]).filter { $0.profileID == profile }
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.id, pin.id.uuidString)
        return (store, pin, [first, other], adapter, records)
    }

    private func edited(_ item: ICloudItem, _ key: String, _ value: some Encodable) throws -> ICloudItem {
        var item = item
        item.fields[key] = try JSONEncoder().encode(value)
        return item
    }

    /// Each sync applies every record. The Spaces behind a window came back reloaded.
    func testASyncKeepsTheLivePagesOfASpaceBehindTheWindow() async throws {
        let (store, pin, spaces, adapter, records) = try await synced()
        let live = store.tabs.map(ObjectIdentifier.init)
        store.switchTo(space: spaces[1])
        try await adapter.apply(records, deleted: [], enabled: [.pinnedTabs, .sidebarFolders])
        let renamed = try edited(records[0], "customName", "Mail")
        try await adapter.apply([renamed], deleted: [], enabled: [.pinnedTabs, .sidebarFolders])
        store.switchTo(space: spaces[0])
        XCTAssertEqual(store.tabs.map(ObjectIdentifier.init), live)
        XCTAssertEqual(pin.workspaceName, "Mail")
        // A real change to the outline still rebuilds it from disk.
        store.switchTo(space: spaces[1])
        let folder = ICloudItem(category: .sidebarFolders, id: UUID().uuidString, profileID: store.profileID,
            parentID: spaces[0].id.uuidString, fields: ["name": try JSONEncoder().encode("New"),
                "section": try JSONEncoder().encode(TabKind.pinned), "position": try JSONEncoder().encode(0)])
        try await adapter.apply([renamed, folder], deleted: [], enabled: [.pinnedTabs, .sidebarFolders])
        store.switchTo(space: spaces[0])
        XCTAssertEqual(store.pins.entries.compactMap(\.folder?.name), ["New"])
    }

    func testAPinsNewHomeReachesAnOpenWindow() async throws {
        let (store, pin, _, adapter, records) = try await synced()
        let moved = try XCTUnwrap(URL(string: "https://pin.example/new"))
        try await adapter.apply([try edited(records[0], "url", moved)], deleted: [], enabled: [.pinnedTabs])
        XCTAssertTrue(store.tabs.contains { $0 === pin })
        XCTAssertEqual(pin.pinnedURL, moved)
        XCTAssertEqual(pin.currentURL, moved, "a sleeping pin wakes on the page it now stands for")
    }

    /// "Use Page Title" on the iPhone clears the name typed on the Mac, wherever it is kept.
    func testAClearedPinNameStaysCleared() async throws {
        let (store, pin, _, adapter, records) = try await synced()
        let url = try XCTUnwrap(pin.pinnedURL)
        TidyTitles.rename(url, in: store.profileID, to: "Specs")
        XCTAssertTrue(store.saveCurrentSpace())
        try await adapter.apply([try edited(records[0], "customName", String?.none)], deleted: [], enabled: [.pinnedTabs])
        XCTAssertNil(TidyTitles.override(for: url, in: store.profileID))
        XCTAssertNil(store.workspaceLayout().tabs.first?.customName)
    }

    /// Two Macs with their own titles for one pin must not answer each other forever.
    func testOnlyATitleThatChangedHereIsSent() async throws {
        let (store, pin, _, adapter, records) = try await synced()
        TidyTitles.enabled = false
        defer { UserDefaults.vane.removeObject(forKey: "tidyTitles") }
        pin.workspaceName = ""
        let theirs = try edited(records[0], "title", "Inbox (5)")
        func title() async throws -> String {
            XCTAssertTrue(store.saveCurrentSpace())
            let item = try await ICloudPreferencesAdapter.$extensionBaseline.withValue([theirs.key: theirs]) {
                try await adapter.capture([.pinnedTabs]).first { $0.key == theirs.key }
            }
            return try JSONDecoder().decode(String.self, from: XCTUnwrap(item?.fields["title"]))
        }
        pin.title = "Inbox (3)"
        _ = try await title()
        let settled = try await title()
        XCTAssertEqual(settled, "Inbox (5)")
        pin.title = "Inbox (4)"
        let changed = try await title()
        XCTAssertEqual(changed, "Inbox (4)")
    }

    /// A store showing one Space with a live Today tab kept in another behind it.
    private func hidden() throws -> (store: TabStore, tab: Tab, spaces: [Space]) {
        let store = self.store()
        let tab = store.makeBlankTab(as: .today)
        tab.restore(url: try XCTUnwrap(URL(string: "https://calls.example/")), home: nil, parked: Parked(title: "Calls"))
        store.tabs = [tab]
        store.syncShapes()
        store.current = tab.id
        XCTAssertTrue(store.saveCurrentSpace())
        let first = try XCTUnwrap(store.currentSpace)
        let other = ProfileManager.shared.createSpace(name: "Other", in: store.profileID)
        store.switchTo(space: other)
        XCTAssertEqual(store.space(stashing: tab.id), first.id)
        return (store, tab, [first, other])
    }

    /// `window.open` from a Space behind the window lands there, not in the page being read.
    func testAPopupFromAHiddenSpaceStaysInThatSpace() throws {
        let (store, opener, spaces) = try hidden()
        let reading = store.current, shown = store.tabs.map(\.id)
        let web = store.popup(WKWebViewConfiguration(), placement: .tab(focus: true), opener: opener.id)
        XCTAssertEqual(store.current, reading)
        XCTAssertEqual(store.tabs.map(\.id), shown)
        let kept = try XCTUnwrap(store.stashes[spaces[0].id])
        XCTAssertEqual(kept.tabs.count, 2)
        XCTAssertTrue(kept.tabs[1].existingWeb === web)
        XCTAssertEqual(kept.todayShape.tabs, kept.tabs.map(\.id.uuidString))
        XCTAssertEqual(kept.fingerprint, store.fingerprint(of: spaces[0].id), "its pages are still the Space's")
    }

    /// An opener in a folder keeps the new row out of it, and ⌘1 counts what is drawn first.
    func testAPopupFromAHiddenSpacesFolderCountsWhereItIsDrawn() throws {
        let (store, opener, spaces) = try hidden()
        let folder = Folder(name: "Calls")
        store.stashes[spaces[0].id]?.todayShape = Pins(entries: [
            Pins.Entry(row: .folder(folder)),
            Pins.Entry(row: .tab(opener.id.uuidString), parent: folder.id)])
        let web = store.popup(WKWebViewConfiguration(), placement: .tab(focus: false), opener: opener.id)
        let kept = try XCTUnwrap(store.stashes[spaces[0].id])
        XCTAssertTrue(kept.tabs.first?.existingWeb === web)
        XCTAssertEqual(kept.todayShape.tabs, kept.tabs.map(\.id.uuidString))
    }

    /// With a second window showing that Space, the new tab was dropped at its next change.
    func testAPopupFromAHiddenSpaceReachesTheWindowShowingIt() throws {
        let (store, opener, spaces) = try hidden()
        let second = open(store.profileID, spaces[0], session: nil)
        let reading = second.current
        let web = store.popup(WKWebViewConfiguration(), placement: .tab(focus: true), opener: opener.id)
        XCTAssertEqual(second.current, reading)
        XCTAssertTrue(second.tabs.contains { $0.existingWeb === web })
        second.newTab(URL(string: "about:blank"))
        SharedTabs.flush()
        XCTAssertTrue(try XCTUnwrap(store.stashes[spaces[0].id]).tabs.contains { $0.existingWeb === web })
    }

    /// A sign-in tab that closed itself behind the window came back at the next launch.
    func testATabThatClosedItselfInAHiddenSpaceIsNotSaved() throws {
        let (store, tab, spaces) = try hidden()
        store.closedByScript(tab.id)
        let saved = try XCTUnwrap(ProfileManager.shared.spaces(for: store.profileID).first { $0.id == spaces[0].id })
        XCTAssertEqual(saved.tabURLs, [])
    }

    /// Windows of one profile hold the same tabs; an agent sees each once.
    func testAnAgentSeesATabSharedByTwoWindowsOnce() throws {
        let (store, tab, spaces) = try hidden()
        let second = open(store.profileID, spaces[0], session: nil)
        XCTAssertTrue(second.tabs.contains { $0 === tab }, "both hold the same tab")
        XCTAssertEqual(ControlMethods.everyTab().filter { $0.tab === tab }.count, 1)
    }

    func testDeletingAProfileTakesItsParkedPagesDown() throws {
        let (store, tab, _) = try hidden()
        let window = NSWindow()
        window.isReleasedWhenClosed = false
        store.parkedIn = window
        XCTAssertTrue(ProfileManager.shared.delete(store.profileID))
        XCTAssertFalse(TabStore.all.contains { $0 === store })
        XCTAssertTrue(tab.tornDown)
    }

    private final class Messages: NSObject, WKScriptMessageHandler {
        var bodies: [Any] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            bodies.append(message.body)
        }
    }

    /// A page with one of Vane's own scripts in it, and what the script says.
    private func page(_ html: String, script: String, name: String) async throws -> (WKWebView, Messages) {
        let messages = Messages(), configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(messages, contentWorld: .vane, name: name)
        configuration.userContentController.addUserScript(WKUserScript(
            source: script, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .vane))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        web.loadHTMLString(html, baseURL: URL(string: "https://example.com/"))
        try await compatibilityWait { !web.isLoading }
        return (web, messages)
    }

    /// TinyMCE and CKEditor 4 write their editing frame with `document.open()`: ⌘← in one went Back.
    func testAnEditorFrameWrittenByItsPageStillCountsAsTyping() async throws {
        let (web, messages) = try await page("<iframe id='f'></iframe>", script: PageFocus.script, name: PageFocus.messageName)
        _ = try await web.evaluateJavaScript("""
            const d = document.getElementById('f').contentDocument;
            d.open(); d.write('<body contenteditable>Draft</body>'); d.close();
            d.body.focus(); 0
            """)
        try await compatibilityWait { messages.bodies.contains { ($0 as? [String: Any])?["editable"] as? Bool == true } }
    }

    /// Escape and ⌘← stayed dead when a page took the field away in the middle of a word:
    /// WebKit sends no `compositionend` then.
    func testAWordAnInputMethodWasWritingEndsWithItsField() async throws {
        func composing(_ messages: Messages) -> Bool {
            messages.bodies.reduce(into: Set<String>()) { $0 = PageFocus.frames($1, in: $0) }
                .contains { $0.hasSuffix(PageFocus.composingSuffix) }
        }
        for script in ["a.style.display = 'none'", "a.disabled = true", "a.blur()",
                       "a.remove(); document.body.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', bubbles: true}))"] {
            let (web, messages) = try await page("<input id='a'>", script: PageFocus.script, name: PageFocus.messageName)
            _ = try await web.evaluateJavaScript("a.focus(); 0")
            let client = try XCTUnwrap(web as? NSTextInputClient)
            client.setMarkedText("ka", selectedRange: NSRange(location: 2, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            try await compatibilityWait { composing(messages) }
            _ = try await web.evaluateJavaScript("\(script); 0")
            try await compatibilityWait { !composing(messages) }
        }
    }

    /// Links in web components and drawings had no address at the bottom of the page.
    func testHoveringALinkInAComponentOrADrawingShowsItsAddress() async throws {
        let (web, messages) = try await page("""
            <x-card id="card"></x-card><svg><a id="drawn" href="/drawn"><circle r="5"/></a></svg>
            <script>card.attachShadow({mode: 'open'}).innerHTML = '<a href="/inside"><b>In</b></a><i>text</i>';</script>
            """, script: StatusBar.script, name: StatusBar.messageName)
        func move(_ type: String, _ element: String, to other: String = "null") async throws -> String? {
            let count = messages.bodies.count
            _ = try await web.evaluateJavaScript("""
                \(element).dispatchEvent(new MouseEvent('\(type)', {bubbles: true, composed: true, relatedTarget: \(other)})); 0
                """)
            try await compatibilityWait { messages.bodies.count > count }
            return (messages.bodies.last as? [String: Any])?["url"] as? String
        }
        let inside = try await move("mouseover", "card.shadowRoot.querySelector('b')")
        XCTAssertEqual(inside, "https://example.com/inside")
        let left = try await move("mouseout", "card.shadowRoot.querySelector('b')", to: "card.shadowRoot.querySelector('i')")
        XCTAssertNil(left, "leaving the link inside the component")
        let drawn = try await move("mouseover", "document.querySelector('circle')")
        XCTAssertEqual(drawn, "https://example.com/drawn")
    }

    /// Cutting text at a length can halve an emoji, and one failed the whole snapshot.
    func testHalfAnEmojiInAPageCanStillBeRead() async throws {
        let (web, _) = try await page("<p>Hi</p>", script: "", name: "unused")
        let text = try await PageDriver.js(web, "return 'Hi 😀'.slice(0, 4)") as? String
        XCTAssertEqual(text, "Hi \u{FFFD}")
    }

    // MARK: Keyboard

    /// What Apple's own layout tables give for a key: plain, ⇧, ⌘ and ⇧⌘.
    func testAShortcutIsReadFromTheLayoutsCommandLetters() {
        func chord(_ keys: [String], _ flags: NSEvent.ModifierFlags = .command, plain: String? = nil) -> String {
            Keybinding.chord(plain: plain ?? keys[flags.contains(.shift) ? 1 : 0], flags: flags) {
                keys[($0.contains(.shift) ? 1 : 0) + ($0.contains(.command) ? 2 : 0)]
            }
        }
        let shift: NSEvent.ModifierFlags = [.command, .shift]
        XCTAssertEqual(chord(["q", "Q", "q", "q"]), "q")
        XCTAssertEqual(chord(["й", "Й", "q", "Q"]), "q", "Russian ⌘Q")
        XCTAssertEqual(chord([",", "<", "w", "W"]), "w", "Dvorak – QWERTY ⌘")
        XCTAssertEqual(chord(["]", "}", "[", "{"], shift), "{", "Hebrew ⇧⌘[")
        XCTAssertEqual(chord(["ß", "?", "ß", "/"], shift), "?", "German keeps the shifted glyph")
        XCTAssertEqual(chord(["ц", "Ц", "w", "W"], .control), "w", "⌃W in the Tab Switcher")
        XCTAssertEqual(chord([",", "<", "w", "W"], .control), ",", "a Latin layout is what it says")
        XCTAssertEqual(chord(["й", "Й", "q", "Q"], []), "й", "typing is not a shortcut")
        XCTAssertEqual(chord(["ф", "Ф", "a", "A"], plain: "t"), "t", "an event made by hand")
    }

    /// The keys with [ and ] on a US keyboard are ğ and ü on a Turkish one.
    func testShiftCommandBracketsAreFoundByTheirPlace() {
        XCTAssertEqual(Keybindings.tabAlias(keyCode: 33, flags: [.command, .shift, .capsLock]), Keybindings.aliases[.previousTab])
        XCTAssertEqual(Keybindings.tabAlias(keyCode: 30, flags: [.command, .shift]), Keybindings.aliases[.nextTab])
        XCTAssertNil(Keybindings.tabAlias(keyCode: 33, flags: .command), "⌘Ğ is Back, by the menu")
        XCTAssertNil(Keybindings.tabAlias(keyCode: 33, flags: [.command, .shift, .option]))
        XCTAssertNil(Keybindings.tabAlias(keyCode: 34, flags: [.command, .shift]))
    }

    func testAShortcutRecordedAsARussianLetterStillWorks() throws {
        let saved = Keybindings.defaults, cached = Keybindings.cached
        defer { Keybindings.defaults = saved; Keybindings.cached = cached }
        Keybindings.defaults = try XCTUnwrap(UserDefaults(suiteName: "vane.test.\(UUID())"))
        Keybindings.cached = .init(bindings: [Command.newTab.rawValue: Keybinding("й", [.command, .option]),
                                              Command.nextTab.rawValue: Keybinding("с", .command)])
        func pressed(_ chord: String, _ plain: String, _ mods: Keybinding.Mods) -> Keybinding {
            Keybindings.recorded(Keybinding(chord, mods), plain: Keybinding(plain, mods))
        }
        XCTAssertEqual(pressed("q", "й", [.command, .option]).key, "й")
        XCTAssertEqual(pressed("w", "ц", [.command, .option]).key, "w", "nothing was recorded there")
        XCTAssertEqual(pressed("c", "с", .command).key, "c", "Copy stays Copy")
    }

    func testASpaceSetToDarkIsDarkInEveryWindowShowingIt() throws {
        let one = store()
        var space = try XCTUnwrap(one.currentSpace)
        let two = open(one.profileID, space, session: [])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        two.window = window
        defer { two.window = nil }
        space.appearance = "dark"
        one.update(space: space)
        XCTAssertEqual(window.appearance?.name, .darkAqua)
        space.appearance = nil
        one.update(space: space)
        XCTAssertNil(window.appearance)
    }

    func testAShortcutChosenAfterResetAllSurvivesARelaunch() throws {
        let saved = Keybindings.defaults, cached = Keybindings.cached
        defer { Keybindings.defaults = saved; Keybindings.cached = cached }
        Keybindings.defaults = try XCTUnwrap(UserDefaults(suiteName: "vane.test.\(UUID())"))
        Keybindings.cached = nil
        Keybindings.resetAll()
        Keybindings.set(Keybinding("d", .command), for: .favouriteTab)
        Keybindings.cached = nil        // the next launch reads the saved table
        XCTAssertEqual(Keybindings.binding(for: .favouriteTab), Keybinding("d", .command))
    }

    func testAChosenShortcutWinsOverAnotherCommandsDefault() throws {
        let saved = Keybindings.defaults, cached = Keybindings.cached
        defer { Keybindings.defaults = saved; Keybindings.cached = cached }
        Keybindings.defaults = try XCTUnwrap(UserDefaults(suiteName: "vane.test.\(UUID())"))
        let keys = Command.newTab.defaultBinding
        Keybindings.cached = Keybindings.Saved()
        XCTAssertEqual(Keybindings.command(for: keys), .newTab)
        Keybindings.cached = .init(bindings: [Command.muteTab.rawValue: keys])
        XCTAssertEqual(Keybindings.command(for: keys), .muteTab)
    }

    func testUseSelectionForFindReadsThePageAndItsFieldsButNoPassword() async throws {
        let (web, _) = try await page("<p id='p'>Some words</p><input id='i' value='in a field'><input id='s' type='password' value='secret'>",
                                      script: "", name: "unused")
        func selected(_ script: String) async throws -> String? {
            _ = try await web.evaluateJavaScript(script + "; 0")
            return try await web.evaluateJavaScript(Find.selectionScript) as? String
        }
        let words = try await selected("getSelection().selectAllChildren(p)")
        XCTAssertEqual(words, "Some words")
        let field = try await selected("i.focus(); i.setSelectionRange(5, 10)")
        XCTAssertEqual(field, "field")
        let secret = try await selected("s.focus(); s.select()")
        XCTAssertEqual(secret, "")
    }

    // MARK: Text and addresses

    func testALongDownloadNameFitsOnDiskInAnyScript() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (name, ending) in [(String(repeating: "각", count: 200) + ".pdf", ".pdf"), (String(repeating: "ế", count: 200) + ".tar.gz", ".tar.gz"),
                               (String(repeating: "a", count: 300), "a"), ("eyJ." + String(repeating: "x", count: 342), "x")] {
            for expected in ["", " 2"] {
                let file = Downloads.uniqueDestination(in: folder, suggested: name)
                XCTAssertTrue(file.lastPathComponent.hasSuffix(expected + (expected.isEmpty || ending.hasPrefix(".") ? ending : "")), file.lastPathComponent)
                XCTAssertNoThrow(try Data().write(to: file))
            }
        }
        XCTAssertEqual(FileName.parts("logs.tar.gz").ext, ".tar.gz")
        XCTAssertEqual(FileName.safe(".zsh\u{202E}rc"), "zshrc")
    }

    func testALinkWithBracketsKeepsItsOwnEscapes() throws {
        let page = URL(string: "https://e.com/a/b")
        for (link, expected) in [
            ("?f[0]=color%3Ared&q=a%20b", "https://e.com/a/b?f%5B0%5D=color%3Ared&q=a%20b"),
            ("/w[1]?u=https://x.com/%20", "https://e.com/w%5B1%5D?u=https://x.com/%20"),
            ("//münchen.de/a%20[b]", "https://xn--mnchen-3ya.de/a%20%5Bb%5D"),
            ("https://x.com/p?f[s]=in%20progress", "https://x.com/p?f%5Bs%5D=in%20progress"),
            ("../c", "https://e.com/c"),
        ] { XCTAssertEqual(URL(page: link, relativeTo: page)?.absoluteString, expected) }
    }

    func testADeviceOnTheNetworkIsAnAddress() throws {
        for (typed, expected) in [("raspberrypi:8123/lovelace", "http://raspberrypi:8123/lovelace"), ("nas:5000", "http://nas:5000"),
                                  ("baidu。com", "https://baidu.com")] {
            XCTAssertEqual(Search.url(for: typed)?.absoluteString, expected)
        }
        XCTAssertFalse(AddressText.looksLikeHost("16:9"))
        XCTAssertFalse(AddressText.looksLikeHost("nas"))
        XCTAssertFalse(AddressText.looksLikeHost("你好。世界"), "a sentence")
        XCTAssertNil(HTTPSOnly.upgrade(try XCTUnwrap(URL(string: "http://nas/")), profileID: UUID()))
        XCTAssertNotNil(HTTPSOnly.upgrade(try XCTUnwrap(URL(string: "http://0x08080808/")), profileID: UUID()))
        for (given, expected) in [("localhost:3000", "http://localhost:3000"), ("192.168.1.10:8080", "http://192.168.1.10:8080"), ("x.com", "https://x.com"),
                                  ("x.com/?next=https://y.com", "https://x.com/?next=https://y.com"), ("about:blank", "about:blank")] {
            XCTAssertEqual(try ControlMethods.webURL(given).absoluteString, expected)
        }
        for refused in ["javascript:alert(1)", "file:///etc/hosts", "vane://settings", ""] { XCTAssertThrowsError(try ControlMethods.webURL(refused), refused) }
    }

    func testInstantLinksKeepsAnAddressAndANumberWhole() {
        XCTAssertEqual(InstantLinks.split("https://www.google.com/maps/@41.0082,28.9784,12z"), ["https://www.google.com/maps/@41.0082,28.9784,12z"])
        XCTAssertEqual(InstantLinks.split("1,5 euro in dollars, weather"), ["1,5 euro in dollars", "weather"])
        XCTAssertEqual(InstantLinks.split("https://a.com, https://b.com"), ["https://a.com", "https://b.com"])
        XCTAssertEqual(InstantLinks.split("a.com,b.com"), ["a.com", "b.com"])
        XCTAssertEqual(InstantLinks.split("github.com/a,github.com/b"), ["github.com/a", "github.com/b"])
    }

    func testTheMediaTrayKeepsJoinedLetters() {
        for title in ["❤️‍🔥 Live", "👩‍💻 Coding", "می‌خواهم"] { XCTAssertEqual(MediaTray.clean(title), title) }
    }

    func testHTTPSExceptionsTellAnOpenPrivacyPane() {
        let private_ = Profile.incognito.id
        defer { HTTPSOnly.forgetAll(profileID: private_) }
        for change in [{ HTTPSOnly.allow(host: "plain.test", profileID: private_) },
                       { HTTPSOnly.forget(host: "plain.test", profileID: private_) },
                       { HTTPSOnly.forgetAll(profileID: private_) }] {
            let before = SiteChanges.shared.revision
            change()
            XCTAssertGreaterThan(SiteChanges.shared.revision, before)
        }
    }

    func testAStoreCheckWithoutANetworkIsNotAnExtensionProblem() {
        XCTAssertTrue(ExtensionHost.isConnectionLoss(URLError(.notConnectedToInternet)))
        XCTAssertTrue(ExtensionHost.isConnectionLoss(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
        XCTAssertFalse(ExtensionHost.isConnectionLoss(URLError(.serverCertificateUntrusted)))
        XCTAssertFalse(ExtensionHost.isConnectionLoss(CancellationError()))
    }
}
