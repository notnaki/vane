import AppKit
import SQLite3
import SwiftUI
import vane
import VaneCore

/// One detected profile directory. `path` is the directory that holds the data files, so
/// callers never have to know a vendor's layout.
struct BrowserProfile: Sendable {
    let browser: String
    let profile: String
    let path: URL
    var hasHistory: Bool
    var hasBookmarks: Bool
    /// The name the browser itself shows (Chrome's `Local State`, Firefox's `profiles.ini`);
    /// `profile` stays the folder, which code matches on.
    var name: String? = nil
    var label: String { name ?? profile }
}

extension BrowserImport {

    // MARK: Detection

    /// Vendor directory per browser. Opera and Arc are the odd ones — Opera keeps its data
    /// in the vendor directory itself, Arc hides its profiles one level down in "User Data".
    static let chromiumVendors: [(String, String)] = [
        ("Chrome",   "Google/Chrome"),
        ("Chromium", "Chromium"),
        ("Edge",     "Microsoft Edge"),
        ("Brave",    "BraveSoftware/Brave-Browser"),
        ("Vivaldi",  "Vivaldi"),
        ("Opera",    "com.operasoftware.Opera"),
        ("Arc",      "Arc/User Data"),
        // ponytail: history and bookmarks only for these; cookies need a Safe Storage identity
        // in `ChromiumCookies.identity`, added when someone confirms each Keychain item name.
        ("Opera GX", "com.operasoftware.OperaGX"),
        ("Dia",      "Dia/User Data"),
        ("Comet",    "Comet"),
        ("Thorium",  "Thorium"),
        ("Helium",   "net.imput.helium"),
        // Arc replacements on Chromium or CEF. Their Spaces come from `IndieImport`; these
        // entries bring the Chromium history and bookmarks beside them.
        ("Cra",       "Cra/Chromium"),
        ("Magnetite", "Magnetite/cef"),
        ("Crest",     "Crest/Chromium"),
        ("Compass",   "Compass"),
        ("woven",     "woven"),
        ("ilo",       "ilo"),
        ("Bay",       "in.krishkalaria.bay/Chromium"),
        ("Circa",     "Orbit/Chromium"),
    ]

    /// Firefox and its forks: each keeps its profiles in one folder.
    static let geckoVendors: [(String, String)] = [
        ("Firefox", "Firefox/Profiles"), ("Zen", "zen/Profiles"), ("Floorp", "Floorp/Profiles"),
        ("LibreWolf", "librewolf/Profiles"), ("Waterfox", "Waterfox/Profiles"),
    ]

    struct Discovery: Sendable {
        var profiles: [BrowserProfile] = []
        var unavailable: [String] = []
    }

    static func detect(home: URL) -> [BrowserProfile] { discover(home: home).profiles }

    /// `allowed` names the browsers whose folders Vane holds a grant for (`ImportAccess`);
    /// nil means every folder is readable, outside the sandbox. A browser not in it is not
    /// looked at at all, not even to check that its folder exists.
    static func discover(home: URL, installedBrowsers: Set<String> = [], allowed: Set<String>? = nil) -> Discovery {
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let fm = FileManager.default
        var discovery = Discovery()
        func readable(_ root: URL, browser: String) -> Bool {
            guard allowed?.contains(browser) ?? true, fm.fileExists(atPath: root.path) else { return false }
            do { _ = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil); return true }
            catch {
                // Helpers can leave support folders for browsers never installed.
                // A denied path is not evidence of an installation or a library.
                if installedBrowsers.contains(browser), accessDenied(error) {
                    discovery.unavailable.append(browser)
                }
                return false
            }
        }

        for (name, vendor) in chromiumVendors {
            let root = appSupport.appendingPathComponent(vendor)
            guard readable(root, browser: name) else { continue }
            discovery.profiles += chromiumProfiles(browser: name, root: root)
        }

        for (browser, vendor) in geckoVendors {
            let firefox = appSupport.appendingPathComponent(vendor)
            guard readable(firefox, browser: browser) else { continue }
            let names = geckoNames(firefox.deletingLastPathComponent().appendingPathComponent("profiles.ini"))
            for dir in (try? fm.contentsOfDirectory(at: firefox, includingPropertiesForKeys: nil)) ?? []
            where fm.fileExists(atPath: dir.appendingPathComponent("places.sqlite").path) {
                discovery.profiles.append(BrowserProfile(browser: browser, profile: dir.lastPathComponent,
                                      path: dir, hasHistory: true, hasBookmarks: true,
                                      name: names[dir.standardizedFileURL.path]))
            }
        }
        // Arc replacements that keep everything in their own files (Search, Zigzag, Airc, …).
        let chromiumNames = Set(chromiumVendors.map(\.0))
        for indie in IndieImport.browsers
        where !(chromiumNames.contains(indie.name) && discovery.profiles.contains { $0.browser == indie.name }) {
            // A Chromium-based one with no Chromium profile yet (Crest used only on WebKit)
            // still gets its Spaces through its library folder.
            let root = appSupport.appendingPathComponent(indie.folder)
            guard readable(root, browser: indie.name),
                  fm.fileExists(atPath: root.appendingPathComponent(indie.marker).path) else { continue }
            discovery.profiles.append(BrowserProfile(browser: indie.name, profile: "Library", path: root,
                                                     hasHistory: true, hasBookmarks: true))
        }

        // Every named root, so the shape scan never lists a browser twice (Opera's profile
        // *is* its root; Airc keeps a Chromium folder inside its library). Only outside the
        // sandbox: it walks all of Application Support, which no grant names.
        let named = chromiumVendors.map(\.1) + IndieImport.browsers.map(\.folder)
            + geckoVendors.map { String($0.1.split(separator: "/")[0]) }
        if allowed == nil {
            discovery.profiles += otherBrowsers(in: appSupport, known: Set(named.map {
                appSupport.appendingPathComponent($0).standardizedFileURL.path }))
        }

        let orion = appSupport.appendingPathComponent("Orion")
        if readable(orion, browser: "Orion") {
            for dir in (try? fm.contentsOfDirectory(at: orion, includingPropertiesForKeys: nil)) ?? [] {
                let history = fm.fileExists(atPath: dir.appendingPathComponent("history").path)
                let bookmarks = fm.fileExists(atPath: dir.appendingPathComponent("favourites.plist").path)
                if history || bookmarks {
                    discovery.profiles.append(BrowserProfile(browser: "Orion", profile: dir.lastPathComponent,
                        path: dir, hasHistory: history, hasBookmarks: bookmarks))
                }
            }
        }

        // Safari is listed on existence alone: TCC lets us stat these files but not open
        // them, so whether they are actually readable only comes out at import time.
        let safari = home.appendingPathComponent("Library/Safari")
        let safariAllowed = allowed?.contains("Safari") ?? true
        let hasHistory = safariAllowed && fm.fileExists(atPath: safari.appendingPathComponent("History.db").path)
        let hasMarks = safariAllowed && fm.fileExists(atPath: safari.appendingPathComponent("Bookmarks.plist").path)
        if hasHistory || hasMarks {
            discovery.profiles.append(BrowserProfile(browser: "Safari", profile: "Default", path: safari,
                                      hasHistory: hasHistory, hasBookmarks: hasMarks))
        }
        discovery.profiles = distinctLabels(discovery.profiles)
        return discovery
    }

    /// Two profiles of one browser that show the same name get their folder beside it.
    static func distinctLabels(_ profiles: [BrowserProfile]) -> [BrowserProfile] {
        var counts: [String: Int] = [:]
        for p in profiles { counts[p.browser + "\u{0}" + p.label, default: 0] += 1 }
        return profiles.map { p in
            guard let name = p.name, counts[p.browser + "\u{0}" + name, default: 0] > 1 else { return p }
            var copy = p
            copy.name = "\(name) (\(p.profile))"
            return copy
        }
    }

    /// `profiles.ini`'s `Name=` per profile folder (standardized path).
    static func geckoNames(_ ini: URL) -> [String: String] {
        guard let text = try? String(contentsOf: ini, encoding: .utf8) else { return [:] }
        let base = ini.deletingLastPathComponent()
        var out: [String: String] = [:]
        var relative = true, path: String?, name: String?
        func flush() {
            defer { relative = true; path = nil; name = nil }
            guard let path, !path.isEmpty, let name, !name.isEmpty else { return }
            let dir = relative ? base.appendingPathComponent(path) : URL(fileURLWithPath: path)
            out[dir.standardizedFileURL.path] = name
        }
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("[") { flush() }
            else if line.hasPrefix("Path=") { path = String(line.dropFirst(5)) }
            else if line.hasPrefix("Name=") { name = String(line.dropFirst(5)) }
            else if line.hasPrefix("IsRelative=") { relative = line.hasSuffix("1") }
        }
        flush()
        return out
    }

    /// Every other Chromium- or Gecko-based browser in Application Support, found by shape
    /// rather than by name: most Arc replacements are a Chromium or Firefox fork under their
    /// own folder. A Chromium profile counts only with both `History` and a `Sessions` folder,
    /// which Electron apps and embedded web views (VS Code, Slack, Notion) don't keep; a Gecko
    /// one needs `places.sqlite` beside a `profiles.ini`.
    /// ponytail: three levels deep, about 2,000 folders on a busy Mac (off the main actor). A browser nesting its user data deeper needs a named entry above.
    static func otherBrowsers(in appSupport: URL, known: Set<String>) -> [BrowserProfile] {
        let fm = FileManager.default
        guard let walk = fm.enumerator(at: appSupport, includingPropertiesForKeys: [.isDirectoryKey],
                                       options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var out: [BrowserProfile] = []
        var seen = known
        for case let url as URL in walk {
            if walk.level >= 3 { walk.skipDescendants() }
            let file = url.lastPathComponent
            guard file == "Local State" || file == "profiles.ini" else { continue }
            let root = url.deletingLastPathComponent()
            let relative = root.standardizedFileURL.path.dropFirst(appSupport.standardizedFileURL.path.count + 1)
            // Vane's own data, and CEF hosts that embed a page rather than being a browser.
            let rootPath = root.standardizedFileURL.path
            guard !relative.isEmpty, !relative.hasPrefix("Vane"), !relative.hasPrefix("CEF"),
                  !known.contains(where: { rootPath == $0 || rootPath.hasPrefix($0 + "/") }),
                  seen.insert(rootPath).inserted else { continue }
            var name = displayName(String(relative))
            // Cookie import reads the Keychain secret of the browser by this name; a folder
            // only shaped like one must not pass for it.
            if ChromiumCookies.identity(browser: name) != nil { name += " (\(relative))" }
            if file == "Local State" {
                out += chromiumProfiles(browser: name, root: root).filter {
                    fm.fileExists(atPath: $0.path.appendingPathComponent("History").path)
                        && fm.fileExists(atPath: $0.path.appendingPathComponent("Sessions").path)
                }
            } else {
                out += geckoProfiles(browser: name, ini: url, known: known)
            }
        }
        return out
    }

    /// `profiles.ini`'s `Path=` entries, relative to it unless `IsRelative=0`.
    static func geckoProfiles(browser: String, ini: URL, known: Set<String> = []) -> [BrowserProfile] {
        guard let text = try? String(contentsOf: ini, encoding: .utf8) else { return [] }
        let base = ini.deletingLastPathComponent()
        var out: [BrowserProfile] = []
        let names = geckoNames(ini)
        var relative = true, path: String?
        func flush() {
            defer { relative = true; path = nil }
            guard let path, !path.isEmpty else { return }
            let dir = relative ? base.appendingPathComponent(path) : URL(fileURLWithPath: path)
            let dirPath = dir.standardizedFileURL.path
            guard !known.contains(where: { dirPath.hasPrefix($0 + "/") }),
                  FileManager.default.fileExists(atPath: dir.appendingPathComponent("places.sqlite").path) else { return }
            out.append(BrowserProfile(browser: browser, profile: dir.lastPathComponent, path: dir,
                                      hasHistory: true, hasBookmarks: true, name: names[dirPath]))
        }
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("[") { flush() }
            else if line.hasPrefix("Path=") { path = String(line.dropFirst(5)) }
            else if line.hasPrefix("IsRelative=") { relative = line.hasSuffix("1") }
        }
        flush()
        return out
    }

    /// "com.example.atlas/User Data" → "Atlas"; "Google/Chrome Beta" → "Chrome Beta";
    /// "BraveSoftware/Brave-Browser-Nightly" → "Brave Browser Nightly".
    static func displayName(_ relative: String) -> String {
        var parts = relative.split(separator: "/").map(String.init)
        let generic: Set<String> = ["user data", "chromium", "cef", "browser", "browser-data", "profiles"]
        while parts.count > 1, let last = parts.last, generic.contains(last.lowercased()) { parts.removeLast() }
        var word = parts.last ?? relative
        let reverseDNS = ["com.", "net.", "org.", "io.", "app.", "dev.", "co.", "ai.", "me.", "in.", "it."]
            .contains { word.lowercased().hasPrefix($0) }
        if reverseDNS { word = word.split(separator: ".").last.map(String.init) ?? word }
        word = word.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
        return word.prefix(1).uppercased() + word.dropFirst()
    }

    nonisolated static func accessDenied(_ error: any Error) -> Bool {
        if let failure = error as? Failure { return failure.kind == .accessDenied }
        let e = error as NSError
        if e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoPermissionError { return true }
        if e.domain == NSPOSIXErrorDomain && [Int(EPERM), Int(EACCES)].contains(e.code) { return true }
        return (e.userInfo[NSUnderlyingErrorKey] as? NSError).map { accessDenied($0) } ?? false
    }

    static func chromiumProfiles(browser: String, root: URL) -> [BrowserProfile] {
        let kids = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        // Opera has a profile directly at its vendor root. Its Network/Cookies file
        // must not turn Network into a fictitious profile and hide root History.
        if let bare = chromiumProfile(browser, root, "Default") { return [bare] }
        let names = chromiumNames(root.appendingPathComponent("Local State"))
        return kids.filter { $0.lastPathComponent != "Network" }
            .compactMap { dir -> BrowserProfile? in
                var p = chromiumProfile(browser, dir, dir.lastPathComponent)
                p?.name = names[dir.lastPathComponent]
                return p
            }
            .sorted { $0.profile < $1.profile } // isFirstChromiumProfile relies on this order
    }

    /// `Local State` → `profile.info_cache.<folder>.name` (or `gaia_name`) per profile folder.
    static func chromiumNames(_ localState: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: localState),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = (json["profile"] as? [String: Any])?["info_cache"] as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (dir, info) in cache {
            guard let info = info as? [String: Any] else { continue }
            let fields: [Any?] = [info["name"], info["gaia_name"]]
            let name = fields.lazy.compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
            if let name { out[dir] = name }
        }
        return out
    }

    /// Bookmarks kept in the Google Account by someone signed in without sync, beside the local ones.
    private static let accountBookmarks = "AccountBookmarks"

    private static func chromiumProfile(_ browser: String, _ dir: URL, _ profile: String) -> BrowserProfile? {
        let fm = FileManager.default
        let h = fm.fileExists(atPath: dir.appendingPathComponent("History").path)
        let b = ["Bookmarks", accountBookmarks].contains { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }
        guard h || b || ChromiumCookies.file(at: dir) != nil else { return nil }
        return BrowserProfile(browser: browser, profile: profile, path: dir,
                              hasHistory: h, hasBookmarks: b)
    }

    // MARK: Import

    /// `profileID` is the Vane profile the rows land in. It defaults to the active one,
    /// which is what every existing caller means and what this used to do unconditionally
    /// through `Store.shared`. Import from Arc is the first caller that brings several
    /// browser profiles across at once, and each has to reach its own `Store` — Arc's work
    /// profile's history in Vane's work profile, not all of it in whichever profile happened
    /// to be on screen.
    struct Source: Sendable {
        let visits: [(url: URL, title: String, at: Date)]
        let bookmarks: [BookmarkImportItem]
        /// Why one of the two is missing: History could not be read, but the bookmarks could.
        var issue: (any Error)?
    }

    /// `error` for an alert, with what to do about a file its browser holds on to.
    static func advice(_ error: any Error, browser: String) -> String {
        (error as? Failure)?.kind == .busy ? "Quit \(browser) and import again. " + error.localizedDescription : error.localizedDescription
    }

    static func readSource(from p: BrowserProfile) throws -> Source {
        var visits: [(url: String, title: String, at: Date)] = []
        var marks: [NativeBookmark] = []
        var issue: (any Error)?, anyRead = false
        /// History or the bookmarks: either alone is worth importing.
        func part(_ read: () throws -> Void) throws {
            do { try read(); anyRead = true }
            catch is CancellationError { throw CancellationError() }
            catch { issue = issue ?? error }
        }

        switch family(of: p) {
        case .indie(let indie):
            let library = try indie.read(p.path)
            return Source(visits: library.history, bookmarks: library.bookmarks)
        case .orion:
            if p.hasHistory { try part {
                let file = p.path.appendingPathComponent("history")
                try query(file, """
                    SELECT i.URL, i.TITLE, strftime('%s', v.VISIT_TIME) FROM history_items i
                    JOIN visits v ON v.HISTORY_ITEM_ID = i.ID
                    WHERE strftime('%s', v.VISIT_TIME) IS NOT NULL ORDER BY v.VISIT_TIME DESC
                    """) { visits.append((text($0, 0), text($0, 1), Date(timeIntervalSince1970: sqlite3_column_double($0, 2)))) }
            } }
            if p.hasBookmarks { try part { marks = try orionBookmarks(p.path.appendingPathComponent("favourites.plist")) } }
        case .safari:
            if p.hasBookmarks { try part { marks = try safariBookmarksFile(p.path.appendingPathComponent("Bookmarks.plist")) } }
            if p.hasHistory { try part { visits = try safariHistory(p.path.appendingPathComponent("History.db")) } }

        case .firefox:
            let places = p.path.appendingPathComponent("places.sqlite")
            if p.hasHistory { try part {
                try snapshot(places, copying: true) { db in
                    let hasVisits = try hasTable("moz_historyvisits", in: db, file: places)
                    // Redirect hops and embedded frames, which Firefox never shows either.
                    let shown = try hasColumn("hidden", of: "moz_places", in: db, file: places) ? "hidden = 0" : "1"
                    let sql = hasVisits ? """
                        SELECT p.url, p.title, v.visit_date FROM moz_historyvisits v
                        JOIN moz_places p ON p.id = v.place_id WHERE \(shown) ORDER BY v.visit_date DESC
                        """ : """
                        SELECT url, title, last_visit_date FROM moz_places
                        WHERE last_visit_date IS NOT NULL AND visit_count > 0 AND \(shown) ORDER BY last_visit_date DESC
                        """
                    try query(db: db, file: places, sql: sql) {
                        visits.append((text($0, 0), text($0, 1), firefoxTime(sqlite3_column_int64($0, 2))))
                    }
                }
            } }
            if p.hasBookmarks { try part { marks = try firefoxBookmarks(places) } }

        case .chromium:
            if p.hasHistory { try part {
                let file = p.path.appendingPathComponent("History")
                try snapshot(file, copying: true) { db in
                    let hasVisits = try hasTable("visits", in: db, file: file)
                    // As above: Chrome's History leaves these out.
                    var shown = try hasColumn("hidden", of: "urls", in: db, file: file) ? "hidden = 0" : "1"
                    // Redirect hops are not hidden there. They lack CHAIN_END, and have the same time
                    // and title as the page they led to. 3 and 4 are frames, 10 a search engine's site.
                    if hasVisits, try hasColumn("transition", of: "visits", in: db, file: file) {
                        shown += " AND v.transition & 0x20000000 AND v.transition & 0xFF NOT IN (3, 4, 10)"
                    }
                    let sql = hasVisits ? """
                        SELECT u.url, u.title, v.visit_time FROM visits v
                        JOIN urls u ON u.id = v.url WHERE v.visit_time > 0 AND \(shown) ORDER BY v.visit_time DESC
                        """ : """
                        SELECT url, title, last_visit_time FROM urls
                        WHERE last_visit_time > 0 AND \(shown) ORDER BY last_visit_time DESC
                        """
                    try query(db: db, file: file, sql: sql) {
                        visits.append((text($0, 0), text($0, 1), chromiumTime(sqlite3_column_int64($0, 2))))
                    }
                }
            } }
            if p.hasBookmarks { try part {
                let files = ["Bookmarks", accountBookmarks].map(p.path.appendingPathComponent)
                    .filter { FileManager.default.fileExists(atPath: $0.path) }
                // Neither there: read the first anyway, for its error.
                for file in files.isEmpty ? [p.path.appendingPathComponent("Bookmarks")] : files {
                    marks += try checkedChromiumBookmarks(read(file))
                }
            } }
        }
        if let issue, !anyRead { throw issue }

        // Arc replacements on Chromium keep some of their own too (Crest's per-Space history,
        // Magnetite's per-Space bookmarks) beside the Chromium profile.
        // Only into the browser's first profile, so a browser with one Chromium profile per
        // Space (Crest) doesn't copy the whole library into every destination.
        // ponytail: best effort. A busy or half-written library must not block the Chromium
        // history beside it; its Spaces' own read reports errors through the tabs import.
        var extra = IndieImport.Library()
        if let indie = indie(p), ["Crest", "Magnetite"].contains(indie.name),
           let folder = libraryFolder(indie, for: p.path), isFirstChromiumProfile(p),
           FileManager.default.fileExists(atPath: folder.appendingPathComponent(indie.marker).path) {
            extra = (try? indie.read(folder)) ?? IndieImport.Library()
        }
        let history = visits.compactMap { visit -> (url: URL, title: String, at: Date)? in
            guard let url = URL(page: visit.url), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host?.isEmpty == false else { return nil }
            return (url, visit.title, visit.at)
        }
        let bookmarks = marks.compactMap { mark -> BookmarkImportItem? in
            guard let url = URL(page: mark.url), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host?.isEmpty == false else { return nil }
            return BookmarkImportItem(url: url, title: mark.title, folder: mark.folder, at: mark.at)
        }
        return Source(visits: history + extra.history, bookmarks: bookmarks + extra.bookmarks, issue: issue)
    }

    @MainActor static func importAll(from p: BrowserProfile,
                                     profileID: UUID = ProfileManager.activeProfileID) throws
        -> (history: Int, bookmarks: Int) {
        let source = try readSource(from: p)
        if let issue = source.issue { throw issue }
        let store = Store.store(for: profileID)
        guard let result = store.importBrowserData(visits: source.visits, bookmarks: source.bookmarks) else {
            throw Failure("Could not save imported history and bookmarks. " + (store.lastHistoryError ?? "Try again."))
        }
        return (result.history, result.bookmarks.imported)
    }

    @MainActor static func importAllAsync(from p: BrowserProfile, profileID: UUID,
                                           admission: ImportOperations.Admission? = nil) async throws
        -> (history: Int, bookmarks: Int, issue: (any Error)?) {
        try await ImportOperations.run(admission) { accepted in
            let destination = Store.store(for: profileID)
            let source = try await ImportWork.run { try readSource(from: p) }
            try Task.checkCancellation()
            let result = try await destination.importBrowserDataAsync(visits: source.visits, bookmarks: source.bookmarks, admission: accepted)
            return (result.history, result.bookmarks.imported, source.issue)
        }
    }

    @MainActor static func importSnapshot(_ source: Source, profileID: UUID,
        validateDestination: @escaping @MainActor () -> Bool) async throws -> (history: Int, bookmarks: Int) {
        try await ImportOperations.run { admission in
            guard validateDestination() else { throw CancellationError() }
            let result = try await Store.store(for: profileID).importBrowserDataAsync(
                visits: source.visits, bookmarks: source.bookmarks, admission: admission)
            return (result.history, result.bookmarks.imported)
        }
    }

    struct ReviewedResult {
        var history = 0
        var bookmarks = 0
        var libraryIssue: String?
        var sessions: ChromiumCookies.Report?
        var sessionsIssue: String?
        /// Zen only: Spaces, pinned tabs, folders and Essentials.
        var layout: ArcImport.Counts?
        var layoutIssue: String?
    }

    /// One lifecycle admission covers the source worker, atomic library transaction and
    /// optional cookie publication. Cookies are a separately reported best-effort category.
    @MainActor static func importReviewed(from source: BrowserProfile, profileID: UUID, includeSessions: Bool = false,
        includeTabs: Bool = false, includeLibrary: Bool = true,
        validateDestination: @escaping @MainActor () -> Bool,
        readKey: @escaping @Sendable (ChromiumCookies.Identity) -> Data? = { ChromiumCookies.key(identity: $0) },
        cookieAccess: (@MainActor () -> ChromiumCookies.Access)? = nil) async throws -> ReviewedResult {
        try await ImportOperations.run { admission in
            guard profileID != Profile.incognito.id, validateDestination() else { throw CancellationError() }
            let destination = Store.store(for: profileID)
            var result = ReviewedResult()
            if includeLibrary {
                let data = try await ImportWork.run { try readSource(from: source) }
                try Task.checkCancellation()
                guard validateDestination() else { throw CancellationError() }
                let committed = try await destination.importBrowserDataAsync(visits: data.visits, bookmarks: data.bookmarks, admission: admission)
                result.history = committed.history
                result.bookmarks = committed.bookmarks.imported
                result.libraryIssue = data.issue.map { advice($0, browser: source.browser) }
            }
            if includeTabs, let readTabs = tabReader(for: source) {
                var sidebar: ArcSidebar?
                do { sidebar = try await ImportWork.run(readTabs) } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    result.layoutIssue = "\(source.browser)'s tabs could not be read. " + error.localizedDescription
                }
                if let sidebar {
                    var counts = ArcImport.Counts()
                    defer { result.layout = counts }
                    do {
                        try await ArcImport.write(sidebar: sidebar, into: profileID, validate: validateDestination, counts: &counts)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        result.layoutIssue = "Some of \(source.browser)'s tabs could not be saved. Spaces already written were kept; the last one may be missing its page titles. "
                            + error.localizedDescription
                    }
                }
            }
            guard includeSessions else { return result }
            if family(of: source).isFirefox {
                await importFirefoxSessions(from: source, into: profileID, destination: destination,
                    admission: admission, validateDestination: validateDestination, cookieAccess: cookieAccess, result: &result)
                return result
            }
            guard let identity = ChromiumCookies.identity(browser: source.browser) else {
                result.sessionsIssue = "Session import is not supported for this source browser."
                return result
            }
            var rowCount = 0
            do {
                let read = try await ImportWork.run {
                    let snapshot = try ChromiumCookies.read(at: source.path)
                    let needsKey = snapshot.rows.contains {
                        ChromiumCookies.cookie($0, value: "") != nil && $0.value.starts(with: SafeStorage.prefix)
                    }
                    return (snapshot, needsKey)
                }
                let snapshot = read.0
                rowCount = snapshot.rows.count
                guard !Task.isCancelled, validateDestination(), !destination.isRetired else {
                    result.sessions = .init(skipped: rowCount, stopped: true); return result
                }
                // No Keychain prompt for plaintext-only or unsupported encrypted rows.
                let needsKey = read.1
                let key = needsKey ? try await ImportWork.run { readKey(identity) } : nil
                guard !Task.isCancelled, validateDestination(), !destination.isRetired else {
                    result.sessions = .init(skipped: rowCount, stopped: true); return result
                }
                let opened = try await ImportWork.run { ChromiumCookies.open(snapshot, key: key) }
                guard !Task.isCancelled, validateDestination(), !destination.isRetired else {
                    result.sessions = .init(skipped: rowCount, stopped: true); return result
                }
                guard !opened.cookies.isEmpty else {
                    result.sessions = .init(skipped: opened.skipped, failed: opened.failed,
                        unsupportedEncryption: opened.unsupportedEncryption)
                    if needsKey && key == nil { result.sessionsIssue = "The source browser's Safe Storage key was unavailable. Encrypted cookies could not be decrypted." }
                    return result
                }
                let access = cookieAccess?() ?? ChromiumCookies.Access(store: ProfileManager.dataStore(for: profileID).httpCookieStore)
                var report = await ChromiumCookies.publish(opened.cookies, validate: {
                    validateDestination() && !destination.isRetired && ImportOperations.isActive(admission)
                }, fetch: access.fetch, set: access.set, remove: access.remove)
                report.skipped += opened.skipped
                report.failed += opened.failed
                report.unsupportedEncryption = opened.unsupportedEncryption
                result.sessions = report
                if needsKey && key == nil {
                    result.sessionsIssue = "The source browser's Safe Storage key was unavailable. Encrypted cookies could not be decrypted."
                }
            } catch is CancellationError {
                result.sessions = .init(skipped: rowCount, stopped: true)
            } catch {
                result.sessionsIssue = "Cookies were not imported. " + advice(error, browser: source.browser)
            }
            return result
        }
    }

    /// Firefox-family cookies are plaintext: no key, so one read, then the shared publisher.
    @MainActor private static func importFirefoxSessions(from source: BrowserProfile, into profileID: UUID,
        destination: Store, admission: ImportOperations.Admission, validateDestination: @escaping @MainActor () -> Bool,
        cookieAccess: (@MainActor () -> ChromiumCookies.Access)?, result: inout ReviewedResult) async {
        do {
            let opened = try await ImportWork.run { try FirefoxCookies.open(at: source.path) }
            guard !Task.isCancelled, validateDestination(), !destination.isRetired else {
                result.sessions = .init(skipped: opened.cookies.count + opened.skipped, stopped: true); return
            }
            let access = cookieAccess?() ?? ChromiumCookies.Access(store: ProfileManager.dataStore(for: profileID).httpCookieStore)
            var report = await ChromiumCookies.publish(opened.cookies, validate: {
                validateDestination() && !destination.isRetired && ImportOperations.isActive(admission)
            }, fetch: access.fetch, set: access.set, remove: access.remove)
            report.skipped += opened.skipped
            result.sessions = report
        } catch is CancellationError {
            result.sessions = .init(stopped: true)
        } catch {
            result.sessionsIssue = "Cookies were not imported. " + advice(error, browser: source.browser)
        }
    }

    /// Where a browser keeps its open and pinned tabs, when Vane can read it. Arc has its own
    /// importer for this; Safari's tabs sit behind Full Disk Access in a format not read yet.
    static func tabReader(for p: BrowserProfile) -> (@Sendable () throws -> ArcSidebar?)? {
        let path = p.path
        // Firefox folders are `<salt>.<name>`; its own default profile keeps the plain name.
        let firefoxName = p.profile.split(separator: ".", maxSplits: 1).last.map(String.init) ?? p.profile
        let name = family(of: p).isFirefox
            ? (["default-release", "default", "Default (release)"].contains(firefoxName) ? p.browser : "\(p.browser) (\(p.name ?? firefoxName))")
            : (p.profile == "Default" ? p.browser : "\(p.browser) (\(p.label))")
        // An Arc replacement's Spaces live in its own files, not in Chromium's session.
        // Falls through to the Chromium session when the library isn't there.
        if let indie = indie(p), let folder = p.profile == "Library" ? path : libraryFolder(indie, for: path),
           FileManager.default.fileExists(atPath: folder.appendingPathComponent(indie.marker).path) {
            return { try indie.read(folder).sidebar }
        }
        switch family(of: p) {
        case .firefox: return { try ZenImport.read(path, name: name) }
        case .chromium where p.browser != "Arc": return { try ChromiumSessions.read(path, name: name) }
        default: return nil
        }
    }

    /// A folder the user picked in the panel. Its family is sniffed from what is inside it,
    /// since the path tells us nothing reliable.
    @MainActor private static func pickProfileFolder() -> BrowserProfile? {
        let panel = NSOpenPanel()
        panel.title = "Choose a browser profile folder"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let folder = panel.url else { return nil }

        let fm = FileManager.default
        let history = fm.fileExists(atPath: folder.appendingPathComponent("History").path)
        let places = fm.fileExists(atPath: folder.appendingPathComponent("places.sqlite").path)
        let marks = fm.fileExists(atPath: folder.appendingPathComponent("Bookmarks").path)
        let cookies = ChromiumCookies.file(at: folder) != nil
        guard history || places || marks || cookies else {
            let a = StyledAlert()
            a.symbol = "folder.badge.questionmark"
            a.messageText = "That folder doesn't look like a browser profile."
            a.informativeText = "Vane looked for a History, Bookmarks or places.sqlite file "
                + "or Cookies file in \(folder.lastPathComponent) and found none."
            a.runModal()
            return nil
        }
        let zen = ["zen-sessions.jsonlz4", "zen-themes.json", "zen-keyboard-shortcuts.json"]
            .contains { fm.fileExists(atPath: folder.appendingPathComponent($0).path) }
        var browser = places ? (zen ? "Zen" : "Firefox") : "Unidentified Chromium"
        if !places && cookies {
            // A powerbox-selected folder says nothing about its vendor. The user must
            // explicitly choose the matching identity before any foreign Keychain read.
            let picked = StyledAlertPicker.Selection()
            let identity = StyledAlert()
            identity.symbol = "questionmark.folder"
            identity.messageText = "Which browser wrote this profile?"
            identity.informativeText = "Choose the source browser to make optional session import available. "
                + "Vane will use only that browser's Safe Storage identity."
            identity.accessory = AnyView(StyledAlertPicker(
                rows: [.init(title: "History and bookmarks only")]
                    + ChromiumCookies.browsers.map { .init(title: $0) },
                selection: picked))
            identity.addButton(withTitle: "Use Profile")
            identity.addButton(withTitle: "Cancel")
            guard identity.runModal() == .alertFirstButtonReturn else { return nil }
            if picked.index > 0 { browser = ChromiumCookies.browsers[picked.index - 1] }
        }
        let parent = folder.deletingLastPathComponent()
        let name = places
            ? geckoNames(parent.deletingLastPathComponent().appendingPathComponent("profiles.ini"))[folder.standardizedFileURL.path]
            : chromiumNames(parent.appendingPathComponent("Local State"))[folder.lastPathComponent]
        return BrowserProfile(browser: browser, profile: folder.lastPathComponent, path: folder,
                              hasHistory: history || places, hasBookmarks: marks || places, name: name)
    }

    private enum Family {
        case chromium, firefox, safari, orion, indie(IndieImport.Browser)
        var isFirefox: Bool { if case .firefox = self { true } else { false } }
    }

    /// The indie library folder a Chromium profile sits inside (`Crest/Chromium/Crest-1` →
    /// `Crest`), found from the profile itself so a test home never reads the real one.
    static func libraryFolder(_ indie: IndieImport.Browser, for profile: URL) -> URL? {
        var url = profile
        for _ in 0..<4 {
            if url.lastPathComponent == indie.folder { return url }
            url.deleteLastPathComponent()
        }
        return nil
    }

    /// The first profile `chromiumProfiles` lists for this browser (a bare root is its only one).
    static func isFirstChromiumProfile(_ p: BrowserProfile) -> Bool {
        FileManager.default.fileExists(atPath: p.path.appendingPathComponent("Local State").path)
            || chromiumProfiles(browser: p.browser, root: p.path.deletingLastPathComponent()).first?.path == p.path
    }

    /// An Arc replacement's own reader, for a profile that is its library folder.
    private static func indie(_ p: BrowserProfile) -> IndieImport.Browser? {
        IndieImport.browsers.first { $0.name == p.browser }
    }

    private static func family(of p: BrowserProfile) -> Family {
        if let indie = indie(p), p.profile == "Library" { return .indie(indie) }
        if p.browser == "Safari" { return .safari }
        if p.browser == "Orion" { return .orion }
        if FileManager.default.fileExists(atPath: p.path.appendingPathComponent("places.sqlite").path) {
            return .firefox
        }
        return .chromium
    }

    private static func hasTable(_ name: String, in db: OpaquePointer, file: URL) throws -> Bool {
        var found = false
        // Names here are fixed schema constants, never user input.
        try query(db: db, file: file, sql: "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '\(name)'") { _ in found = true }
        return found
    }

    private static func hasColumn(_ name: String, of table: String, in db: OpaquePointer, file: URL) throws -> Bool {
        var found = false
        try query(db: db, file: file, sql: "SELECT 1 FROM pragma_table_info('\(table)') WHERE name = '\(name)'") { _ in found = true }
        return found
    }

    // MARK: Timestamps

    /// Chromium counts microseconds from 1601-01-01 UTC — the Windows FILETIME epoch, which
    /// is 11644473600 seconds before the Unix one.
    ///
    /// Shared with `ArcImport.chromeTime`; the parser itself has no UI isolation.
    /// the sake of its panels and its alerts, and one line of arithmetic has no business
    /// being the reason a second copy of the epoch constant exists.
    nonisolated static func chromiumTime(_ micro: Int64) -> Date {
        // Modern Chromium microseconds exceed Double's exact integer range. Shift the
        // whole seconds before conversion so adjacent visits retain their precision.
        let seconds = micro / 1_000_000 - 11_644_473_600
        let fraction = Double(micro % 1_000_000) / 1_000_000
        return Date(timeIntervalSince1970: Double(seconds) + fraction)
    }

    /// Firefox counts microseconds from the Unix epoch.
    static func firefoxTime(_ micro: Int64) -> Date {
        Date(timeIntervalSince1970: Double(micro) / 1_000_000)
    }

    /// Safari counts *seconds* from 2001-01-01 UTC — the Core Data reference date.
    static func safariTime(_ seconds: Double) -> Date {
        Date(timeIntervalSinceReferenceDate: seconds)
    }

    // MARK: Bookmark parsing

    private struct NativeBookmark {
        var url: String
        var title: String
        var folder: String?
        var at: Date?
    }

    private static func folderPath(_ parts: [String]) -> String? {
        parts.isEmpty ? nil : parts.joined(separator: " / ")
    }

    private static func bookmarkDate(_ date: Date) -> Date? {
        let epoch = date.timeIntervalSince1970
        return epoch.isFinite && epoch >= -62_135_596_800 && epoch < 253_402_300_800 ? date : nil
    }

    private static func firefoxBookmarks(_ file: URL) throws -> [NativeBookmark] {
        try snapshot(file, copying: true) { db in
            var columns = Set<String>()
            try query(db: db, file: file, sql: "PRAGMA table_info(moz_bookmarks)") { columns.insert(text($0, 1)) }
            let dateColumn = columns.contains("dateAdded") ? "b.dateAdded" : "NULL"
            guard columns.isSuperset(of: ["id", "parent", "position"]) else {
                var out: [NativeBookmark] = []
                try query(db: db, file: file, sql: """
                    SELECT p.url, b.title, \(dateColumn) FROM moz_bookmarks b
                    JOIN moz_places p ON p.id = b.fk WHERE b.type = 1
                    """) { row in
                    let micro = sqlite3_column_int64(row, 2)
                    out.append(NativeBookmark(url: text(row, 0), title: text(row, 1), folder: nil,
                                              at: micro > 0 ? bookmarkDate(firefoxTime(micro)) : nil))
                }
                return out
            }
            struct Node {
                var id: Int64, parent: Int64, type: Int
                var title: String, url: String, guid: String
                var at: Date?
            }
            var nodes: [Int64: Node] = [:], ordered: [Int64] = []
            let guidColumn = columns.contains("guid") ? "b.guid" : "''"
            try query(db: db, file: file, sql: """
                SELECT b.id, b.parent, b.type, b.title, p.url, \(dateColumn), \(guidColumn)
                FROM moz_bookmarks b LEFT JOIN moz_places p ON p.id = b.fk ORDER BY b.position, b.id
                """) { row in
                let id = sqlite3_column_int64(row, 0), micro = sqlite3_column_int64(row, 5)
                nodes[id] = Node(id: id, parent: sqlite3_column_int64(row, 1), type: Int(sqlite3_column_int(row, 2)),
                    title: text(row, 3), url: text(row, 4), guid: text(row, 6),
                    at: micro > 0 ? bookmarkDate(firefoxTime(micro)) : nil)
                ordered.append(id)
            }
            let containers: Set<String> = ["root________", "menu________", "toolbar_____", "unfiled_____", "mobile______"]
            var marks: [Int64: NativeBookmark] = [:]
            // Tags are stored as untitled copies of real bookmarks under `tags________`;
            // they are labels, not places, so nothing below that root is imported.
            ordered: for id in ordered {
                guard let node = nodes[id], node.type == 1 else { continue }
                var parent = node.parent, seen: Set<Int64> = [id], path: [String] = []
                while parent != 0 {
                    guard seen.insert(parent).inserted, seen.count <= 256,
                          let folder = nodes[parent], folder.type == 2 else {
                        throw Failure("The Firefox bookmark folder tree is damaged.")
                    }
                    if folder.guid == "tags________" { continue ordered }
                    let name = folder.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if folder.parent != 0 && !containers.contains(folder.guid) && !name.isEmpty { path.append(name) }
                    parent = folder.parent
                }
                marks[id] = NativeBookmark(url: node.url, title: node.title, folder: folderPath(path.reversed()), at: node.at)
            }
            // Positions belong to siblings, not to the whole database. Preserve
            // depth-first source order so the existing first-URL-wins policy keeps
            // the first bookmark's title, folder and date across different folders.
            let children = Dictionary(grouping: ordered) { nodes[$0]!.parent }
            var out: [NativeBookmark] = []
            func walk(_ id: Int64, depth: Int) throws {
                guard depth <= 256 else { throw Failure("The Firefox bookmark folder tree is too deeply nested.") }
                if let mark = marks[id] { out.append(mark) }
                if nodes[id]?.type == 2 {
                    for child in children[id] ?? [] { try walk(child, depth: depth + 1) }
                }
            }
            for root in children[0] ?? [] { try walk(root, depth: 0) }
            return out
        }
    }

    /// Chromium's Bookmarks file: a tree under `roots`, where only `type == "url"` nodes are
    /// real bookmarks. Folders carry the same shape, so keying off the presence of a `url`
    /// field instead of the type would import folders too.
    static func chromiumBookmarks(_ data: Data) -> [(url: String, title: String)] {
        (try? checkedChromiumBookmarks(data).map { ($0.url, $0.title) }) ?? []
    }

    private static func checkedChromiumBookmarks(_ data: Data) throws -> [NativeBookmark] {
        guard let top = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let roots = top["roots"] as? [String: Any] else {
            throw Failure("The Bookmarks file has no supported bookmark roots.")
        }
        var out: [NativeBookmark] = []
        func walk(_ node: Any, path: [String], depth: Int) throws {
            guard depth <= 256 else { throw Failure("The bookmark folder tree is too deeply nested.") }
            guard let n = node as? [String: Any], let type = n["type"] as? String else {
                throw Failure("The Bookmarks file contains a malformed node.")
            }
            switch type {
            case "url":
                guard let url = n["url"] as? String else { throw Failure("A bookmark is missing its URL.") }
                if let name = n["name"], !(name is String) { throw Failure("A bookmark has a malformed title.") }
                let micro = (n["date_added"] as? String).flatMap(Int64.init)
                out.append(NativeBookmark(url: url, title: n["name"] as? String ?? "",
                    folder: folderPath(path), at: micro.flatMap { $0 > 0 ? bookmarkDate(chromiumTime($0)) : nil }))
            case "folder":
                if let name = n["name"], !(name is String) { throw Failure("A bookmark folder has a malformed title.") }
            case "separator": return
            default: throw Failure("The Bookmarks file contains an unsupported node type.")
            }
            if let children = n["children"] {
                guard let children = children as? [Any] else { throw Failure("A bookmark folder has malformed children.") }
                let name = (n["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let next = depth > 0 && type == "folder" && !name.isEmpty ? path + [name] : path
                for child in children { try walk(child, path: next, depth: depth + 1) }
            }
        }
        for key in ["bookmark_bar", "other", "synced"] {
            if let node = roots[key] { try walk(node, path: [], depth: 0) }
        }
        return out
    }

    /// Safari proxies are unsupported, while damaged leaves/list structures fail closed.
    static func safariBookmarks(_ node: Any?) -> [(url: String, title: String)] {
        (try? checkedSafariBookmarks(node).map { ($0.url, $0.title) }) ?? []
    }

    private static func checkedSafariBookmarks(_ node: Any?, path: [String] = [], depth: Int = 0) throws -> [NativeBookmark] {
        guard depth <= 256 else { throw Failure("The bookmark folder tree is too deeply nested.") }
        guard let n = node as? [String: Any], let type = n["WebBookmarkType"] as? String else {
            throw Failure("The bookmarks plist contains a malformed node.")
        }
        switch type {
        case "WebBookmarkTypeLeaf":
            guard let url = n["URLString"] as? String else { throw Failure("A bookmark is missing its URL.") }
            var title = ""
            if let raw = n["URIDictionary"] {
                guard let dictionary = raw as? [String: Any] else { throw Failure("A bookmark has malformed title metadata.") }
                if let rawTitle = dictionary["title"] {
                    guard let text = rawTitle as? String else { throw Failure("A bookmark has a malformed title.") }
                    title = text
                }
            }
            return [NativeBookmark(url: url, title: title, folder: folderPath(path), at: nil)]
        case "WebBookmarkTypeProxy": return []
        case "WebBookmarkTypeList":
            guard let raw = n["Children"] else { return [] }
            guard let children = raw as? [Any] else { throw Failure("A bookmark folder has malformed children.") }
            if let title = n["Title"], !(title is String) { throw Failure("A bookmark folder has a malformed title.") }
            let title = (n["Title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // Safari's top-level lists are its bar, menu and Reading List, named by id: the
            // bar and menu are roots like Chrome's and Firefox's, the Reading List a folder.
            let name = depth != 1 ? title : ["BookmarksBar": "", "BookmarksMenu": "",
                                             "com.apple.ReadingList": "Reading List"][title] ?? title
            let next = depth > 0 && !name.isEmpty ? path + [name] : path
            return try children.flatMap { try checkedSafariBookmarks($0, path: next, depth: depth + 1) }
        default: throw Failure("The bookmarks plist contains an unsupported node type.")
        }
    }

    private static func safariBookmarksFile(_ file: URL) throws -> [NativeBookmark] {
        try checkedSafariBookmarks(PropertyListSerialization.propertyList(from: try read(file), format: nil))
    }

    private static func orionBookmarks(_ file: URL) throws -> [NativeBookmark] {
        guard let nodes = try PropertyListSerialization.propertyList(from: read(file), format: nil) as? [String: [String: Any]]
        else { throw Failure("Orion bookmarks are not a readable library.") }
        for node in nodes.values where node["parentId"] != nil && !(node["parentId"] is String) {
            throw Failure("An Orion bookmark has malformed folder metadata.")
        }
        let children = Dictionary(grouping: nodes.keys.filter { nodes[$0]?["parentId"] is String }) {
            nodes[$0]!["parentId"] as! String
        }
        func ordered(_ ids: [String]) -> [String] {
            ids.sorted {
                let a = (nodes[$0]?["index"] as? NSNumber)?.intValue ?? 0
                let b = (nodes[$1]?["index"] as? NSNumber)?.intValue ?? 0
                return a == b ? $0 < $1 : a < b
            }
        }
        var seen: Set<String> = []
        func walk(_ id: String, path: [String], depth: Int) throws -> [NativeBookmark] {
            guard depth <= 256, seen.insert(id).inserted, let node = nodes[id] else {
                throw Failure("The Orion bookmark folder tree is damaged.")
            }
            var out: [NativeBookmark] = []
            if let raw = node["url"] {
                guard let url = raw as? String, let title = node["title"] as? String else {
                    throw Failure("An Orion bookmark has malformed metadata.")
                }
                out.append(NativeBookmark(url: url, title: title, folder: folderPath(path), at: nil))
            }
            let title = node["title"] as? String ?? ""
            let next = depth > 0 && node["url"] == nil && !title.isEmpty ? path + [title] : path
            for child in ordered(children[id] ?? []) { out += try walk(child, path: next, depth: depth + 1) }
            return out
        }
        var out: [NativeBookmark] = []
        for root in ordered(nodes.keys.filter { nodes[$0]?["parentId"] == nil }) {
            out += try walk(root, path: [], depth: 0)
        }
        guard seen.count == nodes.count else { throw Failure("The Orion bookmark folder tree is damaged.") }
        return out
    }

    /// Safari stores a title on each visit, so retain each visit and its own title.
    private static func safariHistory(_ file: URL) throws -> [(url: String, title: String, at: Date)] {
        var out: [(url: String, title: String, at: Date)] = []
        try snapshot(file, copying: true) { db in
            // A visit that redirected on (t.co, tracking hops) names its destination; Safari's
            // History leaves it out, as Chrome and Firefox do with their `hidden` rows above.
            let shown = try hasColumn("redirect_destination", of: "history_visits", in: db, file: file)
                ? "v.redirect_destination IS NULL" : "1"
            try query(db: db, file: file, sql: """
                SELECT i.url, v.title, v.visit_time FROM history_items i
                JOIN history_visits v ON v.history_item = i.id WHERE \(shown)
                ORDER BY v.visit_time DESC
                """) { out.append((text($0, 0), text($0, 1), safariTime(sqlite3_column_double($0, 2)))) }
        }
        return out
    }

    // MARK: File access

    private static func read(_ file: URL) throws -> Data {
        try guardReadable(file)
        return try Data(contentsOf: file)
    }

    /// Full Disk Access is the usual reason a file that exists cannot be opened; TCC lets
    /// stat through and denies open, so `isReadableFile` is what actually distinguishes it.
    nonisolated private static func guardReadable(_ file: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else {
            throw Failure("\(file.lastPathComponent) is not there.")
        }
        guard fm.isReadableFile(atPath: file.path) else {
            throw Failure("macOS is blocking access to \(file.lastPathComponent).", kind: .accessDenied)
        }
    }

    /// SQLite's backup API makes a consistent snapshot, including committed WAL rows,
    /// while the source browser is running, if it lets go of the file between writes. The
    /// source connection is read-only and the snapshot lives in memory. Chromium and Firefox
    /// hold theirs for as long as they run: `copying` then reads a temporary copy, never asked
    /// for a database of passwords or cookies, so no credentials are copied to other files.
    nonisolated static func query(_ file: URL, _ sql: String, _ row: (OpaquePointer) -> Void) throws {
        try snapshot(file, copying: true) { db in try query(db: db, file: file, sql: sql, row) }
    }

    nonisolated static func snapshot<Value>(_ file: URL, copying: Bool = false,
                                            _ read: (OpaquePointer) throws -> Value) throws -> Value {
        try guardReadable(file)
        do { return try snapshot(file, flags: SQLITE_OPEN_READONLY, read) }
        catch let failure as Failure where failure.kind == .busy && copying {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Vane-import-" + UUID().uuidString)   // see Updater.removeLeftovers
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: folder) }
            // Written to, for the browser's unfinished transactions to be undone in it.
            return try snapshot(copy(file, into: folder), flags: SQLITE_OPEN_READWRITE, read)
        }
        catch let failure as Failure where failure.code & 0xff == SQLITE_CANTOPEN
            && !FileManager.default.fileExists(atPath: file.path + "-wal") {
            // A WAL database whose browser has quit has no -wal/-shm beside it, and a
            // read-only open must create the -shm: the sandbox's read-only exception says
            // no. No -wal means no writer, so the file alone is the whole database.
            return try snapshot(file, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, read)
        }
    }

    /// The database with its log beside it, taken again if the browser wrote meanwhile.
    nonisolated private static func copy(_ file: URL, into folder: URL) throws -> URL {
        let fm = FileManager.default
        let parts = ["", "-wal", "-journal"].map { (from: file.path + $0, to: folder.appendingPathComponent(file.lastPathComponent + $0).path) }
        func state() -> [String] {
            parts.map { part in
                guard let values = try? fm.attributesOfItem(atPath: part.from) else { return "" }
                return "\(values[.size] ?? 0) \((values[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0)"
            }
        }
        for _ in 0..<5 {
            let before = state()
            for part in parts {
                try? fm.removeItem(atPath: part.to)
                if fm.fileExists(atPath: part.from) { try fm.copyItem(atPath: part.from, toPath: part.to) }
            }
            if state() == before { return folder.appendingPathComponent(file.lastPathComponent) }
        }
        throw snapshotFailure(file, code: SQLITE_BUSY)
    }

    nonisolated private static func snapshot<Value>(_ file: URL, flags: Int32,
                                                    _ read: (OpaquePointer) throws -> Value) throws -> Value {
        var source: OpaquePointer?
        defer { sqlite3_close(source) }
        let opened = sqlite3_open_v2(flags & SQLITE_OPEN_URI == 0 ? file.path : file.absoluteString + "?immutable=1", &source, flags, nil)
        guard opened == SQLITE_OK else {
            throw snapshotFailure(file, code: opened)
        }
        sqlite3_busy_timeout(source, 1_000)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open(":memory:", &db) == SQLITE_OK,
              let backup = sqlite3_backup_init(db, "main", source, "main") else {
            throw Failure("Could not snapshot \(file.lastPathComponent).")
        }
        let copied = sqlite3_backup_step(backup, -1)
        let finished = sqlite3_backup_finish(backup)
        guard copied == SQLITE_DONE, finished == SQLITE_OK else {
            let code = copied == SQLITE_DONE ? finished : copied
            // A source failure can leave the destination message as "not an error".
            throw snapshotFailure(file, code: code)
        }
        return try read(db!)
    }

    nonisolated static func snapshotFailure(_ file: URL, code: Int32) -> Failure {
        // READONLY/CANTOPEN can mean WAL recovery or missing shared-memory files,
        // not a live lock or a privacy denial. Only actual locking codes say busy.
        let busy = [SQLITE_BUSY, SQLITE_LOCKED].contains(code & 0xff)
        var failure = Failure("Could not read \(file.lastPathComponent) consistently (SQLite \(code): \(String(cString: sqlite3_errstr(code)))).",
                              kind: busy ? .busy : .unavailable)
        failure.code = code
        return failure
    }

    nonisolated static func query(db: OpaquePointer, file: URL, sql: String,
                                 _ row: (OpaquePointer) -> Void) throws {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
            throw Failure("\(file.lastPathComponent): \(String(cString: sqlite3_errmsg(db)))")
        }
        var status = sqlite3_step(st)
        while status == SQLITE_ROW {
            try Task.checkCancellation()
            row(st!)
            status = sqlite3_step(st)
        }
        guard status == SQLITE_DONE else {
            throw Failure("Could not finish reading \(file.lastPathComponent): \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    private static func text(_ st: OpaquePointer, _ col: Int32) -> String {
        sqlite3_column_text(st, col).map { String(cString: $0) } ?? ""
    }

    @MainActor struct SessionReview {
        let option = NSButton(checkboxWithTitle: "Also copy cookies / sessions", target: nil, action: nil)
        var includeSessions: Bool { option.isEnabled && option.state == .on }
        init(source: BrowserProfile) {
            option.state = .off
            let firefox = family(of: source).isFirefox
            option.isEnabled = firefox ? FirefoxCookies.file(at: source.path) != nil
                : ChromiumCookies.identity(browser: source.browser) != nil && ChromiumCookies.file(at: source.path) != nil
            option.toolTip = !option.isEnabled
                ? "Session import requires a supported Chromium or Firefox-based browser and its cookie database."
                : firefox ? "Optional. Container and private-window cookies are skipped. Existing Vane cookies are kept."
                : "Optional. macOS may ask to read this browser's Safe Storage key. Existing Vane cookies are kept."
        }
    }

    // MARK: UI

    @MainActor static func chooseAndImport(browser: String? = nil) {
        // Saved grants start here, on the import itself; installed browsers without one are
        // offered as "Allow access" rows rather than read.
        let allowed = ImportAccess.allowed()
        let needing = ImportAccess.needingAccess(allowed: allowed)
        let locked = needing.filter { browser == nil || $0 == browser }
        let others = browser == nil ? ImportAccess.otherBrowsers(allowed: allowed, needing: needing) : []
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                discover(home: sourceHome, allowed: allowed).profiles.filter { browser == nil || $0.browser == browser }
            }.value
            chooseAndImport(found: found, locked: locked, others: others)
        }
    }

    @MainActor private static func chooseAndImport(found: [BrowserProfile], locked: [String], others: [String]) {
        guard !found.isEmpty || !locked.isEmpty || !others.isEmpty else {
            let a = StyledAlert()
            a.symbol = "tray"
            a.messageText = "No browser data is available to import."
            a.informativeText = "Vane checks supported browsers automatically. If macOS protects a browser’s data, allow access in Privacy & Security and try again. "
                + "For another browser, choose its profile folder."
            a.addButton(withTitle: "OK")
            a.addButton(withTitle: "Choose Profile Folder…")
            if a.runModal() == .alertSecondButtonReturn, let picked = pickProfileFolder() { report(importing: picked) }
            return
        }

        // ponytail: a sequence of StyledAlert cards, not a dedicated window. This runs once
        // per machine.
        let picked = StyledAlertPicker.Selection()
        let rows = found.map { p -> StyledAlertPicker.Row in
            var parts: [String] = []
            if p.hasHistory { parts.append("History") }
            if p.hasBookmarks { parts.append(parts.isEmpty ? "Bookmarks" : "bookmarks") }
            if ChromiumCookies.file(at: p.path) != nil || FirefoxCookies.file(at: p.path) != nil { parts.append("optional sessions") }
            return .init(title: "\(p.browser) — \(p.label)", detail: parts.joined(separator: " · "))
        } + locked.map { StyledAlertPicker.Row(title: "\($0) — Allow Access…", detail: "Vane asks once to read its data folder") }
            + (others.isEmpty ? [] : [StyledAlertPicker.Row(title: "Allow Another Browser…", detail: "For a browser Vane didn’t find installed")])

        let alert = StyledAlert()
        alert.symbol = "square.and.arrow.down"
        alert.messageText = "Import from another browser"
        alert.informativeText = "History and bookmarks are copied into Vane. "
            + "Nothing in the other browser is changed."
        alert.accessory = AnyView(StyledAlertPicker(rows: rows, selection: picked))
        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Choose Profile Folder…")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let index = min(max(0, picked.index), rows.count - 1)
            guard index >= found.count else { return report(importing: found[index]) }
            guard index - found.count < locked.count else { return allowAnother(others) }
            let browser = locked[index - found.count]
            if ImportAccess.request(browser) { chooseAndImport(browser: browser) }
        case .alertThirdButtonReturn: if let picked = pickProfileFolder() { report(importing: picked) }
        default: return
        }
    }

    /// The browsers `chooseAndImport` didn't find installed: pick one, then allow its folder.
    @MainActor private static func allowAnother(_ others: [String]) {
        let picked = StyledAlertPicker.Selection()
        let alert = StyledAlert()
        alert.symbol = "lock"
        alert.messageText = "Allow another browser"
        alert.informativeText = "Vane asks once to read the browser’s data folder and changes nothing in it."
        alert.accessory = AnyView(StyledAlertPicker(rows: others.map { StyledAlertPicker.Row(title: $0) }, selection: picked))
        alert.addButton(withTitle: "Allow Access…")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let browser = others[min(max(0, picked.index), others.count - 1)]
        if ImportAccess.request(browser) { chooseAndImport(browser: browser) }
    }

    /// What the review card says is and is not copied, as rows.
    static let reviewFacts: [StyledAlertRows.Row] = [
        .init("checkmark", "History and bookmarks are copied together, or left out for a sessions-only import"),
        .init("checkmark", "Existing Vane cookies are kept"),
        .init("minus", "Site storage, passkeys and device-bound credentials are not copied"),
        .init("minus", "Unsupported encryption, expired, partitioned and Firefox container cookies are skipped"),
    ]

    /// Shared by detected and explicitly identified folder imports. The checkbox starts
    /// off on every review; only this reviewed choice can authorize Safe Storage access.
    @MainActor private static func report(importing chosen: BrowserProfile) {
        let owner = Windows.current
        let profileID = owner?.profileID ?? ProfileManager.activeProfileID
        guard owner?.isPrivate != true, profileID != Profile.incognito.id,
              let profile = ProfileManager.shared.profiles.first(where: { $0.id == profileID }) else {
            let refused = StyledAlert()
            refused.symbol = "person.crop.circle.badge.exclamationmark"
            refused.messageText = "Choose a regular browsing profile before importing."
            refused.runModal()
            return
        }
        let scoped = chosen.path.startAccessingSecurityScopedResource()
        let review = SessionReview(source: chosen)
        let alert = StyledAlert()
        alert.symbol = "square.and.arrow.down"
        alert.messageText = "Import from \(chosen.browser) — \(chosen.label)"
        let tabs = NSButton(checkboxWithTitle: chosen.browser == "Zen"
            ? "Also bring Spaces, pinned and open tabs, and Essentials" : "Also bring open and pinned tabs as a Space",
            target: nil, action: nil)
        tabs.isEnabled = tabReader(for: chosen) != nil
        tabs.state = tabs.isEnabled ? .on : .off
        // Off for a sessions-only import after the library already came across.
        let library = NSButton(checkboxWithTitle: "History and bookmarks", target: nil, action: nil)
        library.state = .on
        alert.informativeText = "Destination: \(profile.name)"
        alert.accessory = AnyView(VStack(alignment: .leading, spacing: 10) {
            StyledAlertRows(rows: reviewFacts)
            OptionToggle(option: library)
            OptionToggle(option: tabs)
            OptionToggle(option: review.option,
                         caption: "Cookies may carry sessions, but do not guarantee a completed sign-in.")
        })
        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            if scoped { chosen.path.stopAccessingSecurityScopedResource() }
            return
        }
        let includeSessions = review.includeSessions
        let includeTabs = tabs.isEnabled && tabs.state == .on
        let includeLibrary = library.state == .on
        guard includeLibrary || includeTabs || includeSessions else {
            if scoped { chosen.path.stopAccessingSecurityScopedResource() }
            return
        }
        let hadOwner = owner != nil
        let validate: @MainActor () -> Bool = { [weak owner] in
            ChromiumCookies.destinationAllowed(profileID: profileID, currentProfileID: ProfileManager.activeProfileID,
                isPrivate: owner?.isPrivate == true || Windows.current?.isPrivate == true,
                profiles: ProfileManager.shared.profiles.map(\.id))
                && (!hadOwner || (owner?.profileID == profileID && owner?.window != nil))
        }
        let progress = ImportProgress()
        progress.task = Task {
            defer { if scoped { chosen.path.stopAccessingSecurityScopedResource() } }
            let done = StyledAlert()
            do {
                let result = try await importReviewed(from: chosen, profileID: profileID,
                    includeSessions: includeSessions, includeTabs: includeTabs, includeLibrary: includeLibrary,
                    validateDestination: validate)
                done.symbol = "checkmark.circle"
                done.messageText = "Imported from \(chosen.browser)"
                done.accessory = AnyView(StyledAlertRows(rows: resultRows(result, includeSessions: includeSessions,
                    includeLibrary: includeLibrary)))
                if result.libraryIssue != nil || result.sessionsIssue != nil || result.layoutIssue != nil || (result.sessions?.failed ?? 0) > 0 {
                    done.symbol = "exclamationmark.triangle"
                }
            } catch is CancellationError {
                done.symbol = "stop.circle"
                done.messageText = "Import stopped."
                done.informativeText = "The destination changed or the import was cancelled. Completed changes were kept."
            } catch {
                done.symbol = "exclamationmark.triangle"
                done.messageText = "Could not import from \(chosen.browser)."
                done.informativeText = advice(error, browser: chosen.browser)
            }
            progress.close()
            done.runModal()
            rebuild()
            BookmarkManager.refresh(profileID: profileID)
        }
        progress.show(in: owner?.window)
    }

    /// The result card's rows: counts first, then what went wrong, then the sign-in caveat.
    static func resultRows(_ result: ReviewedResult, includeSessions: Bool, includeLibrary: Bool = true) -> [StyledAlertRows.Row] {
        var rows: [StyledAlertRows.Row] = includeLibrary ? [
            .init("clock.arrow.circlepath", "\(result.history.formatted()) history \(result.history == 1 ? "entry" : "entries")"),
            .init("bookmark", "\(result.bookmarks.formatted()) bookmark\(result.bookmarks == 1 ? "" : "s")"),
        ] : []
        if let sessions = result.sessions {
            rows.append(.init("checkmark", "\(sessions.imported.formatted()) cookies imported"))
            if sessions.skipped > 0 { rows.append(.init("minus", "\(sessions.skipped.formatted()) cookies skipped")) }
            if sessions.failed > 0 {
                rows.append(.init("exclamationmark.triangle", "\(sessions.failed.formatted()) cookies failed", tint: .orange))
            }
            if sessions.unsupportedEncryption > 0 {
                rows.append(.init("lock.slash", "\(sessions.unsupportedEncryption.formatted()) cookies used unsupported encryption (only macOS v10 is supported)"))
            }
            if sessions.stopped {
                rows.append(.init("stop.circle", "Session import stopped. Completed writes were kept; remaining cookies were skipped."))
            }
        }
        if let layout = result.layout {
            rows.append(.init("square.stack", "\(layout.spaces.formatted()) Space\(layout.spaces == 1 ? "" : "s") and "
                + "\(layout.favourites.formatted()) favourite\(layout.favourites == 1 ? "" : "s") imported"))
            if layout.spacesSkipped > 0 {
                rows.append(.init("minus", layout.spacesSkipped == 1 ? "1 Space already existed by name and was kept as it was"
                    : "\(layout.spacesSkipped.formatted()) Spaces already existed by name and were kept as they were"))
            }
        }
        if let issue = result.libraryIssue { rows.append(.init("exclamationmark.triangle", issue, tint: .orange)) }
        if let issue = result.layoutIssue { rows.append(.init("exclamationmark.triangle", issue, tint: .orange)) }
        if let issue = result.sessionsIssue { rows.append(.init("exclamationmark.triangle", issue, tint: .orange)) }
        if includeSessions { rows.append(.init("info.circle", "Cookies do not guarantee sign-in. Some sites require signing in again.")) }
        return rows
    }

    /// A review checkbox. The `NSButton` stays the source of truth (tests drive it); this
    /// draws it as a SwiftUI checkbox under the rows, with its tooltip and optional caption.
    private struct OptionToggle: View {
        let option: NSButton
        var caption: String?
        @State private var on = false

        var body: some View {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(option.title, isOn: $on)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .disabled(!option.isEnabled)
                    .help(option.toolTip ?? "")
                    .onChange(of: on) { option.state = on ? .on : .off }
                if let caption {
                    Text(caption)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary.opacity(0.55))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .onAppear { on = option.state == .on }
        }
    }

    @MainActor private final class ImportProgress {
        let alert = StyledAlert()
        var task: Task<Void, Never>?
        var finishing = false
        func show(in window: NSWindow?) {
            guard let window else { return }
            alert.symbol = "square.and.arrow.down"
            alert.messageText = "Importing browser data…"
            alert.informativeText = "Cancel keeps completed history/bookmark batches and verified cookies."
            alert.accessory = AnyView(ProgressView().progressViewStyle(.linear).controlSize(.small))
            alert.addButton(withTitle: "Cancel Import")
            alert.beginSheetModal(for: window) { [self] _ in
                if !finishing { task?.cancel() }
            }
        }
        func close() {
            finishing = true
            if let parent = alert.window.sheetParent { parent.endSheet(alert.window) }
            task = nil
        }
    }

    // MARK: Offline checks

    /// Pure-logic assertions: epoch maths and tree walking, on fixtures, with no installed
    /// browser required. The filesystem half is covered by actually running the import.
    static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []

        out.append(("chromium: the FILETIME zero point maps to the unix epoch",
                    chromiumTime(11_644_473_600_000_000) == Date(timeIntervalSince1970: 0)))
        // A real date_added lifted out of a Chrome Bookmarks file: 2021-04-30 09:47:33 UTC.
        out.append(("chromium: a real timestamp lands on the right second",
                    Int(chromiumTime(13_264_249_653_682_696).timeIntervalSince1970) == 1_619_776_053))
        out.append(("chromium: microseconds are not read as seconds",
                    chromiumTime(13_264_249_653_682_696) != chromiumTime(13_264_249_653)))
        out.append(("firefox: microseconds count from the unix epoch",
                    firefoxTime(1_700_000_000_000_000) == Date(timeIntervalSince1970: 1_700_000_000)))
        out.append(("firefox and chromium epochs are 1601-vs-1970 apart",
                    firefoxTime(0).timeIntervalSince(chromiumTime(0)) == 11_644_473_600))
        out.append(("safari: seconds count from the 2001 reference date",
                    safariTime(0) == Date(timeIntervalSince1970: 978_307_200)))

        // A WAL database left by a browser that quit (no -wal/-shm) in a folder Vane may only
        // read, the way the sandbox's read-only exception leaves it. A read-only directory
        // stops SQLite creating the -shm just as the sandbox does.
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vane-wal-\(UUID().uuidString)")
            let file = dir.appendingPathComponent("spaces.sqlite")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
                try? FileManager.default.removeItem(at: dir)
            }
            var db: OpaquePointer?
            sqlite3_open(file.path, &db)
            sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE t(x); INSERT INTO t VALUES (7);"
                         + "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
            sqlite3_close(db)
            for side in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + side) }
            try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
            var rows: [Int32] = []
            try? query(file, "SELECT x FROM t") { rows.append(sqlite3_column_int($0, 0)) }
            out.append(("sqlite: a quit browser's WAL database reads from a read-only folder", rows == [7]))
        }

        // Discovery by shape: two Chromium forks (one reverse-DNS, one nested in User Data),
        // an Electron app that keeps History but no Sessions, and a Gecko fork.
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("vane-shape-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: support) }
        func touch(_ path: String) {
            let url = support.appendingPathComponent(path)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }
        for root in ["Cra", "com.example.atlas/User Data", "Code"] {
            touch("\(root)/Local State"); touch("\(root)/Default/History")
            if root != "Code" { touch("\(root)/Default/Sessions/Session_1") }
        }
        touch("Sval/profiles.ini"); touch("Sval/Profiles/ab.default/places.sqlite")
        try? Data("[Profile0]\nIsRelative=1\nPath=Profiles/ab.default\n".utf8)
            .write(to: support.appendingPathComponent("Sval/profiles.ini"))
        let found = otherBrowsers(in: support, known: []).map(\.browser).sorted()
        out.append(("discovery: Chromium and Gecko forks are found by shape; Electron apps are not",
                    found == ["Atlas", "Cra", "Sval"]))
        out.append(("discovery: names come from the browser's own folder, not its vendor",
                    displayName("Google/Chrome Beta") == "Chrome Beta"
                    && displayName("BraveSoftware/Brave-Browser-Nightly") == "Brave Browser Nightly"
                    && displayName("com.example.atlas/User Data") == "Atlas"))
        out.append(("discovery: a root inside a named browser's folder is not listed again",
                    otherBrowsers(in: support, known: [support.appendingPathComponent("Cra").standardizedFileURL.path])
                        .map(\.browser).sorted() == ["Atlas", "Sval"]))
        touch("com.foo.chrome/Local State"); touch("com.foo.chrome/Default/History"); touch("com.foo.chrome/Default/Sessions/Session_1")
        out.append(("discovery: a shape-found folder never borrows a real browser's Safe Storage identity",
                    otherBrowsers(in: support, known: []).allSatisfy { ChromiumCookies.identity(browser: $0.browser) == nil }))

        let json = """
        {"roots": {
          "bookmark_bar": {"type": "folder", "name": "Bar", "children": [
            {"type": "url", "name": "Apple", "url": "https://apple.com"},
            {"type": "folder", "name": "Work", "url": "https://folder.example", "children": [
              {"type": "url", "name": "Nested", "url": "https://nested.example"}]}]},
          "other": {"type": "folder", "children": [
            {"type": "url", "name": "Other", "url": "https://other.example"}]},
          "synced": {"type": "folder", "children": []}}}
        """
        let chrome = chromiumBookmarks(Data(json.utf8))
        out.append(("chromium json: every url node across all three roots is found",
                    chrome.count == 3))
        out.append(("chromium json: children of a nested folder are walked",
                    chrome.contains { $0.url == "https://nested.example" }))
        out.append(("chromium json: a folder carrying a url field is not a bookmark",
                    !chrome.contains { $0.url == "https://folder.example" }))
        out.append(("chromium json: names come across as titles",
                    chrome.first?.title == "Apple"))
        out.append(("chromium json: a file with no roots yields nothing, no crash",
                    chromiumBookmarks(Data("{\"checksum\": \"x\"}".utf8)).isEmpty))

        let leaf: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeLeaf",
                                   "URLString": "https://apple.com",
                                   "URIDictionary": ["title": "Apple"]]
        let nested: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Title": "Work",
                                     "Children": [["WebBookmarkType": "WebBookmarkTypeLeaf",
                                                   "URLString": "https://nested.example",
                                                   "URIDictionary": ["title": "Nested"]]]]
        let proxy: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeProxy", "Title": "History"]
        let root: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Title": "",
                                   "Children": [leaf, nested, proxy]]
        // Round-trip through a real binary plist so the walk sees the types plists actually
        // produce, not the Swift literals.
        let plist = (try? PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) }
        let safari = safariBookmarks(plist)
        out.append(("safari plist: leaves at both levels are found",
                    safari.map(\.url) == ["https://apple.com", "https://nested.example"]))
        out.append(("safari plist: the title comes out of URIDictionary",
                    safari.first?.title == "Apple"))
        out.append(("safari plist: proxy nodes (History, Bonjour) are skipped",
                    !safari.contains { $0.title == "History" }))
        out.append(("safari plist: a non-dictionary root yields nothing, no crash",
                    safariBookmarks("nope").isEmpty))
        func list(_ title: String, _ url: String) -> [String: Any] {
            ["WebBookmarkType": "WebBookmarkTypeList", "Title": title, "Children": [
                ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": url]]]
        }
        let roots: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Title": "", "Children": [
            list("BookmarksBar", "https://bar.example"), list("BookmarksMenu", "https://menu.example"),
            list("com.apple.ReadingList", "https://later.example")]]
        out.append(("safari plist: bar and menu are roots, the Reading List a named folder",
                    (try? checkedSafariBookmarks(roots).map(\.folder)) == [nil, nil, "Reading List"]))

        // Firefox tags: untitled copies of real bookmarks under `tags________`, visited
        // before Other Bookmarks. Only the real bookmark is imported.
        let places = support.appendingPathComponent("places.sqlite")
        var db: OpaquePointer?
        if sqlite3_open(places.path, &db) == SQLITE_OK {
            sqlite3_exec(db, """
                CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT);
                CREATE TABLE moz_bookmarks (id INTEGER PRIMARY KEY, fk INTEGER, type INTEGER, parent INTEGER,
                                           position INTEGER, title TEXT, dateAdded INTEGER, guid TEXT);
                INSERT INTO moz_places VALUES (1, 'https://tagged.example/');
                INSERT INTO moz_bookmarks VALUES (1, NULL, 2, 0, 0, '', 0, 'root________'),
                    (2, NULL, 2, 1, 2, 'tags', 0, 'tags________'),
                    (3, NULL, 2, 2, 0, 'reading', 0, 'tagfolder'),
                    (4, 1, 1, 3, 0, NULL, 0, 'tagentry'),
                    (5, NULL, 2, 1, 3, 'Other Bookmarks', 0, 'unfiled_____'),
                    (6, 1, 1, 5, 0, 'Tagged page', 0, 'bookmark');
                """, nil, nil, nil)
        }
        sqlite3_close(db)
        let tagged = (try? firefoxBookmarks(places)) ?? []
        out.append(("firefox: tag entries are not bookmarks; the real one keeps its title",
                    tagged.map(\.title) == ["Tagged page"] && tagged.first?.folder == nil))

        return out
    }
}
