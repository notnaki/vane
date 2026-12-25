import Foundation
import vane

// Tidy Titles' model half: asking for a name, checking it, and filling the cache. The cache
// itself and `title(for:)`, which every row reads while drawing, stay in vane.
extension TidyTitles {
    // MARK: - The model, and the net under it

    /// The model has a token budget, so it stops mid-phrase: measured, "Installing Tailwind
    /// CSS with Vite - Tailwind CSS" came back as "Installing Tailwind CSS with". A trailing
    /// preposition is always the cut showing, never the title.
    private static let dangling: Set<String> = [
        "with", "and", "or", "the", "a", "an", "of", "for", "to", "in", "on", "by", "from", "at", "as",
    ]

    /// Whatever the model said, treated as text a hostile page influenced — see the long
    /// note in AppleAI about why. A shortened title is a *selection* from the original, so
    /// every real word in the answer has to be a word of the original.
    ///
    /// Whole words, not substrings, and that is measured too: with substring matching the
    /// model turned "Ars Technica - Serving the Technologist since 1998…" into "Tech News",
    /// which passed because "tech" hides inside "Technica" and "Technologist". It is a new
    /// name for the site, not a shortening of the title, and a shortener that renames things
    /// is the one failure mode worth being strict about. The cost of being strict is a
    /// rejected inflection ("Programs" for "program"), and a rejection just falls back to
    /// the deterministic answer.
    static func validate(_ answer: String, original: String) -> String? {
        var a = trimmed(collapse(answer))
        while let last = a.split(whereSeparator: \.isWhitespace).last,
              a.split(whereSeparator: \.isWhitespace).count > 1,
              dangling.contains(squash(String(last))) {
            a = trimmed(String(a.dropLast(last.count)))
        }
        guard !a.isEmpty, a.count <= original.count, a.count <= modelLimit else { return nil }
        let vocabulary = Set(original.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let all = a.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        // Short words carry no evidence, so they are dropped — unless that leaves nothing,
        // which is what happens on CJK where a whole title is two characters.
        var terms = all.filter { $0.count >= 3 }
        if terms.isEmpty { terms = all }
        guard !terms.isEmpty, terms.allSatisfy(vocabulary.contains) else { return nil }
        // The model re-cases ("chatgpt", "Apollo Program"); every word it kept is the
        // title's word, so put the title's spelling back.
        let spelled = Dictionary(original.split(whereSeparator: \.isWhitespace).map { (String($0).lowercased(), String($0)) },
                                 uniquingKeysWith: { first, _ in first })
        return a.split(separator: " ").map { spelled[$0.lowercased()] ?? String($0) }.joined(separator: " ")
    }

    /// What `tidy` came back with, and which half of it answered. `fromModel` is the whole
    /// reason the pair exists: the row shimmers for a name the model wrote and for nothing
    /// else, and "the model was asked" is not the same question as "the model answered" —
    /// an unavailable, refused or timed-out ask falls back to the cheap name, which arrives
    /// silently the way every other title does.
    struct Tidied: Equatable, Sendable {
        var text: String
        var fromModel: Bool
    }

    /// Ask for a concise name even when the page title or deterministic label is short.
    /// A home page is the exception: its name is the site's, and no model is asked
    /// (`homeName`). `home: false` is Regenerate, which asked for the model by name.
    static func tidy(title: String, url: URL, home: Bool = true,
                     generate: (String, URL) async -> String? = { await AIHooks.shortTitle($0, $1, { true }, false) }) async -> Tidied? {
        if home, let name = homeName(title, url: url) { return Tidied(text: name, fromModel: false) }
        let host = url.host()
        let cleaned = clean(title, host: host)
        // AppleAI returns nil for every kind of "no answer" — unavailable, off, refused,
        // timed out — and every one of them means the same thing here: keep the cheap one.
        guard let raw = await generate(title, url),
              let checked = validate(raw, original: title) else {
            return cleaned.map { Tidied(text: $0, fromModel: false) }
        }
        return Tidied(text: checked, fromModel: true)
    }

    /// An explicit request bypasses the cache. Keep the old name until a valid model
    /// answer arrives, then replace any manual name and use the normal AI title reveal.
    static func regenerate(_ tab: Tab,
                           generate: (String, URL) async -> String? = { await AIHooks.shortTitle($0, $1, { true }, true) }) async {
        guard canRegenerate(tab), let url = key(for: tab) else { return }
        let profileID = tab.profileID
        // At home the page's title of today: a document renamed since it was pinned is why
        // someone asks. A wandered row has only the title its home was pinned under.
        let raw = tab.atHome && realTitle(tab.title, at: url) ? tab.title : pinnedName(for: url, in: profileID) ?? tab.title
        let typed = override(for: url, in: profileID)
        let revision = UserDefaults.vane.integer(forKey: "aiSettingsRevision")
        let requestKey = RegenerationKey(profileID: profileID, url: url)
        let request = UUID()
        regenerations[requestKey] = request
        defer {
            if regenerations[requestKey] == request { regenerations[requestKey] = nil }
        }
        guard let out = await tidy(title: raw, url: url, home: false, generate: generate), out.fromModel,
              !Task.isCancelled, regenerations[requestKey] == request,
              revision == UserDefaults.vane.integer(forKey: "aiSettingsRevision"),
              canRegenerate(tab), key(for: tab) == url,
              override(for: url, in: profileID) == typed else { return }
        let was = title(for: tab)
        rename(url, in: profileID, to: nil)
        put(cacheKey, profileID, url.absoluteString, out.text)
        tab.noteAITitle(replacing: was)
    }

    /// Fill the cache for a favorite or pinned tab. Fire and forget:
    /// call it when a tab is pinned and when a pinned tab finishes retitling.
    ///
    /// The cache is what keeps a pinned tab from re-running a multi-second inference on every
    /// reload, and it is persisted per profile so a relaunch does not pay for it again.
    ///
    /// ponytail: keyed by url, so a single-page app that swaps its title without navigating
    /// keeps the first name it was tidied under. Ceiling: refreshing it would need a
    /// title-versus-cache comparison on every KVO tick, which is a lot of machinery to fix
    /// the label on a chip.
    ///
    /// A row that has wandered off its home is not tidied at all: the title in front of us
    /// belongs to the page it went to, and the name on the row belongs to the page it was
    /// pinned at (`named`), so tidying here would spend an inference on a name nothing will
    /// ever show. At home the two urls are the same one, which is every call that matters —
    /// a tab is refreshed as it is pinned.
    private static func isLocked(_ tab: Tab) -> Bool {
        TabStore.all.contains { $0.profileID == tab.profileID && $0.isTabLocked(tab.id) }
    }

    @discardableResult
    static func refresh(_ tab: Tab,
                        generate: (@MainActor (String, URL) async -> String?)? = nil) -> Task<Void, Never>? {
        guard enabled, tab.stays, !tab.isPrivate, tab.atHome,
              !isLocked(tab),
              let url = tab.currentURL, url.scheme?.hasPrefix("http") == true else { return nil }
        let key = url.absoluteString
        guard dict(cacheKey, tab.profileID)[key] == nil else { return nil }
        let raw = tab.title
        guard !raw.isEmpty, raw != "New Tab" else { return nil }
        let profileID = tab.profileID
        let aiRevision = UserDefaults.vane.integer(forKey: "aiSettingsRevision")
        return Task { @MainActor [weak tab] in
            guard let tab, !isLocked(tab) else { return }
            let generation = generate ?? { [weak tab] title, url in
                await AIHooks.shortTitle(title, url, {
                    guard let tab else { return false }
                    return !isLocked(tab)
                }, false)
            }
            guard let out = await tidy(title: raw, url: url, generate: generation),
                  !isLocked(tab),
                  aiRevision == UserDefaults.vane.integer(forKey: "aiSettingsRevision"),
                  dict(cacheKey, profileID)[key] == nil else { return }
            // Read *before* the cache is written, because `title(for:)` reads the cache: this
            // is the name the row is showing at this instant, and it is what the shimmer
            // fades out from under the new one.
            let was = title(for: tab)
            var cache = dict(cacheKey, profileID)
            // ponytail: no LRU. A pinned strip is a handful of urls; if it ever gets absurd,
            // throwing the whole cache away costs one re-run per pin and zero code.
            if cache.count > 200 {
                drop(cacheKey, profileID)
                cache = [:]
            }
            put(cacheKey, profileID, key, out.text)
            // A name the model wrote is an event about the row and is announced as one; the
            // cheap answer is just a title and arrives the way titles always have.
            if out.fromModel { tab.noteAITitle(replacing: was) }
            else { tab.objectWillChange.send() }
        }
    }

    // MARK: - check

    /// Offline only: the per-profile rename storage, which is user data.
    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }
        // --- Storage. Two profiles, restored afterwards so check() leaves no footprint. ---
        let alpha = UUID(uuidString: "00000000-0000-0000-0000-0000000A1FA0")!
        let beta = UUID(uuidString: "00000000-0000-0000-0000-0000000BE7A0")!
        let keys = [alpha, beta].flatMap {
            [ProfileManager.defaultsKey(cacheKey, $0), ProfileManager.defaultsKey(overrideKey, $0),
             ProfileManager.defaultsKey(pinnedKey, $0)]
        } + ["tidyTitles"]
        let saved = keys.map { ($0, UserDefaults.vane.object(forKey: $0)) }
        // These go straight to UserDefaults, behind `dict`'s back, so the memo has to go too
        // — on the way in and on the way out.
        defer {
            for (k, v) in saved { UserDefaults.vane.set(v, forKey: k) }
            decoded.removeAll()
        }
        for k in keys { UserDefaults.vane.removeObject(forKey: k) }
        decoded.removeAll()

        let docs = URL(string: "https://docs.example.com/guide")!
        let other = URL(string: "https://other.example.com/")!

        assert("nothing renamed reads back as nil", override(for: docs, in: alpha) == nil)
        rename(docs, in: alpha, to: "Guide")
        assert("a rename round-trips", override(for: docs, in: alpha) == "Guide")
        assert("a rename is keyed by url, not by profile alone", override(for: other, in: alpha) == nil)
        assert("a rename in one profile is invisible in another", override(for: docs, in: beta) == nil)
        rename(docs, in: beta, to: "Handbook")
        assert("the two profiles hold different names",
               override(for: docs, in: alpha) == "Guide" && override(for: docs, in: beta) == "Handbook")
        rename(docs, in: alpha, to: nil)
        assert("nil clears the rename", override(for: docs, in: alpha) == nil)
        assert("clearing one profile leaves the other alone", override(for: docs, in: beta) == "Handbook")
        rename(docs, in: beta, to: "   ")
        assert("an all-whitespace rename clears rather than blanking the tab",
               override(for: docs, in: beta) == nil)

        // --- The frozen name: what a row that stays is called, and the page it is called by ---
        assert("nothing pinned reads back as nil", pinnedName(for: docs, in: alpha) == nil)
        recordPinnedName("Guide - Docs", for: docs, in: alpha)
        assert("a pinned name round-trips", pinnedName(for: docs, in: alpha) == "Guide - Docs")
        assert("a pinned name is keyed by url", pinnedName(for: other, in: alpha) == nil)
        assert("a pinned name in one profile is invisible in another",
               pinnedName(for: docs, in: beta) == nil)
        recordPinnedName(nil, for: docs, in: alpha)
        assert("unpinning clears the name the row was frozen under",
               pinnedName(for: docs, in: alpha) == nil)
        recordPinnedName("  ", for: docs, in: alpha)
        assert("a page with nothing but spaces for a title records no name",
               pinnedName(for: docs, in: alpha) == nil)
        // What may be frozen at all. A row pinned before its page had a title of its own
        // must record nothing, or the placeholder is the name forever: `refresh` skips those
        // titles too, so nothing would ever come along and better it.
        assert("a row pinned mid-load freezes nothing", !realTitle("New Tab", at: docs))
        assert("nor does a parked row wearing its host",
               !realTitle("docs.example.com", at: docs))
        assert("nor one with no title at all", !realTitle("", at: docs))
        assert("the page's own title is what gets frozen", realTitle("Guide - Docs", at: docs))
        assert("a Space's ghost calls a row by the title the sidecar saved for it",
               previewRaw(saved: "Guide - Docs", url: docs) == "Guide - Docs")
        assert("…and by its host only when nothing real was saved",
               previewRaw(saved: "docs.example.com", url: docs) == "docs.example.com"
                   && previewRaw(saved: nil, url: URL(string: "https://www.google.com/search?q=x")!)
                       == "google.com")

        // The key, from both sides. The rename and the chip are one expression — `key(for:)`,
        // which is `named` with a tab's fields in it — and this is that expression driven
        // with a wandered pinned row's three values, the case where the two used to differ.
        let wandered = named(stays: true, home: docs, at: other)!
        rename(wandered, in: alpha, to: "Mine")
        assert("a rename on a wandered pinned row is written under its home",
               override(for: named(stays: true, home: docs, at: other)!, in: alpha) == "Mine")
        assert("and not under the page it wandered to", override(for: other, in: alpha) == nil)
        rename(wandered, in: alpha, to: nil)

        recordPinnedName("Guide", for: docs, in: beta)
        forget(beta)
        assert("a forgotten profile takes its pinned names with it",
               pinnedName(for: docs, in: beta) == nil)

        // Names pile up when their pins go unseen; clearing them out spares the rows that stay.
        let favourites = TabStore.defaultsKey(.favourite, beta)
        func gone(_ n: Int) -> URL { URL(string: "https://gone.example/\(n)")! }
        UserDefaults.vane.set([docs.absoluteString], forKey: favourites)
        recordPinnedName("Guide", for: docs, in: beta)
        for n in 0...200 { recordPinnedName("Gone", for: gone(n), in: beta) }
        assert("too many pinned names drops the ones no row wears, and only those",
               pinnedName(for: docs, in: beta) == "Guide" && pinnedName(for: gone(0), in: beta) == nil
                   && pinnedName(for: gone(200), in: beta) == "Gone")
        UserDefaults.vane.removeObject(forKey: favourites)
        forget(beta)

        // The precedence, in the order the row reads it.
        assert("a name the user typed beats everything",
               pick(override: "Mine", tidied: "Tidied", recorded: "Recorded",
                    raw: "Raw - Site", host: "example.com") == "Mine")
        assert("the tidied name of the pinned page beats the name it was pinned under",
               pick(override: nil, tidied: "Tidied", recorded: "Recorded",
                    raw: "Raw - Site", host: "example.com") == "Tidied")
        assert("the name the page had when it was pinned beats the page it wandered to",
               pick(override: nil, tidied: nil, recorded: "Apollo program - Wikipedia",
                    raw: "Google", host: "en.wikipedia.org") == "Apollo program")
        assert("with nothing recorded the row is the cleaned-up page it is on",
               pick(override: nil, tidied: nil, recorded: nil,
                    raw: "Apollo program - Wikipedia", host: "en.wikipedia.org")
                   == "Apollo program")

        // The key. A row that stays is named by its home wherever it has been; a Today tab
        // is named by the page it is on, exactly as every tab always was.
        assert("a wandered pinned row is still named by the page it was pinned at",
               named(stays: true, home: docs, at: other) == docs)
        assert("a Today tab is named by the page it is on",
               named(stays: false, home: docs, at: other) == other)
        assert("a row pinned while it was still blank is named by where it went",
               named(stays: true, home: nil, at: other) == other)
        assert("a row with no page at all has no name to look up",
               named(stays: true, home: nil, at: nil) == nil)

        UserDefaults.vane.removeObject(forKey: "tidyTitles")
        let byDefault = enabled
        enabled = false
        let offRoundTrip = enabled
        enabled = true
        assert("tidying is on unless it was turned off", byDefault == true)
        assert("the switch round-trips through UserDefaults", offRoundTrip == false && enabled == true)

        // --- What the model's answer becomes ---
        assert("a home page is called by the site, not its strapline",
               homeName("Linear - Plan and build products", url: URL(string: "https://linear.app/")!) == "Linear")
        assert("…with its unread count gone",
               homeName("(12) YouTube", url: URL(string: "https://www.youtube.com/")!) == "YouTube")
        assert("a tenant's home page is not named after the platform",
               homeName("Ada's Notes | Substack", url: URL(string: "https://ada.substack.com/")!) == nil)
        assert("a page under the home page is not a home page",
               homeName("Linear - Issues", url: URL(string: "https://linear.app/acme/issues")!) == nil)
        assert("the model's casing gives way to the title's",
               validate("chatgpt", original: "ChatGPT") == "ChatGPT"
                   && validate("Apollo Program", original: "Apollo program - Wikipedia") == "Apollo program")

        return out
    }
}
