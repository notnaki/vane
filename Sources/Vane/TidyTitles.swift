import Foundation

/// Concise names for favorite and pinned tabs, regardless of the original title's length.
/// The deterministic cleaner supplies an immediate label and a fallback if the selected
/// AI provider is unavailable or its answer fails validation. Generated names stay grounded
/// in the original title; ordinary Today tabs keep the page's own title.
@MainActor package enum TidyTitles {

    /// Off means the raw `Tab.title` everywhere. Manual renames still apply — those are the
    /// user's own words, not ours, and a feature switch has no business deleting them.
    package static var enabled: Bool {
        get { UserDefaults.vane.object(forKey: "tidyTitles") as? Bool ?? true }
        set { UserDefaults.vane.set(newValue, forKey: "tidyTitles") }
    }

    /// What fits a pinned chip before it starts eating the strip.
    static let pinnedLimit = 24

    /// The model is told "at most four words"; anything past this is it ignoring us.
    package static let modelLimit = 32

    // MARK: - The deterministic cleaner
    //
    // Pure. Everything below this line up to `tidy` is a function of its arguments, which is
    // why `check()` can hammer it with real titles and no window server, no profile on disk
    // and no Apple Intelligence.

    /// Separators sites put between the page and their own name. Every one is *space
    /// delimited*, which is what keeps "Hyper-threading - Wikipedia" from losing its hyphen:
    /// the hyphen inside a word has no spaces around it, so it is not a separator here.
    static let separators = [" :: ", " — ", " – ", " - ", " | ", " · ", " • ", " » ", " › "]

    /// Segments that carry no information at all, whatever site they came from.
    static let boilerplate: Set<String> = [
        "home", "homepage", "home page", "start", "start page", "index", "welcome",
        "official site", "official website", "untitled", "untitled document",
    ]

    /// Words that start a tagline rather than a title. "The system for product development".
    private static let articles: Set<String> = ["the", "a", "an", "your", "our", "my"]

    package static func squash(_ s: String) -> String {
        String(s.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    static func words(_ s: String) -> Int {
        s.split(whereSeparator: \.isWhitespace).count
    }

    package static func collapse(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Trimmed off both ends after every cut. `?` and `!` are deliberately absent — they are
    /// part of "How do I sort a dictionary by value?", not decoration.
    private static let junk = CharacterSet(charactersIn: " \t\"'“”‘’.,:;·•|–—-–")

    package static func trimmed(_ s: String) -> String {
        var t = s.trimmingCharacters(in: junk)
        // A site that already truncated its own title leaves the ellipsis behind.
        while t.hasSuffix("…") || t.hasSuffix("...") {
            t = String(t.dropLast(t.hasSuffix("…") ? 1 : 3)).trimmingCharacters(in: junk)
        }
        return t
    }

    /// "(3) Facebook", "Inbox (12) - ada@example.com - Gmail". One to three digits only, so
    /// the year in "Star Wars (1977) - IMDb" is not mistaken for an unread badge.
    ///
    /// ponytail: anywhere in the string, not just the front, because Gmail puts its badge in
    /// the middle and Gmail is on everybody's pinned strip. The cost is that a genuine
    /// "(12)" in a title disappears; that has not turned up in any real title I looked at.
    static func stripCounts(_ s: String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "(", let close = s[i...].firstIndex(of: ")") {
                let inner = s[s.index(after: i)..<close]
                if (1...4).contains(inner.count), inner.contains(where: \.isNumber),
                   inner.allSatisfy({ $0.isNumber || $0 == "+" }), inner.filter(\.isNumber).count <= 3 {
                    i = s.index(after: close)
                    continue
                }
            }
            out.append(s[i])
            i = s.index(after: i)
        }
        return out
    }

    /// The site's own name, as it might appear written out in the title. `en.wikipedia.org`
    /// gives "wikipedia"; `f-droid.org` gives both "fdroid" and "droid" so the segment
    /// "F-Droid" matches however the site chose to punctuate it.
    static func hostTokens(_ host: String?) -> Set<String> {
        guard var h = host?.lowercased(), !h.isEmpty else { return [] }
        for p in ["www.", "m.", "mobile."] where h.hasPrefix(p) { h.removeFirst(p.count) }
        var labels = h.split(separator: ".").map(String.init)
        if labels.count >= 2 { labels.removeLast() }                    // the TLD
        // co.uk, com.au, ac.jp — the second-level bit is not a name either.
        if labels.count >= 2, ["co", "com", "org", "net", "gov", "ac", "edu"].contains(labels.last!) {
            labels.removeLast()
        }
        var out = Set<String>()
        for l in labels {
            out.insert(l.replacingOccurrences(of: "-", with: ""))
            for piece in l.split(separator: "-") where piece.count >= 3 { out.insert(String(piece)) }
        }
        return out.filter { $0.count >= 2 }
    }

    /// Is this segment the site announcing itself? Exact wins outright. A loose substring
    /// match ("Apple Developer Documentation" against `developer.apple.com`) needs a token of
    /// four characters or more, because a three-letter token like `bbc` matches half the web.
    private static func isSite(_ segment: String, _ tokens: Set<String>) -> Bool {
        let s = squash(segment)
        guard !s.isEmpty else { return false }
        if tokens.contains(s) { return true }
        return tokens.contains { $0.count >= 4 && s.contains($0) }
    }

    /// A strapline, not a title: "A fast all-in-one JavaScript runtime". Long, or wordy, or
    /// opening with an article — real page titles almost never open with "The system for".
    private static func isTagline(_ s: String) -> Bool {
        let w = words(s)
        if w >= 6 || s.count >= 40 { return true }
        let first = s.split(whereSeparator: \.isWhitespace).first.map { squash(String($0)) } ?? ""
        return articles.contains(first) && w >= 4
    }

    /// Split on the separators, remembering which one followed each segment so the survivors
    /// can be put back together with the punctuation the site actually used.
    static func segments(_ s: String) -> [(text: String, after: String)] {
        var parts: [(text: String, after: String)] = []
        var rest = Substring(s)
        while true {
            var hit: (Range<Substring.Index>, String)?
            for sep in separators {
                if let r = rest.range(of: sep), hit == nil || r.lowerBound < hit!.0.lowerBound {
                    hit = (r, sep)
                }
            }
            guard let (r, sep) = hit else {
                parts.append((trimmed(String(rest)), ""))
                break
            }
            parts.append((trimmed(String(rest[rest.startIndex..<r.lowerBound])), sep))
            rest = rest[r.upperBound...]
        }
        return parts.filter { !$0.text.isEmpty }
    }

    private static func joined(_ parts: [(text: String, after: String)]) -> String {
        guard !parts.isEmpty else { return "" }
        var s = parts[0].text
        for i in 1..<parts.count { s += parts[i - 1].after + parts[i].text }
        return s
    }

    /// The whole cheap path. nil only when there is nothing left worth showing.
    ///
    /// Only ever *removes*, which is what makes "never longer than the original" a property
    /// of the code rather than a check bolted on afterwards.
    package static func clean(_ title: String, host: String?) -> String? {
        let normalized = trimmed(collapse(stripCounts(title)))
        guard !normalized.isEmpty else { return nil }
        var parts = segments(normalized)
        guard parts.count > 1 else { return normalized }
        let tokens = hostTokens(host)

        // 1. Taglines, from the tail. Before the host pass, and that ordering is load
        //    bearing: "Ars Technica - Serving the Technologist since 1998. …" matches the
        //    host at the *front*, so a host pass first would keep the strapline and throw
        //    away the name. The guard is that the head still looks like a label.
        while parts.count > 1, parts[0].text.count <= 30, isTagline(parts[parts.count - 1].text) {
            parts.removeLast()
        }

        // 2. Segments that say nothing: "Home - BBC News".
        while parts.count > 1, boilerplate.contains(parts[0].text.lowercased()) { parts.removeFirst() }
        while parts.count > 1, boilerplate.contains(parts[parts.count - 1].text.lowercased()) { parts.removeLast() }

        // 3. The site's name, and everything after it — once the site has introduced itself
        //    the rest is its strapline. "… | F-Droid - Free and Open Source Android App
        //    Repository" loses both halves in one cut. A leading one goes too, but only on an
        //    exact match, or "BBC Sport - …" would lose the "BBC Sport".
        if let last = parts.indices.last(where: { isSite(parts[$0].text, tokens) }), last > 0 {
            parts.removeSubrange(last...)
        }
        if parts.count > 1, tokens.contains(squash(parts[0].text)) { parts.removeFirst() }

        // 4. Last resort: a short trailing qualifier. Runs once unconditionally, because
        //    "中國 - 维基百科，自由的百科全书" is already inside the width budget and still
        //    mostly boilerplate, then keeps going only while the chip would overflow.
        //
        // ponytail: this is the one rule that can lose real information — "Bug 12345 - crash
        // on launch" becomes "Bug 12345". Accepted, because a 40pt chip cannot show the tail
        // either, and a user who disagrees double-clicks and renames it.
        var forced = true
        while parts.count > 1, forced || joined(parts).count > pinnedLimit {
            let tail = parts[parts.count - 1].text
            guard words(tail) <= 4, tail.count <= pinnedLimit else { break }
            parts.removeLast()
            forced = false
        }

        let out = trimmed(joined(parts))
        // Belt and braces: a cleaner that grew the title is a bug, and the raw title is
        // always a safe answer.
        guard !out.isEmpty, out.count <= title.count else { return normalized.isEmpty ? nil : normalized }
        return out
    }

    /// The site's own front page: no path, query or fragment, and no tenant subdomain.
    /// Also what the model is told, so the two never disagree.
    package nonisolated static func isHomePage(_ url: URL) -> Bool {
        guard url.path.isEmpty || url.path == "/", url.query == nil, url.fragment == nil,
              var host = url.host()?.lowercased() else { return false }
        for p in ["www.", "m.", "mobile."] where host.hasPrefix(p) { host.removeFirst(p.count) }
        let labels = host.split(separator: ".")
        let suffix = labels.count >= 3 && ["co", "com", "org", "net", "gov", "ac", "edu"].contains(labels[labels.count - 2])
        return labels.count <= (suffix ? 3 : 2)
    }

    /// A site's home page is called by the site's own name: "Linear - Plan and build
    /// products" at linear.app/ is "Linear", "(12) YouTube" is "YouTube". `clean` cannot do
    /// this — it drops a leading site name, which on a home page leaves only the strapline —
    /// and the model was measured doing the same. nil off the home page, or when no segment
    /// of the title is the site's name.
    ///
    /// Not on a tenant subdomain: ada.substack.com's home page is Ada's, not Substack's.
    package static func homeName(_ title: String, url: URL) -> String? {
        guard isHomePage(url) else { return nil }
        let tokens = hostTokens(url.host())
        return segments(trimmed(collapse(stripCounts(title))))
            .first { tokens.contains(squash($0.text)) }?.text
    }

    // MARK: - Storage
    //
    // Three dictionaries per profile, all url → string, and they are separate because their
    // lifetimes are: the cache is disposable, the rename is the user's own data, and the
    // pin-time name lives exactly as long as the pin.
    //
    // Which of the two names a pinned row, plainly: pinning a row runs `refresh`, and the
    // tidied name it writes into the cache — keyed by the pinned page, so a row that wanders
    // keeps it — is what the chip normally reads. `pinnedNames` is the fallback underneath,
    // for the four cases the cache has nothing to say about: a pin made with the tidier
    // switched off, a cache entry thrown away by the blow-away in `refresh`, a row `refresh`
    // stands aside for (a page that is not http), and a pin an importer brought in from
    // another browser, whose page nothing of ours has ever loaded.

    // Earlier caches include short titles that never reached the model. Start fresh so
    // those entries cannot suppress naming under the new policy.
    package static let cacheKey = "tidyTitleCacheV2"
    package static let overrideKey = "tidyTitleOverrides"
    package static let pinnedKey = "pinnedNames"
    /// Urls whose name in `overrideKey` was typed on a row inside a locked folder. That
    /// name never shows on a public row, whether or not the locked row's window is open.
    private static let lockedRenameKey = "tidyTitleLockedRenames"

    /// A provider change discards generated names, preserving manual and pin-time names.
    package static func invalidateGeneratedNames() {
        for key in UserDefaults.vane.dictionaryRepresentation().keys where key.hasPrefix(cacheKey) {
            UserDefaults.vane.removeObject(forKey: key)
        }
        decoded = decoded.filter { !$0.key.hasPrefix(cacheKey) }
    }

    /// `UserDefaults.dictionary(forKey:)` decodes the stored plist and hands back a fresh
    /// dictionary every time it is asked, and `title(for:)` asks up to three times — per
    /// row, per SwiftUI `body`. A loading row redraws on every progress tick, so a strip of
    /// twenty pinned tabs was decoding sixty plists a frame while the page was loading.
    ///
    /// Held until something writes. Everything that writes one of these three keys goes
    /// through `put` or `drop`, which is what makes that true.
    package static var decoded: [String: [String: String]] = [:]

    package static func dict(_ base: String, _ profileID: UUID) -> [String: String] {
        let key = ProfileManager.defaultsKey(base, profileID)
        if profileID == Profile.incognito.id { return decoded[key] ?? [:] }
        if let hit = decoded[key] { return hit }
        let d = UserDefaults.vane.dictionary(forKey: key) as? [String: String] ?? [:]
        decoded[key] = d
        return d
    }

    package static func put(_ base: String, _ profileID: UUID, _ url: String, _ value: String?) {
        var d = dict(base, profileID)
        d[url] = value
        store(d, base, profileID)
    }

    private static func store(_ d: [String: String], _ base: String, _ profileID: UUID) {
        let key = ProfileManager.defaultsKey(base, profileID)
        decoded[key] = d
        guard profileID != Profile.incognito.id else { return }
        if unwritten == nil { write(key) } else { unwritten?.insert(key) }
    }

    private static func write(_ key: String) {
        guard let d = decoded[key], !d.isEmpty else { return UserDefaults.vane.removeObject(forKey: key) }
        UserDefaults.vane.set(d, forKey: key)
    }

    private static var unwritten: Set<String>?

    /// Names changed by `body` are written once, after it. A write makes the next read of any
    /// setting gather them all again, and a run of tabs reads one and writes one for each.
    static func writingOnce(_ body: () -> Void) {
        guard unwritten == nil else { return body() }
        unwritten = []
        body()
        let keys = unwritten ?? []
        unwritten = nil
        keys.forEach(write)
    }

    /// Throw one of the three keys away, cache and all. The only other way they are written.
    package static func drop(_ base: String, _ profileID: UUID) {
        let key = ProfileManager.defaultsKey(base, profileID)
        UserDefaults.vane.removeObject(forKey: key)
        decoded[key] = [:]
    }

    /// The user's own name for this tab, from a double-click on the chip.
    package static func override(for url: URL, in profileID: UUID) -> String? {
        let name = dict(overrideKey, profileID)[url.absoluteString]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (name?.isEmpty ?? true) ? nil : name
    }

    /// The url's name as a row carries it into a saved layout, a Space's records or iCloud:
    /// none while a locked row stands for that url, the same check `title(for:)` makes, so
    /// a row saved now does not keep that name as its own.
    package static func portableOverride(for url: URL, in profileID: UUID, besides tab: Tab?) -> String? {
        shadowsLockedRow(url, in: profileID, besides: tab) ? nil : override(for: url, in: profileID)
    }

    /// A saved row name that is only its url's name, while a locked row stands for that url,
    /// goes back to being read from the url through `title(for:)` and its locked-row check,
    /// rather than becoming the row's own. Any other saved name stays the row's own, so
    /// renaming the row still renames only that row.
    package static func restoredName(_ saved: String, at url: URL, in profileID: UUID, besides tab: Tab? = nil) -> String? {
        !saved.isEmpty && saved == override(for: url, in: profileID)
            && shadowsLockedRow(url, in: profileID, besides: tab) ? nil : saved
    }

    /// nil clears it and hands the tab back to the tidier.
    package static func rename(_ url: URL, in profileID: UUID, to name: String?) {
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        put(overrideKey, profileID, url.absoluteString,
            (trimmedName?.isEmpty ?? true) ? nil : trimmedName)
        if trimmedName?.isEmpty ?? true { put(lockedRenameKey, profileID, url.absoluteString, nil) }
    }

    /// A page moving to another Space or profile takes its names along, unless its address
    /// has some there. `name` is the row's own, which wins over its address's; "" is the
    /// page's own title.
    package static func carry(_ urls: [URL], from source: UUID, to destination: UUID, name: String? = nil) {
        for url in urls {
            let typed = name ?? portableOverride(for: url, in: source, besides: nil)
            if let typed, !typed.isEmpty, override(for: url, in: destination) == nil {
                rename(url, in: destination, to: typed)
            }
            if pinnedName(for: url, in: destination) == nil, let pinned = pinnedName(for: url, in: source) {
                recordPinnedName(pinned, for: url, in: destination)
            }
        }
    }

    package static func rename(_ tab: Tab, to name: String?) {
        if tab.workspaceName != nil {
            tab.workspaceName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            TabStore.savePins(owning: tab)
            return
        }
        if let session = tab.easelSession, let name {
            session.edit { $0.title = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)) }
            return
        }
        // `key(for:)`, not `currentURL`: a rename typed on a wandered pinned row has to be
        // written under the url the chip reads it back from, or it lands on the page the row
        // went to and the row goes on wearing its old name.
        guard let url = key(for: tab) else { return }
        // The name under this url belongs to a live locked row too; writing it would rename
        // that row behind its lock while this one goes on showing the page's title. A name
        // merely typed on a locked row earlier does not block: renaming here replaces it,
        // and the mark below goes with it.
        // Protected, not merely locked: an unlocked folder's row owns its name all the same.
        guard !protectedRowShares(url, in: tab.profileID, besides: tab) else { return }
        rename(url, in: tab.profileID, to: name)
        if override(for: url, in: tab.profileID) != nil {
            put(lockedRenameKey, tab.profileID, url.absoluteString, isProtectedRow(tab) ? "1" : nil)
        }
        tab.objectWillChange.send()      // the chip re-reads `title(for:)`
    }

    /// What the page was called at the moment its row was pinned. Not a rename and not the
    /// cache: it is the raw title, written down once so a row that has since wandered still
    /// has something honest to be called when nothing else is remembered about its home.
    package static func pinnedName(for url: URL, in profileID: UUID) -> String? {
        let name = dict(pinnedKey, profileID)[url.absoluteString]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (name?.isEmpty ?? true) ? nil : name
    }

    /// Freeze a name against the page a row stands for. `Tab.kind`'s didSet is the caller
    /// that matters — it is the one place a row's home is decided, so it is also the one
    /// place a row's name is frozen and dropped — and a nil name clears it, which is what an
    /// unpin is. An importer bringing pinned tabs in from another browser calls this with
    /// the name that browser had for the row.
    package static func recordPinnedName(_ title: String?, for url: URL, in profileID: UUID) {
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        // An unpin clears its own name, so what piles up here is the pins that went while
        // nobody was watching — a Space deleted from the Library, a profile merged in.
        let names = dict(pinnedKey, profileID)
        if names.count > pinnedNameLimit[profileID] ?? 200 {
            let pinned = pinnedAddresses(in: profileID), kept = names.filter { pinned.contains($0.key) }
            pinnedNameLimit[profileID] = kept.count + 200
            store(kept, pinnedKey, profileID)
        }
        put(pinnedKey, profileID, url.absoluteString, (name?.isEmpty ?? true) ? nil : name)
    }

    /// How many names a profile may gather before the ones no row wears are looked for.
    private static var pinnedNameLimit: [UUID: Int] = [:]

    /// Every address a favourite or pinned row stands for, in any Space, loaded or saved.
    private static func pinnedAddresses(in profileID: UUID) -> Set<String> {
        let spaces = ProfileManager.shared.spaces(for: profileID)
        var found = Set(spaces.flatMap { $0.pinnedURLs + ($0.pinnedTabURLs ?? []) }.map(\.absoluteString))
        found.formUnion(UserDefaults.vane.stringArray(forKey: TabStore.defaultsKey(.favourite, profileID)) ?? [])
        for store in TabStore.all where store.profileID == profileID {
            found.formUnion(store.everyTab.compactMap { $0.homeURL?.absoluteString })
        }
        return found
    }

    /// Whether a title is the page's own or a stand-in for one that has not arrived. A row
    /// pinned while it was still loading is wearing "New Tab"; a parked one is wearing the
    /// host label `TabStore.homeTitle` puts on a page this profile has never been to. Freeze
    /// either and the row wears it forever — `refresh` skips those titles too, so nothing
    /// would ever come along and better it.
    ///
    /// Pure, so `selfcheck --pure` can drive it: it is the rule both the pin (`Tab.kind`'s
    /// didSet) and the backfill (`note`) are gated on, and they are the write and the repair
    /// of the same field.
    package nonisolated static func realTitle(_ title: String, at url: URL?) -> Bool {
        guard !title.isEmpty, title != "New Tab" else { return false }
        guard let url else { return true }
        return title != TabStore.homeTitle(known: nil, url: url)
    }

    /// A title has arrived for a tab. The one thing this is for: a row pinned before its page
    /// had a title of its own — pinned mid-load, or pinned while parked — recorded nothing,
    /// and this is where it finally gets a name. First real title wins, so a row that has
    /// since wandered is never renamed after the page it went to; only a row still at home,
    /// with nothing recorded, records anything here.
    ///
    /// Every eligible home title also refreshes the generated name when its cache is empty,
    /// including saved rows whose original pinned name has already been recorded.
    static func note(_ tab: Tab) {
        guard tab.stays, !tab.isPrivate, tab.atHome, let home = tab.homeURL,
              realTitle(tab.title, at: home) else { return }
        if pinnedName(for: home, in: tab.profileID) == nil {
            recordPinnedName(tab.title, for: home, in: tab.profileID)
        }
        // Existing pins need a chance to refill an invalidated generated-name cache too.
        TidyHooks.refreshTitle(tab)
    }

    // MARK: - What the UI shows

    /// The url a row is *named* by. Arc's rule, and the whole of the frozen name: a row that
    /// stays is a place — the page it was pinned at — so browsing it somewhere else changes
    /// the page under it and not the name on it. A Today tab is named by where it is, as
    /// every tab always was, and a row pinned while it was still blank has no home to be
    /// named by and falls back to the page it is on.
    ///
    /// Pure, so `selfcheck --pure` can drive it with no tab in the room: it is the one place
    /// this key is decided, and a chrome that read it one way while the store wrote it
    /// another is a pinned row named after whatever link it last followed.
    package nonisolated static func named(stays: Bool, home: URL?, at: URL?) -> URL? {
        stays ? (home ?? at) : at
    }

    /// `named` with a tab's three fields in it. Every caller that reads a name and every
    /// caller that writes one goes through this and nothing else — `title(for:)`,
    /// `rename(_ tab:to:)` and `TabActions.rename` — because a chrome that showed the name
    /// under one url while a rename wrote it under another is a rename that does nothing.
    package static func key(for tab: Tab) -> URL? {
        named(stays: tab.stays, home: tab.homeURL, at: tab.currentURL)
    }

    /// The order the names are tried in, as one expression so `check()` can prove it: what
    /// the user typed, then what the tidier made of the pinned page, then the title that
    /// page had at the moment it was pinned. The recorded title stands in for the live one
    /// and goes through the same cleaner, so a row whose name was frozen before the tidier
    /// ever ran still reads as a chip rather than as a paragraph.
    package static func pick(override: String?, tidied: String?, recorded: String?,
                     raw: String, host: String?) -> String {
        if let override { return override }
        if let tidied { return tidied }
        let text = recorded ?? raw
        // The deterministic answer is available *now*, so show it rather than flashing the
        // long title while `refresh` decides whether to ask the model.
        return cleaned(text, host: host) ?? text
    }

    /// `clean` is pure and every row asks for its title on every sidebar update, a tab
    /// switch included. ponytail: whole-memo reset at 512 entries; an LRU if churn shows.
    private struct CleanKey: Hashable { let title: String; let host: String? }
    private static var cleanMemo: [CleanKey: String?] = [:]
    private static func cleaned(_ title: String, host: String?) -> String? {
        let key = CleanKey(title: title, host: host)
        if let hit = cleanMemo[key] { return hit }
        if cleanMemo.count >= 512 { cleanMemo.removeAll(keepingCapacity: true) }
        let value = clean(title, host: host)
        cleanMemo[key] = value
        return value
    }

    /// What a Space's ghost calls a row it has no `Tab` for — the sidebar sliding under a
    /// swipe is built from `spaces.json`, and for the width of that swipe it used to call
    /// every row by its host. Same ladder as `title(for:)`, with the sidecar's saved title
    /// standing in for the live one, and the host only when nothing has ever named the row.
    package static func previewName(for url: URL, in profileID: UUID, saved: String?, stays: Bool = true) -> String {
        let raw = previewRaw(saved: saved, url: url)
        if shadowsLockedRow(url, in: profileID, besides: nil) { return raw }
        return rowName(for: url, in: profileID, raw: raw, stays: stays)
    }

    /// The bottom rung: the saved title when it is a real one, else the host without its
    /// `www.` — the same label the address pill would show.
    package nonisolated static func previewRaw(saved: String?, url: URL) -> String {
        if let saved, realTitle(saved, at: url) { return saved }
        return Files.pillLabel(url) ?? url.absoluteString
    }

    /// The one thing the chrome should call. Sync, because SwiftUI's `body` is.
    ///
    /// ponytail: the rename wins even for an unpinned tab. "Never retitle an unpinned tab"
    /// is a rule about *us* inventing a name behind the user's back; a name the user typed
    /// is not us, and Arc keeps it across an unpin too.
    package static func title(for tab: Tab) -> String {
        if let name = tab.workspaceName { return name.isEmpty ? tab.title : name }
        if tab.easelID != nil || tab.vanePage != nil { return tab.title }
        guard let url = key(for: tab) else { return tab.title }
        if shadowsLockedRow(url, in: tab.profileID, besides: tab) { return tab.title }
        return rowName(for: url, in: tab.profileID, raw: tab.title, stays: tab.stays)
    }

    /// Names are kept per profile and URL, so a row in a locked folder would lend its name
    /// to any public row at the same page. While a locked row stands for that URL, the
    /// others wear the page's own title.
    ///
    /// ponytail: live windows only (stores, their stashed Spaces). A locked folder in a Space
    /// no window has loaded this session does not shadow; reading every saved shape on each
    /// title is the upgrade if that matters. Stores with nothing locked cost one cached lookup.
    package static func shadowsLockedRow(_ url: URL, in profileID: UUID, besides tab: Tab?) -> Bool {
        if dict(lockedRenameKey, profileID)[url.absoluteString] != nil, !(tab.map(isProtectedRow) ?? false) { return true }
        return liveLockedRowShares(url, in: profileID, besides: tab)
    }

    private static func liveLockedRowShares(_ url: URL, in profileID: UUID, besides tab: Tab?) -> Bool {
        TabStore.all.contains { store in
            store.profileID == profileID && store.hasLockedTab { $0 !== tab && key(for: $0) == url }
        }
    }

    /// Renames only, so the per-row folder walk stays off the display path.
    private static func protectedRowShares(_ url: URL, in profileID: UUID, besides tab: Tab) -> Bool {
        TabStore.all.contains { store in
            store.profileID == profileID && store.everyTab.contains { $0 !== tab && key(for: $0) == url && isProtectedRow($0) }
        }
    }

    /// Whether the row sits in a folder that needs authentication, unlocked right now or
    /// not: a locked row is renamed while it is unlocked.
    private static func isProtectedRow(_ tab: Tab) -> Bool {
        let row = tab.id.uuidString
        return TabStore.all.contains { store in
            store.profileID == tab.profileID
                && ([store.pins, store.todayShape] + store.stashes.values.flatMap { [$0.pins, $0.todayShape] }).contains {
                    $0.index(of: row) != nil && !$0.lockedFolders(for: row, unlocked: []).isEmpty
                }
        }
    }

    /// The real row and its swipe preview must agree about which titles can be tidied.
    private static func rowName(for url: URL, in profileID: UUID, raw: String, stays: Bool) -> String {
        let typed = override(for: url, in: profileID)
        // The name a row was pinned under is not an AI feature — it is a page title, written
        // down — so the toggle does not withhold it. What the toggle withholds is the tidier:
        // the cached name, and the cleaner `pick` runs over whatever it ends up showing.
        let recorded = stays ? pinnedName(for: url, in: profileID) : nil
        guard enabled, stays else { return typed ?? recorded ?? raw }
        return pick(override: typed,
                    tidied: dict(cacheKey, profileID)[url.absoluteString],
                    recorded: recorded,
                    raw: raw, host: url.host())
    }

    /// The menu and the request share this gate. A wandered row needs its home's saved
    /// title; the current page's title must never become the pinned row's name.
    package static func canRegenerate(_ tab: Tab) -> Bool {
        guard AIHooks.enabled(), enabled, tab.kind == .pinned, !tab.isPrivate,
              tab.workspaceName == nil, tab.easelID == nil,
              let url = key(for: tab), ["http", "https"].contains(url.scheme ?? "") else { return false }
        return pinnedName(for: url, in: tab.profileID) != nil
            || (tab.atHome && realTitle(tab.title, at: url))
    }

    package struct RegenerationKey: Hashable {
        package let profileID: UUID
        package let url: URL
        package init(profileID: UUID, url: URL) { self.profileID = profileID; self.url = url }
    }
    /// In-flight Regenerate Title requests (Sources/VaneAI/TidyTitlesModel.swift).
    package static var regenerations: [RegenerationKey: UUID] = [:]

    /// Drop everything remembered for a profile. For profile deletion and for a settings
    /// toggle that should not leave stale names behind.
    package static func forget(_ profileID: UUID) {
        regenerations = regenerations.filter { $0.key.profileID != profileID }
        for base in [cacheKey, overrideKey, pinnedKey, lockedRenameKey] { drop(base, profileID) }
    }
}
