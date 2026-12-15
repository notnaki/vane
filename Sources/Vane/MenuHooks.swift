import SwiftUI

/// The menu bar and the tab organizer live in VaneMenu, which vane cannot import;
/// `MenuHooks.install()` there fills these at launch. Both are user actions or state changes
/// that move a checkmark, never per frame. The key-equivalent path (`ShortcutMenu`, `Act`)
/// stays in vane and crosses no hook.
@MainActor package enum MenuHooks {
    package static var rebuild: () -> Void = {}
    package static var organizationSheet: (_ store: TabStore) -> AnyView = { _ in AnyView(EmptyView()) }
}
