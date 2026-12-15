import Foundation

/// The Library's cold work lives in VaneLibrary, which vane cannot import;
/// `LibraryHooks.install()` there fills these at launch. Each runs on a user action (a drop,
/// the Move to Space menu) or off `Suspension`'s once-a-minute timer, never per frame.
@MainActor package enum LibraryHooks {
    /// `Library.moveAsync`: move a page between two Spaces' cards.
    package static var moveAsync: (_ url: URL, _ source: UUID, _ target: UUID, _ pinned: Bool,
                                   _ profile: UUID, _ occurrence: LibraryOccurrence?) async -> Void = { _, _, _, _, _, _ in }
    /// `Archive.sweep`: auto-archive one window's idle Today tabs.
    package static var archiveIdleToday: (_ store: TabStore, _ now: Date, _ after: TimeInterval) -> Void = { _, _, _ in }
}
