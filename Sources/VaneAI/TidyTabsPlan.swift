import Foundation
import vane

// Tidy Tabs' planning: the model call and the deterministic fallback. Applying and undoing a
// plan stays in vane (`TidyTabs.apply`/`undo`), next to the sidebar animation it runs in.
extension TidyTabs {
    // MARK: - Planning

    /// Ask the model, fall back to arithmetic. Returns nil only when there is genuinely
    /// nothing to say — fewer than two tabs, or the caller cancelled.
    ///
    /// **Latency: measured at 2.2s** for ten tabs on an M-series Mac, cold each time
    /// (`AppleAI.prewarm` had not run), down from 11.7s when the model was asked to copy
    /// each tab's uuid back — see `AppleAI.listing`. That is inside the 3–10s this was
    /// budgeted for, but a busy Mac still stretches it past ten, so whatever calls this
    /// needs a spinner and a Cancel, not an hourglass cursor. It is
    /// acceptable because this only ever runs from an explicit "Tidy Tabs" click, but the
    /// caller owns the `Task` and must be able to cancel it — hence the cancellation check
    /// before the fallback, so a cancelled tidy does not quietly deliver a different answer
    /// half a second later. Nothing blocks the main actor: the awaits release it, and the
    /// fallback is a few hundred string comparisons.
    static func plan(for store: TabStore) async -> [Group]? {
        let tabs = candidates(in: store)
        guard tabs.count >= 2 else { return nil }

        if AIHooks.ready(.tabGroups),
           let raw = await AIHooks.group(tabs.map { (id: $0.id.uuidString, title: $0.title, host: $0.host) }, store.isPrivate) {
            // AppleAI.group already dropped invented ids and tidied the names. This is the
            // second gate: shape, not hygiene — see `sanitize`.
            let byString = Dictionary(uniqueKeysWithValues: tabs.map { ($0.id.uuidString, $0.id) })
            let mapped = raw.map { Group(name: $0.name, tabIDs: $0.ids.compactMap { byString[$0] }) }
            if let ok = sanitize(mapped, candidates: tabs) { return completed(ok, from: tabs) }
        }
        // A cancelled tidy delivers nothing, not a consolation grouping.
        guard !Task.isCancelled else { return nil }
        return plan(candidates: tabs)
    }

    /// The model is shown only so many tabs (`AppleAI.listedTabLimit`) and forgets some of
    /// those. Whatever no group claimed is grouped the plain way, under the same cap.
    static func completed(_ groups: [Group], from tabs: [Candidate]) -> [Group] {
        let claimed = Set(groups.flatMap(\.tabIDs))
        var out = groups
        for more in plan(candidates: tabs.filter { !claimed.contains($0.id) }) {
            if let same = out.firstIndex(where: { $0.name.lowercased() == more.name.lowercased() }) {
                out[same].tabIDs += more.tabIDs
            } else if out.count < maxGroups {
                out.append(more)
            }
        }
        return out
    }

    // MARK: - The deterministic fallback

    /// Group by registrable domain, then by shared title tokens, then sweep up.
    ///
    /// Pure, total, and the same input always gives the same output — which is what makes
    /// `apply` idempotent and makes every assertion in `check()` possible.
    ///
    /// ponytail: domain before tokens, and the cost of that order is measured rather than
    /// guessed. Ten realistic tabs — three Swift, three Lisbon, two cooking, plus a Google
    /// Docs spreadsheet and Gmail — the model returned Programming / Travel / Cooking /
    /// Finance. This returned `Google: flights, payroll, inbox`, because google.com is a
    /// portal, not a topic: it swallowed the flight search away from the two other Lisbon
    /// tabs. Running tokens first fixes exactly that case and breaks a more common one —
    /// six github.com tabs, two of which happen to share the word "issues", split into two
    /// groups. Neither order is right, a portal-domain blocklist rots the week it is
    /// written, and the honest fix is the model, which is already the first choice here.
    /// Domain-first stays because it fails *legibly*: three google.com tabs sitting next to
    /// each other is a dull grouping, not a wrong one.
    package static func plan(candidates tabs: [Candidate]) -> [Group] {
        var groups: [Group] = []

        // --- Pass 1: registrable domain. The strongest signal there is, and free. ---
        var order: [String] = []
        var byDomain: [String: [Candidate]] = [:]
        for t in tabs {
            let d = registrableDomain(t.host)
            guard !d.isEmpty else { continue }
            if byDomain[d] == nil { order.append(d) }
            byDomain[d, default: []].append(t)
        }
        var claimed = Set<Tab.ID>()
        for d in order where (byDomain[d]?.count ?? 0) >= 2 && groups.count < maxGroups {
            let members = byDomain[d]!
            groups.append(Group(name: name(forDomain: d), tabIDs: members.map(\.id)))
            claimed.formUnion(members.map(\.id))
        }

        // --- Pass 2: shared title tokens, for what is left. ---
        // Greedy on the most common surviving token. Greedy rather than any real clustering
        // because the input is at most a few dozen four-word strings; a proper similarity
        // matrix here would be a lot of code to make the same call.
        var pool = tabs.filter { !claimed.contains($0.id) }
        while groups.count < maxGroups {
            var counts: [String: Int] = [:]
            for t in pool { for tok in Set(tokens(t.title)) { counts[tok, default: 0] += 1 } }
            // Ties broken alphabetically so the output is a function of the input, not of
            // dictionary iteration order.
            let best = counts.filter { $0.value >= 2 }
                .max { a, b in a.value != b.value ? a.value < b.value : a.key > b.key }
            guard let token = best?.key else { break }
            let members = pool.filter { tokens($0.title).contains(token) }
            groups.append(Group(name: token.capitalized, tabIDs: members.map(\.id)))
            let taken = Set(members.map(\.id))
            pool.removeAll { taken.contains($0.id) }
        }

        // --- Pass 3: the leftovers. ---
        // A group of one is not a group, so singletons go into "Other" — but only if there
        // are at least two of them, because an "Other" holding one tab is a label on a tab.
        // A single leftover stays ungrouped, and `order(_:pinned:groups:filed:)` leaves it
        // loose under the folders in the order it was already in, which is the honest place
        // for "this one belongs with nothing".
        //
        // ponytail: Other only gets made if there is room under the cap. Ceiling: a window
        // of forty tabs on nineteen different domains fills the eight groups and leaves the
        // rest loose where they were. That is a worse tidy than a real clustering pass would
        // give, and it is still better than the pile it started as.
        if pool.count >= 2, groups.count < maxGroups {
            groups.append(Group(name: "Other", tabIDs: pool.map(\.id)))
        }
        return groups
    }
    /// "news.ycombinator.com" → "Ycombinator". The apex label is the name people say out
    /// loud; the suffix is noise. Capitalisation is naive on purpose — "Github" rather than
    /// "GitHub" — because the alternative is a table of brand spellings that is wrong the
    /// day after it is written.
    static func name(forDomain domain: String) -> String {
        guard domain.contains(where: \.isLetter) else { return String(domain.prefix(nameLimit)) } // an IP address
        let label = domain.split(separator: ".").first.map(String.init) ?? domain
        return String(label.prefix(nameLimit)).capitalized
    }

    /// Words in a title that could plausibly name a group. Four characters minimum, because
    /// "for"/"the"/"vs" cluster everything with everything, and a stoplist for the words
    /// that survive the length filter but still mean nothing.
    static func tokens(_ title: String) -> [String] {
        let stop: Set<String> = [
            "with", "from", "that", "this", "your", "yours", "what", "when", "then", "than",
            "into", "onto", "over", "about", "using", "have", "here", "there", "will",
            "home", "page", "index", "untitled", "search", "results", "official", "site",
            "best", "free", "online", "login", "sign", "http", "https", "html", "www",
            "welcome", "more", "just", "make", "made", "does", "been", "very", "some",
        ]
        return title.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 4 && !stop.contains($0) && $0.contains(where: \.isLetter) }
    }
    // MARK: - Validating what the model handed back

    /// The model's answer is untrusted text, same as everywhere else in this codebase, and
    /// the failure modes here are *shape* failures rather than injection ones.
    ///
    /// Rejected outright (nil, so the caller falls back):
    /// - a group holding every candidate — "I grouped your tabs into: all of them"
    /// - fewer than two surviving groups, which is the same non-answer said differently
    /// - more than `maxGroups` groups, which is the tab list wearing a hat
    ///
    /// Repaired quietly:
    /// - unknown or repeated ids dropped (first group to claim a tab keeps it)
    /// - empty, whitespace, or enormous names — trimmed, capped, and the group dropped if
    ///   nothing readable is left
    /// - singleton groups folded into "Other", by the same rule the fallback uses
    package static func sanitize(_ raw: [Group], candidates tabs: [Candidate]) -> [Group]? {
        let known = Set(tabs.map(\.id))
        guard !known.isEmpty else { return nil }

        var seen = Set<Tab.ID>()
        var kept: [Group] = []
        for g in raw {
            let ids = g.tabIDs.filter { known.contains($0) && seen.insert($0).inserted }
            guard !ids.isEmpty else { continue }
            // The absurd case, checked before singletons are folded away: a single group
            // that swallowed the window is not a grouping.
            if ids.count == known.count { return nil }
            guard let n = tidy(g.name) else { continue }
            kept.append(Group(name: n, tabIDs: ids))
        }
        guard kept.count <= maxGroups else { return nil }

        // Fold singletons together, preserving the order they were first mentioned in.
        var groups = kept.filter { $0.tabIDs.count >= 2 }
        let orphans = kept.filter { $0.tabIDs.count == 1 }.flatMap(\.tabIDs)
        if orphans.count >= 2 { groups.append(Group(name: "Other", tabIDs: orphans)) }
        return groups.count >= 2 ? groups : nil
    }
}
