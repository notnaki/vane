import Foundation

/// Cold command-bar work that lives in VaneCommands, which vane cannot import;
/// `CommandsHooks.install()` there fills these at launch. Each runs after the user presses
/// Return, never per keystroke or per frame.
@MainActor package enum CommandsHooks {
    /// Instant Links' Shift+Return fetch: the top organic result for one query, or nil.
    /// nil (also the default) means `InstantLinks.targets` opens its results-page fallback.
    package static var topResult: @MainActor @Sendable (_ query: String, _ isPrivate: Bool, _ profileID: UUID,
                                                        _ session: URLSession?) async -> URL? = { _, _, _, _ in nil }
}
