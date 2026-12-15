import SwiftUI
import UniformTypeIdentifiers

/// Arc's Air Traffic Control: a list of rules that says where a link from *outside* the app
/// lands, before the blanket "Open links from other apps in" preference gets a say.
///
/// The point is that one answer is never right for every link. Figma links belong in the
/// Work Space with the rest of the design tabs; a GitHub notification belongs in a Little
/// Arc you read once and throw away; everything else can keep doing whatever the preference
/// says. Without this, "Little Arc" means the Figma link comes up in a window that has none
/// of your logins-in-context and has to be handed over by hand every single time.
///
/// Rules are ordered and the first match wins, so a specific rule sits above a general one
/// — exactly the way a firewall or a mail filter reads. There is no "otherwise" row: falling
/// off the end is the preference, which is a rule the user already wrote.
@MainActor package enum AirTraffic {

    // MARK: - The rule

    /// Arc offers exactly these two. Deliberately not a regex: a rule you can get wrong in a
    /// way you cannot see is a rule that silently sends your bank link to the wrong Space.
    /// ponytail ceiling: no "starts with"/"ends with", no globs. Upgrade path is another
    /// case here and another row in the picker; `matches` is the only thing that changes.
    package enum Match: String, Codable, Sendable, CaseIterable {
        case contains, isEqualTo

        package var title: String {
            switch self {
            case .contains:  "contains"
            case .isEqualTo: "is equal to"
            }
        }
    }

    /// Where a matched link goes.
    ///
    /// ponytail: stored as a tag string rather than as an enum with an associated value, so
    /// `Rule` gets `Codable` for free and a rule pointing at a Space that has since been
    /// deleted decodes fine and is simply skipped at routing time — rather than failing to
    /// decode and taking every rule after it down with it.
    package enum Destination: Equatable, Sendable {
        case littleArc
        case mostRecentSpace
        case space(UUID)

        package static let littleTag = "little"
        package static let recentTag = "recent"

        package var tag: String {
            switch self {
            case .littleArc:       Self.littleTag
            case .mostRecentSpace: Self.recentTag
            case .space(let id):   id.uuidString
            }
        }

        package init?(tag: String) {
            switch tag {
            case Self.littleTag:  self = .littleArc
            case Self.recentTag:  self = .mostRecentSpace
            default:
                guard let id = UUID(uuidString: tag) else { return nil }
                self = .space(id)
            }
        }
    }

    /// One row of the list. `id` is only ever the list's identity — it is never matched on,
    /// and it is what a drag carries.
    package struct Rule: Codable, Identifiable, Equatable, Sendable {
        package var id = UUID()
        package var match: Match = .contains
        package var pattern: String = ""
        package var destination: String = Destination.littleTag

        package init(id: UUID = UUID(), match: Match = .contains, pattern: String = "",
                     destination: String = Destination.littleTag) {
            self.id = id; self.match = match; self.pattern = pattern; self.destination = destination
        }
    }

    // MARK: - Routing

    /// Nil means "no rule had an opinion", which is what hands the link back to the
    /// preference. Pure, so `selfcheck --pure` can prove the order and the skips without a
    /// window server, a profile on disk or a UserDefaults suite.
    ///
    /// `spaces` is passed in rather than read, because the one thing that has to be provable
    /// here is that a rule aimed at a Space that no longer exists is *skipped* and the rules
    /// under it still get their turn — not that it silently opens a window in some other
    /// Space, and not that it swallows the link.
    package nonisolated static func route(url: URL, rules: [Rule], spaces: [Space]) -> Destination? {
        for rule in rules {
            guard let destination = Destination(tag: rule.destination),
                  matches(url: url, rule: rule) else { continue }
            if case .space(let id) = destination,
               !spaces.contains(where: { $0.id == id }) { continue }
            return destination
        }
        return nil
    }

    /// Whether one rule speaks for one url.
    ///
    /// "Contains" is asked of the whole url, so a pattern names a host, a path or a query
    /// string with no syntax to learn — and case-insensitively, because a host is
    /// case-insensitive and nobody typing `GitHub.com` means something different by it.
    ///
    /// "Is equal to" is asked of the *host* as well as of the whole url: a user who types
    /// `github.com` and picks "is equal to" means the site, not the one url that happens to
    /// be exactly that string. The host comparison is case-insensitive; the full-url one is
    /// not, because a path genuinely is case-sensitive and `/A` is not `/a`.
    ///
    /// An empty pattern never matches. A blank row is what a half-finished rule looks like,
    /// and one that matched everything would route every link in the browser to whatever
    /// destination happened to be in the picker.
    nonisolated static func matches(url: URL, rule: Rule) -> Bool {
        let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return false }
        let full = matchable(url)
        switch rule.match {
        case .contains:
            return full.range(of: pattern, options: .caseInsensitive) != nil
        case .isEqualTo:
            let host = url.host() ?? ""
            return host.compare(pattern, options: .caseInsensitive) == .orderedSame
                || full == pattern
        }
    }

    /// The url a rule is read against: the real one, with any `user:password@` in front of
    /// the host taken out.
    ///
    /// This is a routing decision, and routing decisions are attacker-reachable — the url
    /// arrives from another app. `https://github.com@evil.com/` is a page served by
    /// evil.com, but its `absoluteString` contains the text "github.com", so a rule reading
    /// the raw string would file an attacker's page under the Space you keep your work in
    /// and trust. Userinfo is the one part of a url that says nothing about where the page
    /// came from, so it is the one part a rule never sees.
    ///
    /// ponytail: `URLComponents` with the two fields nil'd, not a parser. Ceiling: a url
    /// `URLComponents` cannot parse is matched as it arrived, which is the behaviour
    /// everything else in Vane gives such a url too.
    package nonisolated static func matchable(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user != nil || parts.password != nil else { return url.absoluteString }
        parts.user = nil
        parts.password = nil
        return parts.string ?? url.absoluteString
    }

    /// Dropping the rule `dragged` onto `target` puts it where the target was. Pure over the
    /// ids, because the arithmetic is the part that is easy to get wrong: removing the
    /// dragged rule first shifts everything after it down one, so a drag *downwards* has to
    /// land one slot earlier than the index the target had before the removal. Without the
    /// adjustment, dragging A onto C in [A, B, C] gives [B, C, A] — the rule ends up past
    /// the row it was dropped on, and with "first match wins" that is a different browser.
    ///
    /// A dropped rule always lands *above* the row it was dropped on, which is what makes
    /// dragging one up by a row swap the pair. ponytail ceiling: dragging one *down* by a
    /// single row therefore leaves it exactly where it was — its landing slot is the one it
    /// already occupies. Upgrade path is a drop indicator that says which half of the row
    /// the pointer is in, and an "insert below" for the lower half; the card's footnote
    /// says "move it up" because up is the direction this gesture is exact in.
    ///
    /// Nil when the drag was not one of ours (a link, a file, a rule already gone), which is
    /// what makes such a drop a no-op rather than a scrambled list.
    package nonisolated static func reordered(_ ids: [UUID], moving dragged: UUID,
                                      onto target: UUID) -> [UUID]? {
        guard dragged != target, let from = ids.firstIndex(of: dragged),
              let to = ids.firstIndex(of: target) else { return nil }
        var out = ids
        out.insert(out.remove(at: from), at: from < to ? to - 1 : to)
        return out
    }

    // MARK: - Doing it

    /// `URLHandling.open`'s first question about every incoming link. True when a rule took
    /// it, so the caller leaves it alone.
    static func hand(_ url: URL) -> Bool {
        let profile = ProfileManager.shared.active
        let spaces = ProfileManager.shared.spaces(for: profile.id)
        guard let destination = route(url: url, rules: rules, spaces: spaces) else { return false }
        switch destination {
        case .littleArc:
            LittleArc.open(url)
        case .space(let id):
            open(url, in: spaces.first { $0.id == id })
        case .mostRecentSpace:
            // "Most recent" means the Space the user is *looking at*, and only failing that
            // the one the profile was last left in — the same order `LittleArc.spaceMenu`
            // ticks a row in. Reading the persisted id first would drag the frontmost
            // window off the Space it is showing to a Space it was in yesterday, tearing
            // its strip down on the way; asking the live window first makes `switchTo` the
            // no-op it should be.
            let last = target(in: profile.id)?.currentSpaceID
                ?? TabStore.lastSpaceID(for: profile.id)
            open(url, in: Spaces.pick(asked: nil, last: last, from: spaces))
        }
        return true
    }

    /// The window a rule may put a tab in: an ordinary one, never a Little Arc and never a
    /// Private Window — which is spaceless by design, so `switchTo` refuses on one and a
    /// link routed there would land in whatever that window was showing with the rule
    /// looking ignored. Exactly what `Windows.current(in:isPrivate:)` answers by default.
    private static func target(in profileID: UUID) -> TabStore? {
        Windows.current(in: profileID)
    }

    /// A link into a named Space: a Today tab in a window showing that Space, switching one
    /// over if it is showing another, and opening one if the profile has none up. `nil`
    /// cannot happen through `route` — it filters deleted Spaces out — but "Most Recent
    /// Space" for a profile with no Spaces at all reaches here, and doing nothing would eat
    /// the link, so it falls back to a plain window.
    private static func open(_ url: URL, in space: Space?) {
        guard let space, let window = target(in: space.profileID) else {
            Windows.open(urls: [url], space: space)
            return
        }
        if window.currentSpaceID != space.id { window.switchTo(space: space) }
        window.newTab(url)
        window.window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Storage

    /// JSON in `UserDefaults.vane`, not a file: this is a preference, it is small, and it
    /// belongs beside the "Open links from other apps in" setting it overrides — which is
    /// also what makes `VANE_DATA_DIR` isolate it for free.
    static let key = "airTrafficRules"

    package static var rules: [Rule] {
        get { decode(UserDefaults.vane.data(forKey: key)) }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            UserDefaults.vane.set(data, forKey: key)
        }
    }

    /// Element-wise, because `decode([Rule].self)` is all-or-nothing: one rule written by a
    /// newer Vane with a match this one has never heard of would decode as nothing, the
    /// Settings pane would come up empty, and the user's first edit would write that empty
    /// list back over the lot. A rule that cannot be read is dropped; the ones around it
    /// keep their turn. Pure, so `selfcheck --pure` can prove exactly that.
    package nonisolated static func decode(_ data: Data?) -> [Rule] {
        guard let data, let items = try? JSONDecoder().decode([Lenient].self, from: data)
        else { return [] }
        return items.compactMap(\.rule)
    }

    /// One element of the stored array, decoded so that a failure is a value rather than an
    /// error — `init(from:)` never throws, so the array around it still decodes.
    private struct Lenient: Decodable {
        let rule: Rule?
        init(from decoder: Decoder) throws {
            rule = try? Rule(from: decoder)
        }
    }
}
