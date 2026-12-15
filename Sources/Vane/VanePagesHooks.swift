// Hooks the VaneSettings module fills (`VanePagesHooks.install()`); see docs/agents/modules.md.
import SwiftUI

/// The vane://settings page's content lives in VaneSettings beside the panes it shows. The
/// tab's host (`VanePageHost`) builds it when the page mounts and again only when the
/// session, window, tab or split changes, never on a window update.
@MainActor package enum VanePagesHooks {
    /// The page for one tab (`VanePageView`).
    package static var page: (VanePageSession, TabStore) -> AnyView = { _, _ in AnyView(EmptyView()) }
}
