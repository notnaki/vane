import AppKit
import vane

/// `vane events` and `vane on`: what happens in Vane, as numbered events the client
/// long-polls for with `events.wait`, so the socket stays one request, one reply.
///
/// ponytail: found by comparing tabs, Spaces and downloads 4 times a second, and only
/// while someone is listening (and a minute after, to cover a hook that runs between two
/// polls). A reply says `missed` when it can't vouch for the events since `after`.
/// `launch` tells one run of Vane's numbering from the next. A load
/// that starts and ends inside 250 ms shows as `tab.navigated` without `page.load`; hook
/// `Tab` and `Downloads` directly if that matters.
@MainActor enum ControlEvents {
    static let names: Set<String> = ["tab.opened", "tab.closed", "tab.navigated", "tab.activated",
                                     "space.changed", "download.finished", "page.load"]
    static let kept = 500
    static let launch = UUID().uuidString
    /// Bumped each time watching starts again: a client whose `run` differs may have missed something.
    private static var run = 0

    private struct Seen {
        /// `row`: what an event says of the tab, kept for the one that says it is gone.
        var tabs: [UUID: (url: String, loading: Bool, row: [String: Any])] = [:]
        /// Each window's active tab: windows on one Space share `Tab`s, each with its own active one.
        var active: Set<Pair> = []
        var spaces: [UUID: UUID?] = [:]
        /// Finished downloads per profile. A profile seen for the first time (a window of it opened)
        /// brings its whole history, which is not news.
        var downloads: [UUID: Set<UUID>] = [:]
    }
    private struct Pair: Hashable { let window: UUID; let tab: UUID }

    private static var log: [[String: Any]] = []
    private static var next = 1
    private static var seen: Seen?
    private static var listenUntil = Date.distantPast
    private static var poller: Task<Void, Never>?

    static let method = ControlMethods.Method(
        name: "events.wait", summary: "[after N] [names] [timeout s]: events numbered after N, waiting for one", .nothing
    ) { r in
        let wanted = Set(r.params["names"] as? [String] ?? [])
        if let unknown = wanted.subtracting(names).first {
            throw ControlError.bad("no event \(unknown); events: \(names.sorted().joined(separator: ", "))")
        }
        let timeout = r.number("timeout", in: 0...50) ?? 50
        listen(for: timeout)
        // No `after`, or one from another run of Vane: from now on.
        guard let after = r.integer("after", in: 0...Int.max), after < next, (r.string("launch") ?? launch) == launch else {
            return ["next": next, "events": [Any](), "launch": launch, "run": run, "missed": r.params["after"] != nil]
        }
        // Watching stopped since this client's last poll, or the oldest kept event is past `after`.
        let missed = r.integer("run", in: 0...Int.max).map { $0 != run } == true
            || (log.first.map { ($0["seq"] as! Int) > after + 1 } ?? false)
        let deadline = Date.now.addingTimeInterval(timeout)
        while true {
            // A tab in a folder locked since doesn't exist for an agent, events included.
            let locked = Set(ControlMethods.stores().flatMap { store in store.everyTab.filter { store.isTabLocked($0.id) }.map(\.id.uuidString) })
            let found = log.filter { ($0["seq"] as! Int) > after && (wanted.isEmpty || wanted.contains($0["event"] as! String))
                && !locked.contains($0["_tab"] as? String ?? "") }.map { entry in var entry = entry; entry["_tab"] = nil; return entry }
            try Task.checkCancellation()
            if !found.isEmpty || Date.now >= deadline {
                if !found.isEmpty { AgentControlActivity.shared.touch(acting: false, in: ControlMethods.front(), quietly: true) }
                return ["next": next, "events": found, "launch": launch, "run": run, "missed": missed]
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func listen(for seconds: Double) {
        listenUntil = max(listenUntil, Date.now.addingTimeInterval(seconds + 60))
        guard poller == nil else { return }
        run += 1
        let mine = run
        seen = look()
        poller = Task {
            while Date.now < listenUntil, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard run == mine else { return }
                compare()
            }
            // A poller Stop cancelled must not clear the one started after it.
            if run == mine { poller = nil; seen = nil }
        }
    }

    /// Stop: no one is listening any more.
    static func stop() {
        poller?.cancel()
        poller = nil
        seen = nil
        listenUntil = .distantPast
        // What was seen before Stop isn't handed to whoever connects next; the numbering goes on.
        log.removeAll()
    }

    private static func look() -> Seen {
        var now = Seen()
        for found in ControlMethods.everyTab() {
            now.tabs[found.tab.id] = (found.tab.currentURL?.absoluteString ?? "", found.tab.loading, row(found))
        }
        for store in ControlMethods.stores() where store.window != nil {
            now.spaces[store.windowID] = store.currentSpaceID
            if let id = store.current, now.tabs[id] != nil, !store.isTabLocked(id) { now.active.insert(Pair(window: store.windowID, tab: id)) }
        }
        for profile in Set(ControlMethods.stores().map(\.profileID)) {
            now.downloads[profile] = Set(Downloads.manager(for: profile).items.filter { $0.state == .done }.map(\.id))
        }
        return now
    }

    private static func row(_ found: ControlMethods.Located) -> [String: Any] {
        ["tab": ControlMethods.label(tab: found.tab), "url": found.tab.currentURL?.absoluteString ?? "",
         "title": found.tab.title, "window": ControlMethods.label(window: found.store), "_tab": found.tab.id.uuidString]
    }

    private static func compare() {
        guard let before = seen else { return }
        let now = look()
        seen = now
        func tab(_ id: UUID) -> [String: Any] { now.tabs[id]?.row ?? [:] }
        for (id, gone) in before.tabs where now.tabs[id] == nil { add("tab.closed", gone.row) }
        for (id, state) in now.tabs {
            guard let old = before.tabs[id] else { add("tab.opened", tab(id)); continue }
            if state.url != old.url { add("tab.navigated", tab(id)) }
            if old.loading && !state.loading { add("page.load", tab(id)) }
        }
        for pair in now.active.subtracting(before.active) {
            var data = tab(pair.tab)
            if let store = ControlMethods.stores().first(where: { $0.windowID == pair.window }) { data["window"] = ControlMethods.label(window: store) }
            add("tab.activated", data)
        }
        for (window, space) in now.spaces where before.spaces[window] != nil && before.spaces[window]! != space {
            let store = ControlMethods.stores().first { $0.windowID == window }
            add("space.changed", ["window": store.map(ControlMethods.label(window:)) ?? "", "space": store?.currentSpace?.name ?? ""])
        }
        for (profile, done) in now.downloads {
            guard let old = before.downloads[profile] else { continue }
            for item in Downloads.manager(for: profile).items where done.subtracting(old).contains(item.id) {
                add("download.finished", ["name": item.name])
            }
        }
    }

    /// `text` as an event keeps it: a page writes its own title and address, at any length.
    nonisolated static func clipped(_ text: String, to length: Int = 2000) -> String {
        let scalars = text.unicodeScalars
        guard let end = scalars.index(scalars.startIndex, offsetBy: length, limitedBy: scalars.endIndex),
              end != scalars.endIndex else { return text }
        return String(String.UnicodeScalarView(scalars[..<end])) + "…"
    }

    private static func add(_ event: String, _ data: [String: Any]) {
        var entry = data.mapValues { value -> Any in (value as? String).map { clipped($0) } ?? value }
        entry["event"] = event
        entry["seq"] = next
        entry["time"] = ISO8601DateFormatter().string(from: .now)
        next += 1
        log.append(entry)
        if log.count > kept { log.removeFirst(log.count - kept) }
    }
}
