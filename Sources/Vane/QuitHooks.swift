import Foundation

/// The quit's persistence drain and its "Keep Vane Open / Quit Without Saving" questions
/// live in VaneTools (`QuitPersistence`), which vane cannot import; `QuitHooks.install()`
/// there fills these at launch. Once per quit, never per frame. The defaults refuse: a
/// failed drain and "Keep Vane Open", so nothing quits unsaved without the feature.
@MainActor package enum QuitHooks {
    /// True when every accepted write landed (`discarding`: the user already chose to
    /// quit without saving the profiles; the session is still flushed).
    package static var drain: @MainActor (_ discarding: Bool, _ passwordDeleteFailures: Int) async -> Bool
        = { _, _ in false }
    /// True when the user chose Quit Without Saving.
    package static var askDiscard: (_ message: String, _ detail: String) -> Bool = { _, _ in false }
}
