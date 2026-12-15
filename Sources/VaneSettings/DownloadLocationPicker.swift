import AppKit
import vane

// The Settings half of `DownloadLocation` (Sources/Vane/Downloads.swift).
@MainActor extension DownloadLocation {
    /// The folder picker behind the settings row.
    package static func choose(for id: UUID, current: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = current
        panel.prompt = "Choose"
        panel.message = "Where should downloads be saved?"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard setDirectory(url, for: id) else {
            // After the Settings button's action returns: see `StyledAlert.runModal`.
            Task {
                let alert = StyledAlert()
                alert.symbol = "folder.badge.questionmark"
                alert.messageText = "Could not use this download folder"
                alert.informativeText = "Choose a writable folder that Vane can reopen after relaunch."
                alert.runModal()
            }
            return nil
        }
        return url
    }
}
