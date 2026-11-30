import AppIntents

/// Shortcuts, Siri and Spotlight actions; they open Vane and route like `vane://` links.
struct NewSearchIntent: AppIntent {
    static let title: LocalizedStringResource = "New Search in Vane"
    static let description = IntentDescription("Opens Vane with a new search.")
    static let supportedModes: IntentModes = .foreground
    @MainActor func perform() async throws -> some IntentResult {
        AppModel.shared.handle(.search)
        return .result()
    }
}

struct OpenURLInVaneIntent: AppIntent {
    static let title: LocalizedStringResource = "Open URL in Vane"
    static let description = IntentDescription("Opens a web page in a new Vane tab.")
    static let supportedModes: IntentModes = .foreground
    @Parameter(title: "URL") var url: URL
    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$url) in Vane") }
    @MainActor func perform() async throws -> some IntentResult {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
            throw $url.needsValueError("Vane opens http and https links.")
        }
        AppModel.shared.handle(.open(url))
        return .result()
    }
}

struct VaneShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NewSearchIntent(), phrases: ["New search in \(.applicationName)", "Search with \(.applicationName)"],
                    shortTitle: "New Search", systemImageName: "magnifyingglass")
        AppShortcut(intent: OpenURLInVaneIntent(), phrases: ["Open a link in \(.applicationName)"],
                    shortTitle: "Open URL", systemImageName: "safari")
    }
}
