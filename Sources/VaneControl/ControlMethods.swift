import AppKit
import vane

/// The catalog the socket answers. There is deliberately no method that quits Vane, deletes
/// browsing data, reads or fills saved passwords, changes settings or installs extensions:
/// what isn't here can't be asked for. `vane methods` prints this list.
@MainActor enum ControlMethods {
    struct Method {
        let name: String
        let summary: String
        /// Shows the control pill. Reads (lists, snapshots, screenshots) don't.
        let mutates: Bool
        let run: @MainActor (ControlRequest) async throws -> Any?
    }

    static func find(_ name: String) -> Method? { all.first { $0.name == name } }

    static let all: [Method] = app + PageDriver.methods

    private static let app: [Method] = [
        Method(name: "methods", summary: "this list", mutates: false) { _ in
            all.map { ["name": $0.name, "summary": $0.summary, "mutates": $0.mutates] }
        },
        Method(name: "tabs.list", summary: "tabs [space]", mutates: false) { request in
            let space = try request.string("space").map(space(named:))
            return everyTab().filter { space == nil || $0.space?.id == space?.id }.map(describe)
        },
        Method(name: "windows.list", summary: "browser windows", mutates: false) { _ in
            stores().map { store in
                ["id": label(window: store), "title": store.window?.title ?? "", "key": store.window?.isKeyWindow == true,
                 "space": store.currentSpace?.name ?? "", "tabs": store.tabs.count, "private": store.isPrivate]
            }
        },
        Method(name: "spaces.list", summary: "Spaces of every profile", mutates: false) { _ in
            let current = Set(stores().compactMap(\.currentSpaceID))
            return allSpaces().map { ["id": $0.id.uuidString, "name": $0.name, "current": current.contains($0.id)] }
        },
        Method(name: "tabs.open", summary: "url [space] [background]", mutates: true) { request in
            let url = try webURL(request.require("url"))
            let background = request.bool("background")
            let space = try request.string("space").map(space(named:))
            guard let store = try storeShowing(space) else {
                let store = Windows.open(urls: [url], space: space, focus: false)
                return store.tabs.last.map { label(tab: $0) }
            }
            let tab = store.newBlankTab(focus: !background, loading: url)
            return label(tab: tab)
        },
        Method(name: "tabs.close", summary: "tab", mutates: true) { request in
            let (tab, store) = try tab(request.require("tab"))
            store.close(tab.id)
            return nil
        },
        Method(name: "activate", summary: "tab or space", mutates: true) { request in
            let target = try request.require("target")
            if let (tab, store) = try? tab(target) {
                guard Windows.reveal(tab, in: store) else { throw ControlError.refused("\(target) can't be shown") }
                return nil
            }
            let space = try space(named: target)
            guard let store = try storeShowing(space) else { throw ControlError.refused("no window can show \(space.name)") }
            store.switchTo(space: space)
            return nil
        },
        Method(name: "tabs.move", summary: "tab, space | pin | unpin", mutates: true) { request in
            let (tab, store) = try tab(request.require("tab"))
            if let name = request.string("space") {
                await Spaces.moveAsync(tab.id, to: try space(named: name).id, as: .today, from: store)
            } else if request.bool("pin") {
                store.move(tab.id, to: .pinned)
            } else if request.bool("unpin") {
                store.move(tab.id, to: .today)
            } else {
                throw ControlError.bad("say where: space, pin or unpin")
            }
            return nil
        },
        Method(name: "commands.list", summary: "command bar actions for the front window", mutates: false) { _ in
            try paletteCommands().map { ["id": $0.id, "title": $0.title] }
        },
        Method(name: "commands.run", summary: "name (title or id)", mutates: true) { request in
            let name = try request.require("name")
            guard let command = try paletteCommands().first(where: {
                $0.id == name || $0.title.caseInsensitiveCompare(name) == .orderedSame
            }) else { throw ControlError.bad("no command \(name); `vane commands` lists them") }
            command.run()
            return command.title
        },
        Method(name: "state", summary: "[sidebar|library|space|window] UI state, for testing Vane", mutates: false) { request in
            try state(request.string("part"))
        },
    ]

    // MARK: Command bar

    /// Rows that would change settings, install something, delete data or need a person at
    /// a panel are left out; everything else the command bar offers can be run.
    static let refusedCommands: Set<String> = [
        Command.settings.rawValue, Command.toggleToolbar.rawValue, Command.addToDock.rawValue,
        Command.savePageAs.rawValue, Command.keyboardShortcutsHelp.rawValue,
        "Clear Site Data…", "manageExtensions", "Link Preferences",
    ]

    private static func paletteCommands() throws -> [PaletteCommand] {
        guard let store = Windows.current ?? Windows.main else { throw ControlError.refused("no browser window is open") }
        return PaletteCommand.all(for: store).filter { !refusedCommands.contains($0.id) }
    }

    // MARK: Names

    private static var tabLabels: [UUID: Int] = [:]
    private static var windowLabels: [UUID: Int] = [:]

    /// `t3`, stable for the life of the tab in this launch.
    static func label(tab: Tab) -> String {
        if let n = tabLabels[tab.id] { return "t\(n)" }
        let n = tabLabels.count + 1
        tabLabels[tab.id] = n
        return "t\(n)"
    }

    static func label(window store: TabStore) -> String {
        if let n = windowLabels[store.windowID] { return "w\(n)" }
        let n = windowLabels.count + 1
        windowLabels[store.windowID] = n
        return "w\(n)"
    }

    /// Ordinary windows and Little Vanes. Private windows stay out of an agent's sight.
    static func stores() -> [TabStore] { TabStore.all.filter { !$0.isPrivate } }

    struct Located { let tab: Tab; let store: TabStore; let space: Space? }

    static func everyTab() -> [Located] {
        stores().flatMap { store in
            store.everyTab.map { tab in
                let id = store.space(stashing: tab.id) ?? store.currentSpaceID
                return Located(tab: tab, store: store, space: store.spaces.first { $0.id == id })
            }
        }
    }

    static func tab(_ name: String) throws -> (Tab, TabStore) {
        let id = name.hasPrefix("t") ? Int(name.dropFirst()).flatMap { n in tabLabels.first { $0.value == n }?.key }
            : UUID(uuidString: name)
        guard let id, let found = everyTab().first(where: { $0.tab.id == id }) else {
            throw ControlError("no_tab", "no tab \(name); `vane tabs` lists them")
        }
        return (found.tab, found.store)
    }

    private static func describe(_ found: Located) -> [String: Any] {
        let tab = found.tab
        return ["id": label(tab: tab), "title": tab.title, "url": tab.currentURL?.absoluteString ?? "",
                "space": found.space?.name ?? "", "kind": "\(tab.kind)", "window": label(window: found.store),
                "active": found.store.current == tab.id && found.store.window != nil]
    }

    private static func allSpaces() -> [Space] {
        ProfileManager.shared.profiles.flatMap { ProfileManager.shared.spaces(for: $0.id) }
    }

    static func space(named name: String) throws -> Space {
        let spaces = allSpaces()
        guard let space = spaces.first(where: { $0.id.uuidString == name })
                ?? spaces.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw ControlError("no_space", "no Space \(name); `vane spaces` lists them")
        }
        return space
    }

    /// The window to put a tab in: the front one, switched to `space` if one is named.
    /// Nil when no window of that profile is open.
    private static func storeShowing(_ space: Space?) throws -> TabStore? {
        guard let space else { return Windows.main }
        if let showing = stores().first(where: { $0.currentSpaceID == space.id && $0.window != nil }) { return showing }
        guard let store = Windows.current(in: space.profileID) else { return nil }
        store.switchTo(space: space)
        return store
    }

    /// Only web addresses: no javascript:, file: or Vane's own pages. A bare host gets https.
    static func webURL(_ text: String) throws -> URL {
        let candidate = text.contains("://") || text.hasPrefix("about:") ? text : "https://" + text
        guard let url = URL(string: candidate), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme) || url.absoluteString == "about:blank" else {
            throw ControlError.refused("only http, https and about:blank can be opened")
        }
        return url
    }

    // MARK: State

    private static func state(_ part: String?) throws -> [String: Any] {
        guard let store = Windows.current ?? Windows.main else { throw ControlError.refused("no browser window is open") }
        func titles(_ kind: TabKind) -> [String] { store.tabs.filter { $0.kind == kind }.map(\.title) }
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
