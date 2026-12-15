import Foundation

/// Rule compilation, filter-list import and the private exception cache live in
/// VaneBlocker, which vane cannot import; `BlockerHooks.install()` there fills these at
/// launch. Tab creation never calls them: `Blocker.apply` reads the lists already compiled.
/// All are settings changes, menu commands, launch and private-session teardown.
@MainActor package enum BlockerHooks {
    package static var refresh: (_ completion: (() -> Void)?) -> Void = { $0?() }
    package static var chooseAndAddList: () -> Void = {}
    package static var closePrivateRules: () -> Void = {}
    package static var hasPrivateRules: () -> Bool = { false }
}
