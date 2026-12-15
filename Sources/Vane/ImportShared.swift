import Foundation

// The import types `vane` itself uses; the import features are in Sources/VaneImport.

/// RFC 4180. Not hand-rolled splitting on commas: passwords legitimately contain commas,
/// quotes and newlines, and a naive split silently corrupts exactly the entries you would
/// least like corrupted.
package enum CSV {
    package static func rows(_ text: String) -> [[String]] { (try? parse(text)) ?? [] }

    /// Validate the whole document before a caller saves any credentials. Errors identify
    /// structure only, never field contents (even a malformed header may contain a secret).
    package static func parse(_ input: String, checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> [[String]] {
        let text = input.hasPrefix("\u{FEFF}") ? String(input.dropFirst()) : input
        var rows: [[String]] = [], row: [String] = [], field = ""
        var quoted = false, closed = false
        var i = text.startIndex, processed = 0
        func finishField() { row.append(field); field = ""; closed = false }
        while i < text.endIndex {
            if processed & 4095 == 0 { try checkCancellation() }
            processed += 1
            let c = text[i]
            if quoted {
                if c == "\"" {
                    let next = text.index(after: i)
                    if next < text.endIndex, text[next] == "\"" { field.append("\""); i = next }
                    else { quoted = false; closed = true }
                } else { field.append(c) }
            } else if c == "," {
                finishField()
            } else if c.isNewline {
                finishField(); rows.append(row); row = []
            } else if c == "\"", field.isEmpty, !closed {
                quoted = true
            } else {
                guard !closed, c != "\"" else {
                    throw PasswordImport.Failure("Malformed CSV quoting.")
                }
                field.append(c)
            }
            i = text.index(after: i)
        }
        guard !quoted else { throw PasswordImport.Failure("The CSV has an unfinished quoted field.") }
        finishField(); rows.append(row)
        return rows.filter { $0.contains { !$0.isEmpty } }
    }
}

/// Import saved logins from any browser's password export. Chrome, Edge, Brave, Opera,
/// Vivaldi, Arc, Firefox, Safari and the macOS Passwords app all export this shape, and so
/// do 1Password and Bitwarden — so the column names vary but the file does not.
/// ponytail: no reading Chrome's Login Data + Safe Storage key, no Firefox NSS. One parser,
/// no crypto, and it does not break the next time a vendor changes its at-rest format.
package enum PasswordImport {
    package struct Entry: Sendable {
        package let origin: PasswordOrigin
        package let account: String, password: String
        package var host: String { origin.host }
        package init(host: String, account: String, password: String) {
            self.init(origin: PasswordOrigin(host: host), account: account, password: password)
        }
        package init(origin: PasswordOrigin, account: String, password: String) {
            self.origin = origin; self.account = account; self.password = password
        }
    }

    private static let urlNames      = ["url", "website url", "login_uri", "web site", "hostname"]
    private static let accountNames  = ["username", "user name", "login_username", "login", "email"]
    private static let passwordNames = ["password", "login_password"]

    /// Returns the usable entries plus the count of rows dropped (no password, or no host).
    package static func parse(_ text: String, checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> (entries: [Entry], skipped: Int) {
        let rows = try CSV.parse(text, checkCancellation: checkCancellation)
        guard let header = rows.first else { throw Failure("the file is empty") }
        let cols = header.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        func index(_ names: [String]) -> Int? { cols.firstIndex { names.contains($0) } }
        guard let u = index(urlNames), let p = index(passwordNames) else {
            throw Failure("no url/password columns found")
        }
        let a = index(accountNames)
        // Bitwarden writes every URI of a login into its one `login_uri` cell, joined by
        // commas. Only there is a comma a separator: Chrome's `url` keeps it as part of a query.
        let joinsURIs = cols[u] == "login_uri"

        var entries: [Entry] = [], skipped = 0
        for row in rows.dropFirst() {
            try checkCancellation()
            guard row.count <= header.count else { throw Failure("A CSV row has more fields than its header. Check its quoting.") }
            func field(_ i: Int?) -> String {
                guard let i, i < row.count else { return "" }
                return row[i]
            }
            let password = field(p)
            let origins = origins(from: field(u), joined: joinsURIs)
            guard !password.isEmpty, !origins.isEmpty else { skipped += 1; continue }
            for origin in origins { entries.append(Entry(origin: origin, account: field(a), password: password)) }
        }
        return (entries, skipped)
    }

    /// One origin per distinct web site in the cell, in order. A login Bitwarden keeps for
    /// several sites is saved for each of them, the way it fills on each of them; a URI that
    /// is no web origin (an Android app, say) is passed over rather than costing the row.
    static func origins(from cell: String, joined: Bool) -> [PasswordOrigin] {
        var seen = Set<PasswordOrigin>()
        // A comma inside one URI's query splits off a piece like "email": keep a split-off
        // piece only if it looks like a site of its own (a scheme or a dot).
        let pieces = joined ? cell.split(separator: ",").map(String.init) : [cell]
        return pieces.enumerated()
            .filter { $0.offset == 0 || $0.element.contains("://") || $0.element.contains(".") }
            .compactMap { origin(from: $0.element) }
            .filter { seen.insert($0).inserted }
    }

    /// Exports write anything from "https://site.com/login" to a bare "site.com".
    private static func origin(from raw: String) -> PasswordOrigin? {
        let raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: raw.contains("://") ? raw : "https://" + raw)
        return url.flatMap(PasswordOrigin.init(url:))
    }

    @discardableResult
    package static func importFile(_ url: URL, existing: @autoclosure () -> Set<String> = [],
                           save: (Entry) -> Bool = {
                               Passwords.save(origin: $0.origin, account: $0.account,
                                              password: $0.password, replacingExisting: false)
                           }) throws -> (imported: Int, skipped: Int, failed: Int) {
        try importFile(url, existing: existing(), checkCancellation: { try Task.checkCancellation() }, save: save)
    }

    @discardableResult
    package static func importFile(_ url: URL, existing: @autoclosure () -> Set<String> = [],
                           checkCancellation: () throws -> Void,
                           save: (Entry) -> Bool = {
                               Passwords.save(origin: $0.origin, account: $0.account,
                                              password: $0.password, replacingExisting: false)
                           }) throws -> (imported: Int, skipped: Int, failed: Int) {
        let text = try ImportWork.readText(url, checkCancellation: checkCancellation)
        let parsed = try parse(text, checkCancellation: checkCancellation)
        var imported = 0, skipped = parsed.skipped, failed = 0
        var saved = existing()
        for entry in parsed.entries {
            try checkCancellation()
            let key = entry.origin.key(account: entry.account)
            guard !saved.contains(key) else { skipped += 1; continue }
            if save(entry) { imported += 1; saved.insert(key) }
            else { failed += 1 }
        }
        return (imported, skipped, failed)
    }

    package struct Failure: LocalizedError {
        package let errorDescription: String?
        package init(_ m: String) { errorDescription = m }
    }
}

/// Read-only browser snapshots. History/bookmarks remain atomic; supported Chromium
/// cookies have their own explicit opt-in review and best-effort verified publication.
package enum BrowserImport {

    /// `nonisolated` along with `query` and `guardReadable` below: those three are a file
    /// copy, a `sqlite3_step` loop and the error it can fail with, and `ArcImport` runs them
    /// off the main actor so a heavy profile does not freeze the window.
    nonisolated package struct Failure: LocalizedError {
        package enum Kind: Sendable, Equatable { case accessDenied, busy, unavailable }
        package let errorDescription: String?
        package let kind: Kind
        package var code: Int32 = 0
        package init(_ m: String, kind: Kind = .unavailable) { errorDescription = m; self.kind = kind }
    }

    package static var sourceHome: URL { LegacyData.realHome }
}

/// One row of an Arc space's sidebar: a tab, split view, or folder holding more rows.
///
/// Arc's own file is a flat `items` array where every row names its parent and every parent
/// lists its children in order; this is that array walked back into the tree it describes,
/// which is the only shape the folder half of the import can be written against. Only
/// `http(s)` tabs survive the walk — see `ArcSidebar.rows`.
package enum ArcRow: Equatable, Sendable {
    /// Cached page title and user rename are distinct: only the latter stays fixed when
    /// a restored page changes its title or navigates elsewhere.
    case tab(url: URL, title: String, customName: String? = nil)
    package struct Pane: Equatable, Sendable {
        package var url: URL
        package var title: String
        package var customName: String? = nil
        package init(url: URL, title: String, customName: String? = nil) {
            self.url = url; self.title = title; self.customName = customName
        }
    }
    case split(panes: [Pane], vertical: Bool, weights: [Double], active: Int)
    /// `live` is Arc's one automatic folder — its "Pull Requests" — carried as the
    /// `LiveSource` Vane fills the same folder from. nil for every folder somebody put rows
    /// in by hand, which is why it has a default: an ordinary folder is still written
    /// `.folder(name:rows:)` and reads as one.
    indirect case folder(name: String, rows: [ArcRow], live: LiveSource? = nil)
}

/// The rest of Arc import is in Sources/VaneImport/ArcImport.swift.
package enum ArcImport {
    /// An Arc space's Pinned section, as the three things Vane writes it down as: the folder
    /// shape, the flat url list the shape orders, and the titles to park under each url.
    ///
    /// The shape names its rows by url, which is exactly what `TabStore.saveShape` writes and
    /// what `restorePins` reads back — so a Space built here comes up through the ordinary
    /// restore path with no import-shaped code anywhere near it.
    ///
    /// Pure, so `selfcheck --pure` can prove the whole tree-to-flat translation with no
    /// window, no defaults and no Space on disk.
    package static func shape(_ rows: [ArcRow]) -> (pins: Pins, urls: [URL], titles: [String: String]) {
        var pins = Pins()
        var urls: [URL] = []
        var titles: [String: String] = [:]

        func walk(_ rows: [ArcRow], parent: UUID?, depth: Int) {
            for row in rows {
                switch row {
                case .tab(let url, let title, let customName):
                    pins.entries.append(Pins.Entry(row: .tab(url.absoluteString), parent: parent))
                    urls.append(url)
                    // Two rows on the same page are one key in the sidecar, exactly as they
                    // are for a Space Vane wrote itself; the first title wins rather than the
                    // last, so the page keeps the name of the row drawn first.
                    let label = customName ?? title
                    if !label.isEmpty, titles[url.absoluteString] == nil {
                        titles[url.absoluteString] = label
                    }
                case .split(let panes, _, _, _):
                    walk(panes.map { .tab(url: $0.url, title: $0.title, customName: $0.customName) }, parent: parent, depth: depth)
                case .folder(let name, let kids, let live):
                    // Arc nests as deep as it likes and Vane's sidebar stops at
                    // `Pins.maxDepth`. A folder past that gives up its rows to the folder it
                    // is in rather than being dropped: losing a name is a cosmetic loss,
                    // losing the tabs is not.
                    guard depth <= Pins.maxDepth else {
                        walk(kids, parent: parent, depth: depth)
                        continue
                    }
                    var folder = Folder(name: name)
                    // A live folder is an ordinary folder with a source on it — the same
                    // field `newLiveFolder` sets — so it comes up live through the ordinary
                    // restore and fills itself on the Space's next refresh.
                    folder.live = live
                    pins.entries.append(Pins.Entry(row: .folder(folder), parent: parent))
                    walk(kids, parent: folder.id, depth: depth + 1)
                }
            }
        }
        walk(rows, parent: nil, depth: 0)
        return (pins, urls, titles)
    }

    /// Identity-based persistence is required for split panes, including two on the same
    /// URL. Space restoration already consumes this layout without opening any pages.
    package static func layout(pinned: [ArcRow], today: [ArcRow]) -> SpaceLayout {
        var layout = SpaceLayout(tabs: [], pins: Pins(), today: Pins(), splits: [], selected: nil)
        func section(_ rows: [ArcRow], kind: TabKind) -> Pins {
            var shape = Pins()
            @discardableResult
            func page(_ url: URL, _ title: String, customName: String?, parent: UUID?) -> UUID {
                let id = UUID()
                layout.tabs.append(.init(id: id, url: url, kind: kind, title: title,
                                         customName: customName,
                                         home: kind == .pinned ? url : nil))
                shape.entries.append(.init(row: .tab(id.uuidString), parent: parent))
                return id
            }
            func walk(_ rows: [ArcRow], parent: UUID?, depth: Int) {
                for row in rows {
                    switch row {
                    case .tab(let url, let title, let customName): page(url, title, customName: customName, parent: parent)
                    case .split(let panes, let vertical, let weights, let active):
                        let ids = panes.map { page($0.url, $0.title, customName: $0.customName, parent: parent) }
                        layout.splits.append(.init(urls: panes.map { $0.url.absoluteString }, vertical: vertical,
                                                   active: active, ids: ids.map(\.uuidString), weights: weights))
                    case .folder(let name, let kids, let live):
                        guard depth <= Pins.maxDepth else {
                            walk(kids, parent: parent, depth: depth)
                            continue
                        }
                        var folder = Folder(name: name)
                        folder.live = live
                        shape.entries.append(.init(row: .folder(folder), parent: parent))
                        walk(kids, parent: folder.id, depth: depth + 1)
                    }
                }
            }
            walk(rows, parent: nil, depth: 0)
            return shape
        }
        layout.pins = section(pinned, kind: .pinned)
        layout.today = section(today, kind: .today)
        // Selecting a lead pane also changes its split's focus. Land on the saved active
        // pane instead, or ordinary cold restoration would immediately overwrite it.
        if let landing = layout.tabs.first(where: { $0.kind == .today }) ?? layout.tabs.first {
            if let split = layout.splits.first(where: { $0.ids?.contains(landing.id.uuidString) == true }),
               let ids = split.ids, ids.indices.contains(split.active) {
                layout.selected = UUID(uuidString: ids[split.active])
            } else { layout.selected = landing.id }
        }
        return layout
    }

    /// Cached titles belong in the sidecar; a user rename belongs only in layout metadata.
    /// Duplicate URL occurrences share one sidecar slot, with the first cached title kept.
    package static func parkedTitles(in layout: SpaceLayout) -> [String: Parked] {
        var parked: [String: Parked] = [:]
        for page in layout.tabs where !page.title.isEmpty && parked[page.savedURL.absoluteString] == nil {
            parked[page.savedURL.absoluteString] = Parked(title: page.title)
        }
        return parked
    }

    /// Publish the imported Space list to the windows that draw its selector.
    @MainActor package static func refreshSpaces(afterImporting profiles: Set<UUID>) {
        guard !profiles.isEmpty else { return }
        for store in TabStore.all where !store.isPrivate && !store.isLittle { store.spacesChanged() }
    }
}

/// Immutable source work executes on a worker. Cancellation reaches the detached task;
/// validated destination transactions separately check a shared cancellation token.
package enum ImportWork {
    package static func run<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    package static func readText(_ url: URL, maximumBytes: Int = 64 * 1024 * 1024,
                         checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while true {
            try checkCancellation()
            let chunk = try file.read(upToCount: min(64 * 1024, maximumBytes + 1 - data.count)) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
            guard data.count <= maximumBytes else { throw PasswordImport.Failure("The import file exceeds the 64 MiB limit.") }
        }
        guard let text = String(data: data, encoding: .utf8) else { throw PasswordImport.Failure("The import file is not valid UTF-8.") }
        return text
    }
}

/// Tracks an entire accepted import intent, including source work before any credential
/// or SQLite mutation and all later cookie publication. Lifecycle drains intent, not just
/// whichever service operation happened to be queued when the drain began.
@MainActor package enum ImportOperations {
    package struct Admission: Sendable { fileprivate let id: UUID }
    private static var active: Set<UUID> = []
    private static var waiters: [CheckedContinuation<Void, Never>] = []
    package static var hasPendingOperations: Bool { !active.isEmpty }

    package static func isActive(_ admission: Admission?) -> Bool {
        admission.map { active.contains($0.id) } ?? false
    }

    package static func run<Value>(_ existing: Admission? = nil,
                           operation: @MainActor (Admission) async throws -> Value) async throws -> Value {
        if let existing {
            guard isActive(existing) else { throw CancellationError() }
            return try await operation(existing)
        }
        guard !Store.admissionPaused else {
            throw PasswordImport.Failure("Imports are paused while Vane prepares to quit or restore a backup.")
        }
        try Task.checkCancellation()
        let admission = Admission(id: UUID())
        active.insert(admission.id)
        defer {
            active.remove(admission.id)
            if active.isEmpty {
                let ready = waiters; waiters.removeAll()
                for waiter in ready { waiter.resume() }
            }
        }
        return try await operation(admission)
    }

    package static func drain() async {
        while !active.isEmpty { await withCheckedContinuation { waiters.append($0) } }
    }
}
