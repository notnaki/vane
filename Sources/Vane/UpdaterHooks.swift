/// Hooks into VaneUpdater (Sources/VaneUpdater), filled by `Updater.install()`; see docs/agents/modules.md.
import Foundation

@MainActor package enum UpdaterHooks {
    package static var reschedule: () -> Void = {}
    package static var channelChanged: () -> Void = {}
    package static var check: (_ silent: Bool) -> Void = { _ in }
    package static var quitCancelled: () -> Void = {}
    /// Without an updater nothing has to be relaunched, so the quit goes ahead.
    package static var relaunchForQuit: () async -> Bool = { true }
    package static var markHealthyLaunch: () async -> Void = {}
    package static var releaseCheck: () -> [(String, Bool)] = { [] }
    package static var bundleReplacementCheck: () -> [(String, Bool)] = { [] }

    /// The real home directory. `NSHomeDirectory()` is the container's, which has an
    /// Applications folder of its own that nobody's apps are in.
    nonisolated package static var realHome: String {
        getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
    }
}
