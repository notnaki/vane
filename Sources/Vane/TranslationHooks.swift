import Translation

/// Translate Page's engine lives in VaneTranslation, which vane cannot import;
/// `TranslationHooks.install()` there fills these at launch. `PageTranslation`'s state and
/// the views reading it (`TranslateOffer`, `PageTranslationHost`) stay in vane. All of these
/// are user actions, a finished page load, or the session task, never per frame.
@MainActor package enum TranslationHooks {
    package static var toggle: (_ tab: Tab?, _ store: TabStore?, _ automatic: Bool) -> Void = { _, _, _ in }
    package static var offer: (Tab) -> Void = { _ in }
    package static var answer: (PageTranslation.Offer, PageTranslation.Answer, Tab, TabStore?) -> Void = { _, _, _, _ in }
    /// Called from `.translationTask` off the main actor, so the session never crosses to it.
    nonisolated(unsafe) package static var run: @Sendable (TranslationSession, ObjectIdentifier) async -> Void = { _, _ in }
}
