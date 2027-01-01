import AppKit
import vane
import VaneLiveFolders

/// The catalog the socket answers. There is deliberately no method that quits Vane, deletes
/// browsing data, reads or fills saved passwords, installs extensions or changes a setting
/// outside `AgentSettings`' short list:
/// what isn't here can't be asked for. `vane methods` prints this list.
@MainActor enum ControlMethods {
    /// What a request does to the user's pages and tabs, which decides the control pill.
    enum Touch: String { case nothing, reads, acts }

    struct Method {
        let name: String
        let summary: String
        /// `reads` and `acts` show the control pill; `acts` says so more loudly.
        let touch: Touch
        let run: @MainActor (ControlRequest) async throws -> Any?

        init(name: String, summary: String, _ touch: Touch, run: @escaping @MainActor (ControlRequest) async throws -> Any?) {
            self.name = name; self.summary = summary; self.touch = touch; self.run = run
        }

        /// A `wait --fn` runs the agent's script in the page, which can do anything.
        func touch(_ request: ControlRequest) -> Touch {
            name == "browse.wait" && request.string("fn") != nil ? .acts : touch
        }
    }

    static func find(_ name: String) -> Method? { all.first { $0.name == name } }

    static let all: [Method] = app + [ControlEvents.method] + PageDriver.methods

    private static let app: [Method] = [
        Method(name: "methods", summary: "this list", .nothing) { _ in
            all.map { ["name": $0.name, "summary": $0.summary, "touch": $0.touch.rawValue] }
        },
        Method(name: "tabs.list", summary: "tabs [space]", .reads) { request in
            let space: Space? = try request.string("space").map { try Self.space(named: $0) }
            return everyTab().filter { space == nil || $0.space?.id == space?.id }.map(describe)
        },
        Method(name: "windows.list", summary: "browser windows", .reads) { _ in
            stores().filter { !$0.isParked }.map { store in
                ["id": label(window: store), "title": store.window?.title ?? "", "key": store.window?.isKeyWindow == true,
                 "space": store.currentSpace?.name ?? "", "tabs": store.tabs.count, "private": store.isPrivate]
            }
        },
        Method(name: "spaces.list", summary: "Spaces of every profile", .reads) { _ in
            let current = Set(stores().filter { !$0.isParked }.compactMap(\.currentSpaceID))
            return allSpaces().map { ["id": $0.id.uuidString, "name": $0.name, "current": current.contains($0.id)] }
        },
        Method(name: "tabs.open", summary: "url [space] [background] [new]", .acts) { request in
            let url = try webURL(request.require("url"))
            let background = request.bool("background")
            let space: Space? = try request.string("space").map { try Self.space(named: $0) }
            // A tab already showing the url is reused, unless `new`: only one of the profile
            // the new tab would open in (the Space's, else the front window's).
            let profile = space?.profileID ?? front(little: false)?.profileID, shownBefore = front(little: false)?.currentSpaceID
            if !request.bool("new"), let found = everyTab().first(where: {
                $0.store.profileID == profile && (space == nil || $0.space?.id == space?.id)
                    && $0.tab.currentURL.map(sameURL(url)) == true
            }) {
                if !background, !Windows.reveal(found.tab, in: found.store) {
                    throw ControlError.refused("\(label(tab: found.tab)) can't be shown; pass --new for another tab")
                }
                let moved = !background && found.space.map { $0.id != shownBefore } == true
                return try await PageDriver.opened(found.tab, request, loading: false, notes: ["already open, so it was not loaded again "
                    + "(`vane browse reload` does; --new opens another)" + (moved ? "; the window now shows the Space \(found.space?.name ?? "")" : "")])
            }
            let tab: Tab
            if background, let space, showing(space) == nil, let store = Windows.current(in: space.profileID) {
                // Behind the window: what the person is looking at stays.
                if let hidden = store.openHidden(url, in: space) {
                    tab = hidden
                } else {
                    // Its tabs are only on disk until a window has shown it once: show it, and go back.
                    let shown = store.currentSpace, palette = store.palette
                    store.switchTo(space: space)
                    tab = store.newBlankTab(focus: false, loading: url)
                    if let shown { store.switchTo(space: shown) }
                    if store.palette != palette { store.palette = palette }
                }
            } else if let store = try storeShowing(space) {
                // The command bar an empty window opens with would sit over the new page.
                if !background, store.palette != nil { store.palette = nil }
                tab = store.newBlankTab(focus: !background, loading: url)
            } else {
                // The new window selects the url's tab, which is not the last one when the Space had it already.
                guard let opened = Windows.open(urls: [url], space: space, focus: false).active else {
                    throw ControlError.refused("the new window didn't open that page")
                }
                tab = opened
            }
            return try await PageDriver.opened(tab, request)
        },
        Method(name: "tabs.close", summary: "tab", .acts) { request in
            let (tab, store) = try tab(request.require("tab"))
            if let popup = popup(tab) { popup.window?.close(); return nil }
            if store.closeHidden(tab.id) { return nil }
            try onStrip(tab, store)
            if request.bool("unpin") { store.move(tab.id, to: .today) }
            store.close(tab.id)
            // A pinned tab closes as its row's × does: the page goes first, then the pin, and only then the tab.
            guard store.tabs.contains(where: { $0 === tab }) else { return nil }
            return "\(label(tab: tab)) " + (tab.kind == .today ? "is unpinned and still open" : "stays in the sidebar, as a pinned or favourite tab does; --unpin closes it for good")
        },
        Method(name: "activate", summary: "tab or space", .acts) { request in
            let target = try request.require("target")
            let awake = Set(everyTab().filter { $0.tab.existingWeb != nil }.map(\.tab.id))
            // A tab's id, then a Space's name, then a tab by site or title.
            let named = try? ControlMethods.space(named: target)
            var found: (Tab, TabStore)?
            do { found = try tab(target, bySite: named == nil) } catch let error as ControlError where error.code == "ambiguous_tab" || named == nil && !bySite(target) {
                throw error
            } catch {}
            if let (tab, store) = found {
                ControlTabs.hold(tab, for: request.agent)
                if let popup = popup(tab) { popup.window?.makeKeyAndOrderFront(nil); return nil }
                guard Windows.reveal(tab, in: store) else { throw ControlError.refused("\(target) can't be shown") }
                return awake.contains(tab.id) ? nil : try await PageDriver.woken(tab)
            }
            guard let space = named else {
                throw ControlError("no_tab", "no tab or Space \(target); a tab goes by its id or its site (github.com): `vane tabs` and `vane spaces` list them")
            }
            // As the Spaces menu does: a Space of another profile moves the front window there.
            guard let store = try storeShowing(space) ?? front(little: false) else { throw ControlError.refused("no window can show \(space.name)") }
            let window = store.window
            store.switchTo(space: space)
            window?.makeKeyAndOrderFront(nil)
            if let tab = front(little: false)?.active { ControlTabs.hold(tab, for: request.agent) }
            guard let tab = front(little: false)?.active, !awake.contains(tab.id) else { return nil }
            return try await PageDriver.woken(tab)
        },
        Method(name: "tabs.move", summary: "tab, space | folder | pin | unpin", .acts) { request in
            let (tab, store) = try tab(request.require("tab"))
            try onStrip(tab, store)
            if let name = request.string("space") {
                let target = try space(named: name, in: store.profileID)
                guard target.id != store.currentSpaceID else { return nil }
                await SpaceToolsHooks.moveTabsAsync([tab.id], target.id, .today, store)   // no question to the user
                guard !store.tabs.contains(where: { $0 === tab }) else {
                    throw ControlError.refused("\(label(tab: tab)) can't be moved to \(target.name)")
                }
            } else if let name = request.string("folder") {
                store.move(tab.id, into: try folder(named: name, in: store))
            } else if request.bool("pin") {
                store.move(tab.id, to: .pinned)
            } else if request.bool("unpin") {
                store.move(tab.id, to: .today)
            } else {
                throw ControlError.bad("say where: space, folder, pin or unpin")
            }
            return nil
        },
        Method(name: "folders.new", summary: "name, [tabs]: a pinned folder in the front window's Space, tabs moved in", .acts) { request in
            guard let name = TabActions.cleanName(try request.require("name")) else { throw ControlError.bad("name the folder") }
            let tabs = (request.params["tabs"] as? [String] ?? []).map { try? tab($0) }
            guard let store = tabs.first??.1 ?? front(little: false) else { throw ControlError.refused("no window to make a folder in") }
            // A Little Vane keeps no pins: the folder would be gone at the next launch.
            guard !store.isLittle else { throw ControlError.refused("Little Vane has no folders; move the tabs to a window first") }
            try unused(folder: name, in: store)
            // All checked before anything is made, so a bad tab leaves no half-filled folder.
            let ids = try zip(request.params["tabs"] as? [String] ?? [], tabs).map { raw, found in
                guard let (tab, owner) = found else { throw ControlError("no_tab", "no tab \(raw); `vane tabs` lists them") }
                guard owner === store, store.tabs.contains(where: { $0.id == tab.id }) else {
                    throw ControlError.refused("\(raw) isn't in the same window and Space as the others")
                }
                return tab.id
            }
            guard let made = store.newFolder() else { throw ControlError.refused("no room for a folder there") }
            store.renamingFolder = nil
            store.pins.edit(folder: made.id) { $0.name = name }
            store.savePins()
            ids.forEach { store.move($0, into: made.id) }
            return nil
        },
        Method(name: "folders.rename", summary: "name, to: a folder in the front window's Space", .acts) { request in
            guard let store = front(little: false) else { throw ControlError.refused("no window is open") }
            let id = try folder(named: request.require("name"), in: store)
            guard let to = TabActions.cleanName(try request.require("to")) else { throw ControlError.bad("name the folder") }
            if to.caseInsensitiveCompare(try request.require("name")) != .orderedSame { try unused(folder: to, in: store) }
            store.pins.edit(folder: id) { $0.name = to }
            store.savePins()
            return nil
        },
        Method(name: "folders.newLive", summary: "name, feed | prs | issues: a folder that fills itself, in the front window's Space", .acts) { request in
            guard let name = TabActions.cleanName(try request.require("name")) else { throw ControlError.bad("name the folder") }
            let gitHub = try gitHubSource(request)
            guard let store = front(little: false) else { throw ControlError.refused("no window to make a folder in") }
            guard !store.isLittle else { throw ControlError.refused("Little Vane has no folders; open a window first") }
            let space = store.currentSpaceID
            let source: LiveSource
            if let gitHub {
                // Never a sign-in from here: that is the person's to start.
                if let problem = await LiveFolders.gitHubProblem(store.profileID) { throw ControlError.refused(problem) }
                source = gitHub
            } else {
                switch await Feeds.resolve(try request.require("feed"), profileID: store.profileID) {
                case .success(let (feed, _)): source = .feed(feed)
                case .failure(let trouble): throw ControlError.refused(Feeds.problem(creating: trouble))
                }
            }
            // The lookup took a while: Stop, a closed window or another Space since means no folder.
            try Task.checkCancellation()
            guard stores().contains(where: { $0 === store }), store.window != nil, !store.isParked,
                  store.currentSpaceID == space else {
                throw ControlError.refused("the window changed Space or closed while Vane was checking; try again")
            }
            guard store.newLiveFolder(named: name, source: source) != nil else { throw ControlError.refused("no room for a folder there") }
            return nil
        },
        Method(name: "spaces.new", summary: "name: a Space in the front window's profile (the window stays where it is)", .acts) { request in
            guard let name = TabActions.cleanName(try request.require("name")) else { throw ControlError.bad("name the Space") }
            guard let store = front(little: false) else { throw ControlError.refused("no window to take the profile from") }
            guard !allSpaces().contains(where: { $0.profileID == store.profileID && $0.name.caseInsensitiveCompare(name) == .orderedSame })
            else { throw ControlError.refused("a Space named \(name) already exists") }
            _ = ProfileManager.shared.createSpace(name: name, in: store.profileID)
            rebuild() // the Spaces menu, and the new one's ⌃ number
            return nil
        },
        Method(name: "spaces.rename", summary: "name, to", .acts) { request in
            var space = try space(named: request.require("name"))
            guard let to = TabActions.cleanName(try request.require("to")) else { throw ControlError.bad("name the Space") }
            guard !allSpaces().contains(where: { $0.profileID == space.profileID && $0.id != space.id && $0.name.caseInsensitiveCompare(to) == .orderedSame })
            else { throw ControlError.refused("a Space named \(to) already exists") }
            guard let store = TabStore.all.first(where: { $0.profileID == space.profileID && !$0.isPrivate }) else { throw ControlError.refused("no window of that Space's profile is open") }
            space.name = to
            store.update(space: space)
            rebuild()
            return nil
        },
        Method(name: "settings.list", summary: "the settings an agent may change, with their values", .nothing) { _ in
            AgentSettings.all.map { ["key": $0.key, "value": $0.value, "choices": $0.choices, "summary": $0.summary] }
        },
        Method(name: "settings.set", summary: "key, value: one of `settings.list`", .acts) { request in
            let key = try request.require("key"), value = try request.require("value")
            guard let setting = AgentSettings.all.first(where: { $0.key == key }) else {
                throw ControlError.refused("\(key) isn't a setting agents may change; `vane settings` lists them")
            }
            guard setting.choices.contains(value) else {
                throw ControlError.bad("\(key) takes \(setting.choices.joined(separator: ", "))")
            }
            setting.write(value)
            return nil
        },
        Method(name: "commands.list", summary: "command bar actions `run` can take, for the front window", .nothing) { _ in
            guard let store = front() else { throw ControlError.refused("no browser window is open") }
            return paletteCommands(store).map { ["id": $0.id, "title": $0.title] }
        },
        Method(name: "commands.run", summary: "name (title or id)", .acts) { request in
            let name = try request.require("name")
            // Menu commands act on `Windows.current`, which can be a private window: none is run then.
            guard let store = Windows.current, ControlMethods.stores().contains(where: { $0 === store }) else {
                throw ControlError.refused("the front window is private or not a browser window; commands run only in ordinary windows")
            }
            guard let command = paletteCommands(store).first(where: {
                $0.id == name || $0.title.caseInsensitiveCompare(name) == .orderedSame
            }) else { throw ControlError.bad("no command \(name) can be run; `vane commands` lists them") }
            let before = front(little: false)?.active?.id
            command.run()
            // A tab the command brought in front is the agent's now, as one it activates is.
            if let tab = front(little: false)?.active, tab.id != before { ControlTabs.hold(tab, for: request.agent) }
            return command.id == Command.newTab.rawValue ? "opened the command bar, which makes no tab yet; `vane open URL` opens a page in a new one" : command.title
        },
        Method(name: "state", summary: "[sidebar|library|space|window] UI state, for testing Vane", .reads) { request in
            try state(request.string("part"))
        },
    ]

    // MARK: Command bar

    /// The command-bar rows `vane run` may take, by id: moving around (navigation, tabs,
    /// Spaces, panes), showing and hiding the sidebar, toolbar and panels, and rearranging
    /// tabs without closing them. Nothing that writes the clipboard, opens a private window,
    /// closes, clears or archives tabs, changes settings, turns on developer mode or the
    /// inspector, sends a page anywhere or needs a person at a sheet. docs/CLI.md lists it.
    static let runnableCommands: Set<String> = Set([
        Command.newTab, .reopenClosedTab, .reload, .hardReload, .back, .forward, .find,
        .zoomIn, .zoomOut, .actualSize, .showReader, .muteTab, .pauseAllMedia,
        .pinTab, .favouriteTab, .addSplit, .removeSplit, .nextPane,
        .toggleSidebar, .toggleToolbar, .nextSpace, .previousSpace,
        .showLibrary, .viewArchive, .viewHistory, .showDownloads,
    ].map(\.rawValue)).union(["Duplicate Tab", "New Folder"])

    static func runnable(_ id: String) -> Bool { runnableCommands.contains(id) || id.hasPrefix("moveToSpace:") }

    private static func paletteCommands(_ store: TabStore) -> [PaletteCommand] {
        PaletteCommand.all(for: store).filter { runnable($0.id) }
    }

    // MARK: Names

    /// Kept across launches, as the tabs are: an id an agent noted down never names another tab.
    private static var tabLabels: [UUID: Int] = (UserDefaults.vane.dictionary(forKey: labelsKey) as? [String: Int] ?? [:])
        .reduce(into: [:]) { labels, row in UUID(uuidString: row.key).map { labels[$0] = row.value } }
    private static let labelsKey = "controlTabLabels"
    private static var windowLabels: [UUID: Int] = [:]

    /// `t3`, stable for the life of the tab.
    static func label(tab: Tab) -> String { label(id: tab.id) }

    static func label(id: UUID) -> String {
        if let n = tabLabels[id] { return "t\(n)" }
        let n = (tabLabels.values.max() ?? 0) + 1
        tabLabels[id] = n
        // The oldest go once there are many: a tab that old is closed, or gets a new id.
        if tabLabels.count > 5000 { for old in tabLabels.sorted(by: { $0.value < $1.value }).prefix(1000) { tabLabels[old.key] = nil } }
        UserDefaults.vane.set(Dictionary(uniqueKeysWithValues: tabLabels.map { ($0.key.uuidString, $0.value) }), forKey: labelsKey)
        return "t\(n)"
    }

    /// A profile's tabs kept behind another's in one window (`isParked`) are in that window.
    static func label(window held: TabStore) -> String {
        let store = held.parkedIn.flatMap { window in TabStore.all.first { $0.window === window } } ?? held
        if let n = windowLabels[store.windowID] { return "w\(n)" }
        let n = windowLabels.count + 1
        windowLabels[store.windowID] = n
        return "w\(n)"
    }

    /// Ordinary windows and Little Vanes. Private windows stay out of an agent's sight.
    static func stores() -> [TabStore] { TabStore.all.filter { !$0.isPrivate } }

    /// The window an agent's request means when it names none: the key one, else the
    /// frontmost ordinary one, and never a private window. `Windows.current` and
    /// `Windows.main` both hand back a private window when it is in front.
    static func front(little: Bool = true) -> TabStore? {
        let open = stores().filter { !$0.isParked && $0.window != nil && (little || !$0.isLittle) }
        // Asked from a terminal, so usually no window is key: the one in front, not the newest.
        let ordinary = open.filter { !$0.isLittle }
        return open.first { $0.window?.isKeyWindow == true } ?? Windows.front(ordinary.isEmpty ? open : ordinary)
    }

    struct Located { let tab: Tab; let store: TabStore; let space: Space? }

    /// Each tab once. Windows of one profile hold the same tabs; the one showing it counts.
    static func everyTab() -> [Located] {
        func distance(_ found: Located) -> Int {
            guard found.store.window != nil, found.store.tabs.contains(where: { $0 === found.tab }) else { return 3 }
            guard found.store.onScreenTabs.contains(where: { $0 === found.tab }) else { return 2 }
            return found.store.ownsPage(found.tab) ? 0 : 1
        }
        var rows: [Located] = [], at: [ObjectIdentifier: Int] = [:]
        for found in everyHeldTab() {
            if let i = at[ObjectIdentifier(found.tab)] {
                if distance(found) < distance(rows[i]) { rows[i] = found }
            } else {
                at[ObjectIdentifier(found.tab)] = rows.count
                rows.append(found)
            }
        }
        return rows
    }

    /// The window of its own a page opened for `tab`, such as a site's sign-in.
    static func popup(_ tab: Tab) -> WebsitePopupWindow? { WebsitePopupWindow.live.first { $0.tab === tab } }

    private static func everyHeldTab() -> [Located] {
        // Not a video or call window, which shows a page that has a tab already.
        let popups = WebsitePopupWindow.live.filter { !$0.tab.isPrivate && !$0.isPictureInPicture }.compactMap { popup in
            (popup.origin ?? front()).map { Located(tab: popup.tab, store: $0, space: nil) }
        }
        return popups + stores().flatMap { store in
            // A locked folder's tabs don't exist for an agent, as for extensions.
            store.everyTab.filter { !store.isTabLocked($0.id) }.map { tab in
                let id = store.space(stashing: tab.id) ?? store.currentSpaceID
                return Located(tab: tab, store: store, space: store.spaces.first { $0.id == id })
            }
        }
    }

    /// `t3` or a tab's UUID; with `bySite`, also its site (`ControlTabMatch`, which takes
    /// only one exact site for a command that `acts`), which `--tab` takes. Closing and
    /// moving take only tab ids.
    /// Whether `name` picks a tab by site rather than naming it.
    static func bySite(_ name: String) -> Bool { name.wholeMatch(of: /t\d+/) == nil && UUID(uuidString: name) == nil }

    static func tab(_ name: String, bySite: Bool = false, acts: Bool = true) throws -> (Tab, TabStore) {
        if name == "active", let store = front(), let tab = store.active { return (tab, store) }
        let tabs = everyTab()
        if !bySite || !Self.bySite(name) {
            let id = name.hasPrefix("t") ? Int(name.dropFirst()).flatMap { n in tabLabels.first { $0.value == n }?.key }
                : UUID(uuidString: name)
            guard let id, let found = tabs.first(where: { $0.tab.id == id }) else {
                throw ControlError("no_tab", "no tab \(name); `vane tabs` lists them")
            }
            return (found.tab, found.store)
        }
        let found = tabs[try ControlTabMatch.pick(name, from: tabs.map {
            candidate($0.tab, active: $0.store.current == $0.tab.id && $0.store.window != nil)
        }, exact: acts)]
        return (found.tab, found.store)
    }

    static func candidate(_ tab: Tab, active: Bool = false) -> ControlTabMatch.Candidate {
        ControlTabMatch.Candidate(label: label(tab: tab), host: tab.currentURL?.host() ?? "", title: tab.title, active: active, lastActive: tab.lastActive)
    }

    /// `tab` also finds tabs in Spaces behind the window, which closing and moving don't reach.
    private static func onStrip(_ tab: Tab, _ store: TabStore) throws {
        guard popup(tab) == nil else { throw ControlError.refused("\(label(tab: tab)) is a pop-up window, which has no place in the sidebar") }
        guard store.tabs.contains(where: { $0.id == tab.id }) else {
            throw ControlError.refused("\(label(tab: tab)) isn't in its window's current Space; activate it first")
        }
    }

    /// The same page, whether or not either spelling ends its host with `/`.
    private static func sameURL(_ a: URL) -> (URL) -> Bool {
        { b in
            func key(_ u: URL) -> String { u.path().isEmpty ? u.absoluteString + "/" : u.absoluteString }
            return key(a) == key(b)
        }
    }

    private static func describe(_ found: Located) -> [String: Any] {
        let tab = found.tab
        let row = tab.id.uuidString
        // A Space the window keeps behind the one it shows has folders of its own.
        let stash = found.store.stashes.values.first { stash in stash.tabs.contains { $0.id == tab.id } }
        let folder = stash.map { $0.pins.folder(holding: row) ?? $0.todayShape.folder(holding: row) }
            ?? found.store.pins.folder(holding: row) ?? found.store.todayShape.folder(holding: row)
        return ["id": label(tab: tab), "title": tab.title, "url": tab.currentURL?.absoluteString ?? "",
                "space": found.space?.name ?? "", "kind": popup(tab) == nil ? "\(tab.kind)" : "popup", "window": label(window: found.store),
                "active": found.store.current == tab.id && found.store.window != nil,
                "folder": folder?.name ?? ""]
    }

    /// The GitHub search `folders.newLive` asks for, or nil when it asks for a feed.
    /// Filters are the sheet's own, spelled `review-requested`.
    static func gitHubSource(_ request: ControlRequest) throws -> LiveSource? {
        let given = ["feed", "prs", "issues"].filter { request.string($0) != nil }
        guard given.count == 1, let kind = given.first else { throw ControlError.bad("give one of feed, prs or issues") }
        guard kind != "feed" else { return nil }
        // Issues have no reviews: that folder would always be empty.
        let filters = GitHubQuery.Filter.allCases.filter { kind == "prs" || $0 != .reviewRequested }
        func spelled(_ filter: GitHubQuery.Filter) -> String {
            filter.rawValue.replacing(/[A-Z]/) { "-" + $0.output.lowercased() }
        }
        guard let filter = filters.first(where: { spelled($0) == request.string(kind)?.lowercased() }) else {
            throw ControlError.bad("\(kind) takes one of: " + filters.map(spelled).joined(separator: ", "))
        }
        let query = GitHubQuery(filter: filter)
        return kind == "issues" ? .issues(query) : .github(query)
    }

    /// A pinned folder in `store`'s current Space, by name (case ignored); refused when two share it.
    private static func folder(named name: String, in store: TabStore) throws -> UUID {
        let matches = store.pins.entries.compactMap(\.folder).filter {
            $0.name.caseInsensitiveCompare(name) == .orderedSame && !store.isTabLocked($0.id)
        }
        guard matches.count < 2 else { throw ControlError.refused("\(matches.count) folders are named \(name); rename one in the sidebar") }
        guard let found = matches.first else {
            throw ControlError("no_folder", "no folder \(name) in this Space; `vane folder new \(name)` makes one")
        }
        return found.id
    }

    /// Two folders of one name could neither be used nor told apart by it.
    private static func unused(folder name: String, in store: TabStore) throws {
        guard !store.pins.entries.compactMap(\.folder).contains(where: { !store.isTabLocked($0.id) && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw ControlError.refused("a folder named \(name) already exists in this Space")
        }
    }

    private static func allSpaces() -> [Space] {
        ProfileManager.shared.profiles.flatMap { ProfileManager.shared.spaces(for: $0.id) }
    }

    /// Profiles can each have a Space of this name: `profile`'s comes first, else the front window's.
    static func space(named name: String, in profile: UUID? = nil) throws -> Space {
        let spaces = allSpaces(), profile = profile ?? front(little: false)?.profileID
        let named = spaces.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard let space = spaces.first(where: { $0.id.uuidString == name })
                ?? named.first(where: { $0.profileID == profile }) ?? named.first else {
            throw ControlError("no_space", "no Space \(name); `vane spaces` lists them")
        }
        return space
    }

    private static func showing(_ space: Space) -> TabStore? {
        stores().first { $0.currentSpaceID == space.id && $0.window != nil }
    }

    /// The window to put a tab in: the front one, switched to `space` if one is named.
    /// Nil when no window of that profile is open.
    private static func storeShowing(_ space: Space?) throws -> TabStore? {
        guard let space else { return front(little: false) }
        if let store = showing(space) { return store }
        guard let store = Windows.current(in: space.profileID) else { return nil }
        store.switchTo(space: space)
        return store
    }

    /// Only web addresses: no javascript:, file: or Vane's own pages. One without a scheme gets
    /// the address bar's: http for a host on this Mac or network, https otherwise.
    static func webURL(_ text: String) throws -> URL {
        // `/item/42` would open a site named `item`.
        guard !text.hasPrefix("/"), !text.hasPrefix("?"), !text.hasPrefix("#") else {
            throw ControlError.bad("\(text) is only a path; give the whole address (`vane browse get attr SEL href` prints a link's)")
        }
        guard let url = Search.address(text), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme) || url.absoluteString == "about:blank" else {
            throw ControlError.refused("only http, https and about:blank can be opened")
        }
        return url
    }

    // MARK: State

    /// A section's tab titles for `state`. A locked folder's tabs are left out, as from `vane tabs`.
    static func sidebarTitles(_ store: TabStore, _ kind: TabKind) -> [String] {
        store.tabs.filter { $0.kind == kind && !store.isTabLocked($0.id) }.map(\.title)
    }

    private static func state(_ part: String?) throws -> [String: Any] {
        guard let store = front() else { throw ControlError.refused("no browser window is open") }
        func titles(_ kind: TabKind) -> [String] { sidebarTitles(store, kind) }
        let parts: [String: () -> Any] = [
            "window": {
                ["id": label(window: store), "key": store.window?.isKeyWindow == true,
                 "frame": store.window.map { NSStringFromRect($0.frame) } ?? "",
                 "commandBarOpen": store.palette != nil, "findOpen": store.findOpen, "little": store.isLittle]
            },
            "sidebar": {
                ["shown": store.sidebarShown, "favourites": titles(.favourite), "pinned": titles(.pinned),
                 "today": titles(.today), "active": store.active.map { label(tab: $0) } ?? ""]
            },
            "library": { ["open": store.libraryOpen] },
            "space": { ["current": store.currentSpace?.name ?? "", "strip": store.strip.map(\.name)] },
        ]
        if let part {
            guard let value = parts[part] else { throw ControlError.bad("state parts: sidebar, library, space, window") }
            return [part: value()]
        }
        return parts.mapValues { $0() }
    }
}

/// The settings `vane settings set` may change: how Vane looks, sounds and helps, nothing
/// that touches privacy, security, accounts, sync, data, extensions or agent control itself.
/// Each reads and writes the same defaults key its Settings control does, so the change is live.
@MainActor enum AgentSettings {
    struct Setting {
        let key: String
        let summary: String
        let choices: [String]
        let read: () -> String
        let write: (String) -> Void
        var value: String { read() }
    }

    private static func flag(_ key: String, _ summary: String, default on: Bool) -> Setting {
        Setting(key: key, summary: summary, choices: ["on", "off"],
                read: { (UserDefaults.vane.object(forKey: key) as? Bool ?? on) ? "on" : "off" },
                write: { UserDefaults.vane.set($0 == "on", forKey: key) })
    }

    static var all: [Setting] {
        [
            Setting(key: "batterySaver", summary: "Battery Saver", choices: BatterySaver.Mode.allCases.map(\.rawValue),
                    read: { BatterySaver.shared.mode.rawValue },
                    write: { BatterySaver.Mode(rawValue: $0).map(BatterySaver.shared.setMode) }),
            // Built-in engines only: a custom one is a URL template, which is the user's to add.
            Setting(key: "searchEngine", summary: "Search engine", choices: Search.builtIn.map(\.id),
                    read: { Search.current.id },
                    write: { id in Search.builtIn.first { $0.id == id }.map { Search.current = $0 } }),
            flag("warnBeforeQuit", "Warn before quitting", default: true),
            flag(InteractionSounds.preferenceKey, "Interaction sounds", default: false),
            flag(TrackpadHaptics.preferenceKey, "Trackpad haptics", default: true),
            flag(TabPreviewCard.key, "Show tab previews on hover", default: true),
            flag("linkPreviews", "Link previews", default: true),
            flag("instantLinks", "Instant Links", default: true),
            flag("tidyTitles", "Tidy Titles", default: true),
            flag("tidyTabs", "Tidy Tabs", default: true),
        ]
    }
}
