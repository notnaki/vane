import Foundation
import VaneCore

/// Address-only sidebar state. No WebKit archives or website data belong here.
package struct SpaceLayout: Codable, Equatable {
    package struct Page: Codable, Equatable, Identifiable {
        package var id: UUID
        package var url: URL
        package var kind: TabKind
        package var title: String
        package var customName: String?
        package var home: URL? = nil
        package init(id: UUID, url: URL, kind: TabKind, title: String, customName: String? = nil, home: URL? = nil) {
            self.id = id; self.url = url; self.kind = kind; self.title = title; self.customName = customName; self.home = home
        }
        package var savedURL: URL { kind == .today ? url : home ?? url }
    }
    package var tabs: [Page]
    package var pins: Pins
    package var today: Pins
    package var splits: [Split.Saved]
    package var selected: UUID?
    package var omitted: Int = 0

    package init(tabs: [Page], pins: Pins, today: Pins, splits: [Split.Saved], selected: UUID? = nil, omitted: Int = 0) {
        self.tabs = tabs; self.pins = pins; self.today = today; self.splits = splits; self.selected = selected; self.omitted = omitted
    }

    package func validate(template: Bool = false) throws {
        let ids = Set(tabs.map(\.id))
        guard tabs.count <= 10_000, ids.count == tabs.count, omitted >= 0,
              tabs.allSatisfy({ $0.kind != .favourite && TabAddress.restorable($0.url)
                && TabAddress.restorable($0.savedURL)
                && (!template || (Self.templateURL($0.url) == $0.url && Self.templateURL($0.savedURL) == $0.savedURL)) }),
              selected.map(ids.contains) ?? true else { throw WorkspaceError.damaged }
        var folders = Set<UUID>(), placed = Set<UUID>()
        for (shape, kind) in [(pins, TabKind.pinned), (today, .today)] {
            guard shape.entries.count <= 12_000 else { throw WorkspaceError.damaged }
            var parents: [UUID] = []
            var local = Set<UUID>()
            for entry in shape.entries {
                if let parent = entry.parent {
                    guard local.contains(parent), parents.contains(parent) else { throw WorkspaceError.damaged }
                    parents = Array(parents.prefix(through: parents.firstIndex(of: parent)!))
                } else { parents = [] }
                if let folder = entry.folder {
                    guard folders.insert(folder.id).inserted, parents.count <= Pins.maxDepth,
                          !template || (folder.live == nil && folder.owned == nil && folder.dismissed == nil)
                    else { throw WorkspaceError.damaged }
                    local.insert(folder.id); parents.append(folder.id)
                } else if let tab = entry.tab.flatMap(UUID.init(uuidString:)) {
                    guard placed.insert(tab).inserted, tabs.contains(where: { $0.id == tab && $0.kind == kind })
                    else { throw WorkspaceError.damaged }
                } else { throw WorkspaceError.damaged }
            }
        }
        guard placed == ids else { throw WorkspaceError.damaged }
        var panes = Set<UUID>()
        for split in splits {
            guard let names = split.ids, names.count >= 2, names.count <= Split.maxPanes,
                  names.count == split.urls.count, (0..<names.count).contains(split.active) else { throw WorkspaceError.damaged }
            for (index, name) in names.enumerated() {
                guard let id = UUID(uuidString: name), ids.contains(id), panes.insert(id).inserted,
                      tabs.first(where: { $0.id == id })?.url.absoluteString == split.urls[index]
                else { throw WorkspaceError.damaged }
            }
            if let weights = split.weights {
                guard weights.count == names.count, weights.allSatisfy({ $0.isFinite && $0 > 0 }),
                      abs(weights.reduce(0, +) - 1) < 0.0001 else { throw WorkspaceError.damaged }
            }
        }
    }

    /// URL userinfo and common credential-bearing URL parameters never enter templates.
    package static func templateURL(_ url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              let host = parts.host, !host.isEmpty else { return nil }
        parts.user = nil; parts.password = nil
        func sensitive(_ key: String) -> Bool {
            let key = key.lowercased().filter { $0.isLetter || $0.isNumber }
            return ["code", "auth", "authorization", "credential", "credentials", "jwt", "key", "apikey",
                    "password", "passwd", "secret", "signature", "sig", "oobcode", "session", "sessionid", "sid", "ticket"].contains(key)
                || key.contains("token") || key.contains("password") || key.contains("secret")
                || key.hasPrefix("xamz") || key.hasPrefix("xgoog") || key.hasPrefix("oauth")
        }
        // Still encoded, and only when something goes: decoding `c%2B%2B` writes back `c++`.
        if let items = parts.percentEncodedQueryItems {
            let kept = items.filter { !sensitive($0.name.removingPercentEncoding ?? $0.name) }
            if kept.count != items.count { parts.percentEncodedQueryItems = kept.isEmpty ? nil : kept }
        }
        if let fragment = parts.percentEncodedFragment, fragment.contains("=") {
            let kept = fragment.split(separator: "&").filter { item in
                let key = String(item.split(separator: "=", maxSplits: 1).first ?? "")
                return !sensitive(key.removingPercentEncoding ?? key)
            }
            parts.percentEncodedFragment = kept.isEmpty ? nil : kept.joined(separator: "&")
        }
        return parts.url
    }

    package func matches(_ space: Space) -> Bool {
        tabs.filter { $0.kind == .today }.map(\.savedURL) == space.tabURLs
            && tabs.filter { $0.kind == .pinned }.map(\.savedURL) == (space.pinnedTabURLs ?? [])
    }

    /// Older disk editors change URL lists. Keep surviving occurrence identities and
    /// chrome when those edits append/remove rows, rather than discarding the layout.
    package func reconciled(with space: Space) -> SpaceLayout {
        var out = self
        var remaining = tabs
        out.tabs = [TabKind.pinned, .today].flatMap { kind in
            let urls = kind == .pinned ? space.pinnedTabURLs ?? [] : space.tabURLs
            return urls.map { url in
                if let index = remaining.firstIndex(where: { $0.kind == kind && $0.savedURL == url }) {
                    return remaining.remove(at: index)
                }
                return Page(id: UUID(), url: url, kind: kind, title: url.host ?? url.absoluteString,
                            home: kind == .pinned ? url : nil)
            }
        }
        let kept = Set(out.tabs.map { $0.id.uuidString })
        out.pins = pins.mapped { kept.contains($0) ? $0 : nil }
        out.today = today.mapped { kept.contains($0) ? $0 : nil }
        out.pins.sync(tabs: out.tabs.filter { $0.kind == .pinned }.map { $0.id.uuidString })
        out.today.sync(tabs: out.tabs.filter { $0.kind == .today }.map { $0.id.uuidString })
        out.splits = splits.compactMap { saved in
            let surviving = (saved.ids ?? []).enumerated().filter { kept.contains($0.element) }
            guard surviving.count >= 2 else { return nil }
            return .init(urls: surviving.map { name in out.tabs.first { $0.id.uuidString == name.element }!.url.absoluteString },
                         vertical: saved.vertical, active: surviving.firstIndex { $0.offset == saved.active } ?? 0,
                         ids: surviving.map(\.element),
                         weights: saved.weights.map { weights in Split.normalised(surviving.map { weights[$0.offset] }) })
        }
        out.selected = selected.flatMap { kept.contains($0.uuidString) ? $0 : nil }
        return out
    }
}

package enum WorkspaceError: LocalizedError {
    case authentication, damaged, unsupportedVersion, storage, missing, profile, name, changed
    package var errorDescription: String? {
        switch self {
        case .authentication: "Authenticate to include locked-folder contents."
        case .damaged: "The saved setup could not be read. The original file is safe. Restore it from a backup, then retry."
        case .unsupportedVersion: "These templates were saved by a newer Vane. Update Vane before editing them."
        case .storage: "The setup could not be saved. Check storage and folder access, then retry. The last saved version is safe."
        case .missing: "This template is no longer available. Refresh the list and try again."
        case .profile: "Templates can only be used in their own profile."
        case .name: "Enter a name of 1–200 characters."
        case .changed: "The Space or template changed. Refresh the preview and try again."
        }
    }
}

/// Where a profile's Space templates live. `WorkspaceTemplates` (VaneSpaceTools) reads and
/// writes the file; vane only needs the path to delete it with its profile.
package enum SpaceTemplateFile {
    package static func url(profile: UUID, directory: URL) -> URL {
        directory.appendingPathComponent("space-templates\(ProfileManager.suffix(profile)).json")
    }
}
