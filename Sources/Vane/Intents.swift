import AppIntents
import Foundation

/// Shortcuts, Siri and Spotlight actions. Each one opens Vane and goes through the same
/// routes as the menus: ⌘T, a tab in the front window, Little Vane, the Spaces menu.
/// `make-app.sh` extracts this file's metadata into Contents/Resources/Metadata.appintents;
/// without that the system does not see these types at all.
struct NewSearchIntent: AppIntent {
    static let title: LocalizedStringResource = "New Search in Vane"
    static let description = IntentDescription("Opens Vane with a new search.")
    static let supportedModes: IntentModes = .foreground
    @MainActor func perform() async throws -> some IntentResult {
        AppLifecycle.shared.afterBootstrap {
            // ⌘T, and a window for it to land in when none is open: a new window comes up
            // with its search bar already over it.
            if let store = Windows.current { VaneIntents.reveal(store).newTab(nil) } else { Windows.open() }
        }
        return .result()
    }
}

struct OpenURLInVaneIntent: AppIntent {
    static let title: LocalizedStringResource = "Open URL in Vane"
    static let description = IntentDescription("Opens a web page in a new tab in the current Space.")
    static let supportedModes: IntentModes = .foreground
    @Parameter(title: "URL") var url: URL
    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$url) in Vane") }
    @MainActor func perform() async throws -> some IntentResult {
        let url = try VaneIntents.webURL($url)
        AppLifecycle.shared.afterBootstrap {
            // Never a Private Window: it has no Space and throws the page away.
            // A private window in front still leaves the ordinary one behind it, as for links.
            if let store = VaneIntents.ordinaryWindow { VaneIntents.reveal(store).newTab(url) } else { Windows.open(urls: [url]) }
        }
        return .result()
    }
}

struct OpenInLittleVaneIntent: AppIntent {
    static let title: LocalizedStringResource = "Open in Little Vane"
    static let description = IntentDescription("Opens a web page in a Little Vane window.")
    static let supportedModes: IntentModes = .foreground
    @Parameter(title: "URL") var url: URL
    static var parameterSummary: some ParameterSummary { Summary("Open \(\.$url) in Little Vane") }
    @MainActor func perform() async throws -> some IntentResult {
        let url = try VaneIntents.webURL($url)
        AppLifecycle.shared.afterBootstrap { LittleArc.open(url) }
        return .result()
    }
}

struct SwitchSpaceIntent: AppIntent {
    static let title: LocalizedStringResource = "Switch to Space"
    static let description = IntentDescription("Shows a Space in the front Vane window.")
    static let supportedModes: IntentModes = .foreground
    @Parameter(title: "Space") var space: SpaceEntity
    static var parameterSummary: some ParameterSummary { Summary("Switch to \(\.$space)") }
    @MainActor func perform() async throws -> some IntentResult {
        let id = space.id
        AppLifecycle.shared.afterBootstrap {
            // Read again here: the Space may have been deleted since Shortcuts listed it.
            guard let space = ProfileManager.shared.allSpaces.first(where: { $0.id == id }) else { return }
            // The Spaces menu's route; a Space of another profile moves the window there.
            if let store = VaneIntents.ordinaryWindow { VaneIntents.reveal(store).selectSpace(space) }
            else { Windows.open(space: space) }
        }
        return .result()
    }
}

struct SpaceEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Space"
    static let defaultQuery = SpaceQuery()
    let id: UUID
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct SpaceQuery: EntityStringQuery {
    @MainActor func entities(for identifiers: [UUID]) async throws -> [SpaceEntity] {
        await VaneIntents.spaces().filter { identifiers.contains($0.id) }
    }
    @MainActor func entities(matching string: String) async throws -> [SpaceEntity] {
        VaneIntents.matching(string, in: await VaneIntents.spaces())
    }
    @MainActor func suggestedEntities() async throws -> [SpaceEntity] { await VaneIntents.spaces() }
}

@MainActor enum VaneIntents {
    /// The front ordinary window, never a Private Window (no Space, throws the page away):
    /// `LinkRouting.openReady`'s choice.
    static var ordinaryWindow: TabStore? {
        Windows.main.flatMap { $0.isPrivate ? nil : $0 } ?? Windows.current(in: ProfileManager.activeProfileID)
    }

    /// `shown` raises only while Vane already has a key window; from Shortcuts it has none,
    /// and activating the app leaves a minimised window in the Dock with the new tab in it.
    static func reveal(_ store: TabStore) -> TabStore {
        if store.window?.isMiniaturized == true { store.window?.deminiaturize(nil) }
        return store.shown
    }

    /// Shortcuts input is another app's input: only real page loads, as on iOS. Stricter
    /// than `URLHandling.normalize`, which also takes the files Finder hands over.
    static func webURL(_ parameter: IntentParameter<URL>) throws -> URL {
        let url = parameter.wrappedValue
        guard isWeb(url) else { throw parameter.needsValueError("Vane opens http and https links.") }
        return url
    }

    nonisolated static func isWeb(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false
    }

    /// The strip, in its order: what the Spaces menu lists. Read after launch recovery, which
    /// must finish before anything opens a profile.
    static func spaces() async -> [SpaceEntity] {
        await withCheckedContinuation { done in
            AppLifecycle.shared.afterBootstrap {
                done.resume(returning: ProfileManager.shared.allSpaces.map { SpaceEntity(id: $0.id, name: $0.name) })
            }
        }
    }

    /// The answer to "Which Space?": names containing it, case- and accent-insensitive.
    nonisolated static func matching(_ string: String, in spaces: [SpaceEntity]) -> [SpaceEntity] {
        let query = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return spaces }
        return spaces.filter { $0.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
}

struct VaneShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: NewSearchIntent(), phrases: ["New search in \(.applicationName)", "Search with \(.applicationName)"],
                    shortTitle: "New Search", systemImageName: "magnifyingglass")
        AppShortcut(intent: OpenURLInVaneIntent(), phrases: ["Open a link in \(.applicationName)"],
                    shortTitle: "Open URL", systemImageName: "safari")
        AppShortcut(intent: OpenInLittleVaneIntent(), phrases: ["Open a link in Little \(.applicationName)"],
                    shortTitle: "Open in Little Vane", systemImageName: "macwindow")
        AppShortcut(intent: SwitchSpaceIntent(), phrases: ["Switch Space in \(.applicationName)"],
                    shortTitle: "Switch Space", systemImageName: "square.stack")
    }
}
