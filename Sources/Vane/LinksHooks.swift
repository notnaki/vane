import SwiftUI

/// Routing a link from another app (Air Traffic rules, Little Vane, a tab) and Little
/// Vane's "Open in ▸" hand-off live in VaneLinks, which vane cannot import;
/// `LinksHooks.install()` there fills these at launch. Once per external open, click or
/// ⌘O, never per frame.
@MainActor package enum LinksHooks {
    /// A batch of urls from another app, after bootstrap. Without VaneLinks nothing opens.
    package static var openURLs: (_ urls: [URL]) -> Void = { _ in }
    /// Hand a Little Vane's page to `space` (nil: the private window it names) and close it.
    package static var moveLittle: (_ store: TabStore, _ space: Space?) -> Void = { _, _ in }
    /// The Little Vane's "Open in" menu of Spaces, under its button.
    package static var pickSpace: (_ store: TabStore) -> Void = { _ in }
    /// "Open “Zoom”?", the sheet a link to another app puts up — built only while shown.
    /// Without VaneLinks the sheet is empty; its Escape-less blank still cannot open the app.
    package static var externalAppCard: (_ prompt: ExternalApps.Prompt,
                                         _ answer: @escaping (ExternalApps.Answer) -> Void) -> AnyView
        = { _, _ in AnyView(EmptyView()) }
}
