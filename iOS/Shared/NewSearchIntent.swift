import AppIntents

/// In the app and the widget extension both: a control on a device can't open a `vane://` link
/// (`OpenURLIntent` takes universal links only), but an intent the app has too runs in the app.
struct NewSearchIntent: AppIntent {
    static let title: LocalizedStringResource = "New Search in Vane"
    static let description = IntentDescription("Opens Vane with a new search.")
    static let supportedModes: IntentModes = .foreground
    @MainActor func perform() async throws -> some IntentResult {
        #if !VANE_WIDGETS
        AppModel.shared.handle(.search)
        #endif
        return .result()
    }
}
