import AppKit
import WebKit

extension Prefs {
    /// Settings › Advanced › Performance, experimental: learn the user's habits and get
    /// pages ready before they are asked for. Off unless turned on.
    package static var predictiveLoading: Bool {
        get { UserDefaults.vane.bool(forKey: "predictiveLoading") }
        set { UserDefaults.vane.set(newValue, forKey: "predictiveLoading") }
    }
}

/// Which tabs and Spaces the user keeps coming back to, learned from their own switching.
///
/// Something counts as frequent after `threshold` visits inside `window`. A tab or Space
/// visited every hour or so then stays loaded instead of reloading after the idle timeout.
/// Only a visit that lasted `dwell` counts: a swipe from Space 1 to 3 passes through 2, and
/// ⌃⇥ past a tab on the way to another is not a habit either.
///
/// Tab and Space ids are both UUIDs and never collide, so one log serves both.
///
/// ponytail: in memory, per launch, never written anywhere. Habits rebuild after a few
/// switches; persist the log if a cold first hour turns out to matter. Ceiling: one entry
/// per tab ever left after a real visit, pruned only when that id is visited again.
@MainActor package enum Habits {
    nonisolated static let window: TimeInterval = 8 * 3600
    nonisolated static let threshold = 3
    nonisolated static let dwell: TimeInterval = 5

    private static var visits: [UUID: [Date]] = [:]

    package nonisolated static func isFrequent(_ visits: [Date], now: Date) -> Bool {
        visits.lazy.filter { now.timeIntervalSince($0) < window }.count >= threshold
    }

    package nonisolated static func counts(arrivedAt: Date, leftAt: Date) -> Bool { leftAt.timeIntervalSince(arrivedAt) >= dwell }

    /// Off with the setting, with Battery Saver, and once open pages are over their memory
    /// budget: holding pages back from the sweep is the opposite of what those ask for.
    static var active: Bool { Prefs.predictiveLoading && !BatterySaver.shared.isActive && !Suspension.overBudget }

    private static func visit(_ id: UUID, arrivedAt: Date, now: Date) {
        guard counts(arrivedAt: arrivedAt, leftAt: now) else { return }
        var log = visits[id, default: []].filter { now.timeIntervalSince($0) < window }
        log.append(now)
        visits[id] = log
    }

    /// A window's selected tab changed. Private windows are never learned from.
    static func selected(_ store: TabStore, tab: UUID?, now: Date = .now) {
        if let last = store.tabArrival { visit(last.tab, arrivedAt: last.at, now: now) }
        store.tabArrival = store.isPrivate ? nil : tab.map { ($0, now) }
    }

    /// A window moved from one Space to another, or (nil) its profile was put away. The
    /// Space it left gets a visit if the window stayed there long enough. A window's first
    /// Space is only timed from its first switch or hop.
    static func switched(_ store: TabStore, to space: UUID?, now: Date = .now) {
        if let last = store.spaceArrival { visit(last.space, arrivedAt: last.at, now: now) }
        store.spaceArrival = store.isPrivate ? nil : space.map { ($0, now) }
    }

    /// A tab the user keeps returning to.
    static func keepsReady(_ id: UUID, now: Date = .now) -> Bool {
        active && isFrequent(visits[id] ?? [], now: now)
    }

    /// The tabs to keep ready in a stashed Space: the one it was left on, plus its split.
    static func landing(of stash: Stash, space: UUID, now: Date = .now) -> [Tab] {
        guard let current = stash.current, keepsReady(space, now: now) else { return [] }
        let ids = stash.splits.first { $0.contains(current) }.map { Set($0.tabs) } ?? [current]
        return stash.tabs.filter { ids.contains($0.id) }
    }
}

/// Getting pages ready from what the pointer and the command bar say comes next.
///
/// Only connections are warmed (DNS, TCP, TLS), never pages: a preconnect sends no request,
/// no cookie and no path, so nothing on the other end can act on it. Prerendering a page
/// would run its scripts and fire its GETs before the user chose to go there.
@MainActor package enum Predictive {
    /// How long the pointer or selection has to rest before it counts as intent.
    static let linger: Duration = .milliseconds(120)

    private static var recent: [String: Date] = [:]
    private static var hoveredRow: UUID?

    /// Public https origins only. A page can post any "hovered link" it likes, so a link to
    /// a router, a `.local` printer or an IP literal must never turn into a connection the
    /// page could not have made itself.
    nonisolated static func origin(_ url: URL?) -> URL? {
        guard let url, url.scheme?.lowercased() == "https", url.user == nil,
              var host = url.host?.lowercased(), !host.isEmpty else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        let labels = host.split(separator: ".")
        // WHATWG reads a host whose last label is a number (decimal, octal or 0x hex) as
        // IPv4, so `0x7f.1` is 127.0.0.1 to WebKit. Only the default port: a hover must not
        // knock on 22 or 6379.
        guard labels.count >= 2, !host.contains(":"), url.port == nil || url.port == 443,
              let last = labels.last, !last.allSatisfy(\.isNumber), !last.hasPrefix("0x"),
              !["localhost", "local", "internal", "lan", "home", "arpa", "test", "invalid", "corp", "intranet"]
                  .contains(String(last)) else { return nil }
        return URL(string: "https://" + host)
    }

    /// Warm a connection in the profile's own network session. Once per origin a minute.
    static func preconnect(_ url: URL?, from tab: Tab?, now: Date = .now) {
        guard Habits.active, let tab, !tab.isPrivate, let web = tab.existingWeb,
              let origin = origin(url), let key = origin.absoluteString as String?,
              now.timeIntervalSince(recent[key] ?? .distantPast) > 60 else { return }
        let selector = NSSelectorFromString("_preconnectToServer:")
        guard web.responds(to: selector) else { return }
        if recent.count > 200 { recent = recent.filter { now.timeIntervalSince($0.value) <= 60 } }
        recent[key] = now
        web.perform(selector, with: origin)
    }

    /// The page reported a link under the pointer. It has to stay there for `linger`.
    static func linkHovered(in tab: Tab) {
        guard Habits.active, let link = tab.hoveredLink?.url else { return }
        Task { @MainActor [weak tab] in
            try? await Task.sleep(for: linger)
            guard let tab, tab.hoveredLink?.url == link else { return }
            preconnect(URL(string: link), from: tab)
        }
    }

    /// The pointer came to rest on a sidebar row. A sleeping tab starts waking, the way
    /// selecting it would; a locked folder's tab is left for its unlock to wake.
    static func rowHovered(_ tab: Tab, in store: TabStore, _ hovering: Bool) {
        guard hovering else { if hoveredRow == tab.id { hoveredRow = nil }; return }
        guard Habits.active, tab.suspended, !tab.isPrivate else { return }
        hoveredRow = tab.id
        Task { @MainActor [weak tab, weak store] in
            try? await Task.sleep(for: linger)
            guard let tab, let store, hoveredRow == tab.id, Habits.active, tab.suspended,
                  !store.isTabLocked(tab.id) else { return }
            tab.lastActive = .now
            tab.resume()
        }
    }

    package static func check() -> [(String, Bool)] {
        func o(_ s: String) -> String? { origin(URL(string: s))?.absoluteString }
        return [
            ("a public https link warms its origin only", o("https://Example.com/a/b?q=secret#x") == "https://example.com"),
            ("the default port is warmed", o("https://example.com:443/x") == "https://example.com"),
            ("another port is not", o("https://example.com:8443/x") == nil),
            ("a hex IPv4 host is not warmed", o("https://0x7f.1/") == nil && o("https://0xc0.0xa8.1.1/") == nil),
            ("a host ending in a number is not warmed", o("https://127.0.0.0x1/") == nil && o("https://10.0.0.010/") == nil),
            ("plain http is not warmed", o("http://example.com/") == nil),
            ("an IP literal is not warmed", o("https://192.168.1.1/") == nil),
            ("an IPv6 literal is not warmed", o("https://[::1]/") == nil),
            ("localhost is not warmed", o("https://localhost/") == nil),
            ("a .local host is not warmed", o("https://printer.local/") == nil),
            ("a single-label intranet host is not warmed", o("https://intranet/") == nil),
            ("credentials in a link are not warmed", o("https://user:pw@example.com/") == nil),
            ("a non-web scheme is not warmed", o("file:///etc/passwd") == nil),
        ]
    }
}
