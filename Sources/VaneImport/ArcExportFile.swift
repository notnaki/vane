import AppKit
import SwiftUI
import UniformTypeIdentifiers
import vane
import VaneCore

/// "Arc Data Export.md", what Arc's Settings ▸ Advanced ▸ Export Data saves, and all that
/// someone who exported and then removed Arc still has.
///
///     # Work                          a Space
///
///     ## Favorites                    its loose tabs: favourites, pinned and Today in one list
///     - https://mail.example.com/
///
///     ## Projects                     a folder; one inside it is `###`, and so on
///     - https://example.com/board
///
/// The file has addresses only: no page titles, icons, colours or profiles, and nothing says
/// which loose tab was which. All of them come in pinned, where none is archived.
enum ArcExportFile {
    /// Pure. No spaces when the text is not Arc's export.
    static func parse(_ text: String) -> ArcSidebar {
        final class Node {
            let name: String, level: Int
            var tabs: [ArcRow] = [], folders: [Node] = []
            init(_ name: String, _ level: Int) { self.name = name; self.level = level }
            var rows: [ArcRow] { tabs + folders.map { .folder(name: $0.name, rows: $0.rows) } }
        }
        var spaces: [Node] = [], path: [Node] = []
        // Some editors save a mark before the first letter, which would hide the first Space.
        for line in text.drop(while: { $0 == "\u{FEFF}" }).split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            let level = line.prefix { $0 == "#" }.count
            let rest = line.dropFirst(level)
            if level > 0, rest.isEmpty || rest.first == " " {
                let name = rest.trimmingCharacters(in: .whitespaces)
                if level == 1 {
                    spaces.append(Node(name.isEmpty ? "Space" : name, 1))
                    path = [spaces[spaces.count - 1]]
                    continue
                }
                path.removeAll { $0.level >= level }
                guard let parent = path.last else { continue }
                // Only the first thing under a Space is the loose list; a folder can have that name too.
                if level == 2, name == "Favorites", parent.tabs.isEmpty, parent.folders.isEmpty { continue }
                // As in `ArcImport.rows`: past 32 a folder's tabs stay in the one around it.
                guard path.count < 32 else { continue }
                let folder = Node(name.isEmpty ? "Folder" : name, level)
                parent.folders.append(folder)
                path.append(folder)
            } else if line.hasPrefix("- "), let parent = path.last, let row = tab(String(line.dropFirst(2))) {
                parent.tabs.append(row)
            }
        }
        return ArcSidebar(spaces: spaces.enumerated().map { i, space in
            ArcSpace(id: "export-\(i)", title: space.name, profileDirectory: "Default", theme: nil,
                     pinned: space.rows, today: [])
        })
    }

    /// A bare address, as Arc writes it, or a Markdown link. Web pages only, as everywhere in the import.
    private static func tab(_ item: String) -> ArcRow? {
        var address = item.trimmingCharacters(in: .whitespaces), title = ""
        if address.hasPrefix("["), address.hasSuffix(")"), let middle = address.range(of: "](", options: .backwards) {
            title = String(address[address.index(after: address.startIndex)..<middle.lowerBound])
            address = String(address[middle.upperBound...].dropLast())
        }
        guard let url = URL(page: address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else { return nil }
        return .tab(url: url, title: title)
    }

    private static func folders(_ rows: [ArcRow]) -> Int {
        rows.reduce(0) { if case .folder(_, let kids, _) = $1 { $0 + 1 + folders(kids) } else { $0 } }
    }

    static func read(_ file: URL) throws -> ArcSidebar {
        let sidebar = parse(try ImportWork.readText(file))
        guard sidebar.spaces.contains(where: { !ArcSidebar.flatten($0.pinned).isEmpty }) else {
            throw BrowserImport.Failure("It has no Spaces or tabs in the form Arc exports. "
                + "Choose the file Arc saved, usually named “Arc Data Export.md”.")
        }
        return sidebar
    }

    static func summaryRows(_ sidebar: ArcSidebar, profile: String) -> [StyledAlertRows.Row] {
        func count(_ n: Int, _ one: String) -> String { "\(n.formatted()) \(one)\(n == 1 ? "" : "s")" }
        let rows = sidebar.spaces.flatMap(\.pinned)
        return [.init("square.stack", count(sidebar.spaces.count, "Space")),
                .init("pin", count(ArcSidebar.flatten(rows).count, "tab")),
                .init("folder", count(folders(rows), "folder")),
                .init("person.crop.circle", "Goes into the profile “\(profile)”"),
                .init("info.circle", "The file lists favourites, pinned and Today tabs together, so all of them come in pinned"),
                .init("textformat", "It has no page titles: a tab shows its site’s name until you open it"),
                .init("checkmark", "Spaces you already have with the same name are left alone")]
    }

    @MainActor static func apply(_ sidebar: ArcSidebar, into profileID: UUID) async throws -> ArcImport.Counts {
        try await ImportOperations.run { admission in
            var counts = ArcImport.Counts()
            try await ArcImport.write(sidebar: sidebar, into: profileID,
                                      validate: { ImportOperations.isActive(admission) }, counts: &counts)
            return counts
        }
    }

    /// Vane ▸ Import Arc Export File…
    @MainActor static func chooseAndImport() {
        let panel = NSOpenPanel()
        panel.title = "Import Arc Export File"
        panel.message = "Choose the file Arc saved from Settings ▸ Advanced ▸ Export Data, usually “Arc Data Export.md”."
        panel.allowedContentTypes = [UTType(filenameExtension: "md"), .plainText].compactMap { $0 }
        guard panel.runModal() == .OK, let file = panel.url else { return }
        let profileID = ProfileManager.activeProfileID
        Task { @MainActor in
            let alert = StyledAlert()
            alert.symbol = "square.and.arrow.down"
            let sidebar: ArcSidebar
            do { sidebar = try await ImportWork.run { try read(file) } } catch {
                alert.messageText = "Could not import that file."
                alert.informativeText = error.localizedDescription
                alert.runModal()
                return
            }
            let profile = ProfileManager.shared.profiles.first { $0.id == profileID }?.name ?? ""
            alert.messageText = "Import Arc Export File"
            alert.informativeText = "Vane found this in “\(file.lastPathComponent)”:"
            alert.accessory = AnyView(StyledAlertRows(rows: summaryRows(sidebar, profile: profile)))
            alert.addButton(withTitle: "Import")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            do {
                Toasts.show(ArcImport.report(try await apply(sidebar, into: profileID)), icon: .symbol("square.and.arrow.down"))
            } catch is CancellationError {
                Toasts.show("Import cancelled", kind: .info, detail: "Completed changes were kept.")
            } catch { Toasts.show("Couldn’t import the Arc file", kind: .error, detail: error.localizedDescription) }
        }
    }
}
