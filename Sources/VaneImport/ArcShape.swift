import Foundation
import vane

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

/// The rest of Arc import is in ArcImport.swift.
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
                    var folder = Folder(id: UUID(), name: name)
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
                                         customName: customName ?? "",   // Arc shows the page's own title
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
                        var folder = Folder(id: UUID(), name: name)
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
