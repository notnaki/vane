import SwiftUI

/// iCloud sync and backups live in VaneSync, which vane cannot import; `SyncHooks.install()`
/// there fills these at launch. All are user actions or quit/erase paths, never per frame.
@MainActor package enum SyncHooks {
    package static var clearHistory: (_ store: Store, _ since: Date?) async throws -> Void = { _, _ in }
    package static var forgetRecoveryPoints: () async -> Void = {}
    package static var setICloudHalted: (Bool) -> Void = { _ in }
    package static var quiesceICloud: () -> Void = {}
    package static var suspendICloud: () async -> Void = {}
    package static var finishICloud: () async -> Bool = { true }
    package static var requestSync: () -> Void = {}
    package static var resumeICloud: () -> Void = {}
    package static var iCloudPane: () -> AnyView = { AnyView(EmptyView()) }
    package static var backupPane: () -> AnyView = { AnyView(EmptyView()) }
    /// `ProfileManager.ensureICloudProfile` (VaneSync's `ProfileICloud`). Background sync only.
    package static var ensureICloudProfile: (ProfileManager, UUID) throws -> Void = { _, _ in throw CocoaError(.fileWriteUnknown) }
}
