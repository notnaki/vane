import AppKit
import WebKit

/// A page whose "Search with…" menu item searches in Vane: WebKit's own hands the selection
/// to a macOS service that searches in Safari. Also compiled into the site web app host
/// (make-app.sh), so it uses nothing else of Vane's.
@MainActor package class SearchMenuWebView: WKWebView {
    /// nil leaves WebKit's item alone.
    package var searchText: ((String) -> Void)?
    package var searchTitle: () -> String = { "Search in Vane" }

    private static let copySelection = #selector(NSServicesMenuRequestor.writeSelection(to:types:))

    package override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        if searchText != nil, responds(to: Self.copySelection),
           let item = menu.items.first(where: { $0.identifier?.rawValue == "WKMenuItemIdentifierSearchWeb" }) {
            item.title = searchTitle()
            item.target = self
            item.action = #selector(searchSelection(_:))
        }
    }

    /// The selection as Services would get it: from whichever frame it is in.
    @objc private func searchSelection(_ sender: NSMenuItem) {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        // WebKit gives text only under its old name, and nothing for `.string`.
        _ = perform(Self.copySelection, with: board, with: ["NSStringPboardType"])
        guard let text = board.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        searchText?(text)
    }
}
