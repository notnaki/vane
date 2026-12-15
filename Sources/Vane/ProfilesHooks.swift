// Hooks the VaneProfiles module fills (`ProfilesHooks.install()`); see docs/agents/modules.md.
import Foundation

@MainActor package enum ProfilesHooks {
    /// Removes a deleted profile's data once `ProfileManager.delete` has taken it off the list.
    package static var removeData: (ProfileManager, UUID) -> Void = { _, _ in }
    /// The same for `ProfileManager.deleteAsync`.
    package static var removeDataAsync: (ProfileManager, UUID) async -> Void = { _, _ in }
    /// `ProfileManager.moveSpace`: a Space moved to another profile (VaneProfiles' `SpaceTransfer`).
    package static var moveSpace: (ProfileManager, _ id: UUID, _ source: UUID, _ destination: UUID,
                                   UserDefaults) -> Space? = { _, _, _, _, _ in nil }
    /// The same for `ProfileManager.moveSpaceAsync`.
    package static var moveSpaceAsync: @MainActor (ProfileManager, _ id: UUID, _ source: UUID, _ destination: UUID,
                                        UserDefaults) async -> Space? = { _, _, _, _, _ in nil }
    /// The launch sweep of orphaned website data stores, keeping these profiles' stores.
    package static var sweepOrphanedDataStores: ([UUID]) -> Void = { _ in }
}
