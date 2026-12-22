import Foundation
import WebKit
import vane
import VanePasswords

/// Everything a deleted profile leaves behind: its database, website data, passwords,
/// extensions' storage, per-profile preferences and files. `ProfileManager.delete` and
/// `deleteAsync` remove the profile from the list, then call this through `ProfilesHooks`.
@MainActor enum ProfileDataRemoval {
    static func remove(_ manager: ProfileManager, _ id: UUID) {
        if !manager.sandboxed {
            // Close the sqlite connection and drop the cached objects before the files go.
            Favicons.forget(id, retiring: true)
            Task { await ExtensionHost.removePersistentData(for: id) }
            ExtensionHost.forget(id)
            do { try ExtensionCodeStore.removeProfile(id, directory: manager.directory) }
            catch { NSLog("[vane] Could not remove deleted profile extension code: %@", error.localizedDescription) }
            Passwords.deleteAll(profileID: id)
            SitePermissions.resetAll(profileID: id)
            ProfileManager.removeArchivedPreferences(for: id)
            for key in ProfileManager.deletedProfileKeys {
                UserDefaults.vane.removeObject(forKey: ProfileManager.defaultsKey(key, id))
            }
            ProfileManager.forgetDownloadLocation(for: id)
            eraseWebsiteData(for: id)
        }

        let fm = FileManager.default
        let db = ProfileManager.dbURL(for: id, in: manager.directory).path
        for path in [db, db + "-wal", db + "-shm"] { try? fm.removeItem(atPath: path) }
        RecoverySnapshots.forget(profileID: id, in: manager.directory)
        Downloads.forget(id, in: manager.directory)
        EaselStore.forget(id, directory: manager.directory)
        do { try ReadingQueueStore.forget(profileID: id, directory: manager.directory) }
        catch { Toasts.show("Couldn’t remove offline articles", kind: .error, detail: error.localizedDescription) }
        if !manager.sandboxed {
            EaselWindow.forget(id)
            // Every recovery point holds this profile's history and Easels too.
            Task { await SyncHooks.forgetRecoveryPoints() }
        }
        TidyTitles.forget(id)
        ClosedTabs.forget(profileID: id)
        Zoom.forget(profile: id)
        SiteBoosts.forget(profile: id, deleting: true)
        CertificateTrust.forget(profile: id)
        ExternalApps.forgetAll(profileID: id)
        DevicesHooks.forgetAll(id)
        try? fm.removeItem(at: SpaceTemplateFile.url(profile: id, directory: manager.directory))
        try? fm.removeItem(at: ProfileManager.spacesURL(for: id, in: manager.directory))
        SnapshotPersistence.removeUnreadableCopies(of: ProfileManager.spacesURL(for: id, in: manager.directory))
    }

    static func removeAsync(_ manager: ProfileManager, _ id: UUID) async {
        if !manager.sandboxed {
            // Close the sqlite connection and drop the cached objects before the files go.
            await ProfileManager.forgetStoreAsync(id)
            await ExtensionHost.removePersistentData(for: id)
            do { try ExtensionCodeStore.removeProfile(id, directory: manager.directory) }
            catch { NSLog("[vane] Could not remove deleted profile extension code: %@", error.localizedDescription) }
            _ = try? await Passwords.perform { Passwords.deleteAll(profileID: id) }
            SitePermissions.resetAll(profileID: id)
            ProfileManager.removeArchivedPreferences(for: id)
            for key in ProfileManager.deletedProfileKeys {
                UserDefaults.vane.removeObject(forKey: ProfileManager.defaultsKey(key, id))
            }
            ProfileManager.forgetDownloadLocation(for: id)
            eraseWebsiteData(for: id)
        }

        let fm = FileManager.default
        let db = ProfileManager.dbURL(for: id, in: manager.directory).path
        for path in [db, db + "-wal", db + "-shm"] { try? fm.removeItem(atPath: path) }
        RecoverySnapshots.forget(profileID: id, in: manager.directory)
        Downloads.forget(id, in: manager.directory)
        await EaselStore.waitForRetirement(profileID: id, directory: manager.directory)
        if !manager.sandboxed {
            EaselWindow.forget(id)
            // Every recovery point holds this profile's history and Easels too.
            Task { await SyncHooks.forgetRecoveryPoints() }
        }
        TidyTitles.forget(id)
        ClosedTabs.forget(profileID: id)
        Zoom.forget(profile: id)
        SiteBoosts.forget(profile: id, deleting: true)
        CertificateTrust.forget(profile: id)
        ExternalApps.forgetAll(profileID: id)
        DevicesHooks.forgetAll(id)
        try? fm.removeItem(at: SpaceTemplateFile.url(profile: id, directory: manager.directory))
        try? fm.removeItem(at: ProfileManager.spacesURL(for: id, in: manager.directory))
        SnapshotPersistence.removeUnreadableCopies(of: ProfileManager.spacesURL(for: id, in: manager.directory))
    }

    /// Cookies, localStorage, IndexedDB, caches — everything WebKit keeps for a profile.
    ///
    /// Two things the original one-liner got wrong, both found by running the deletion path
    /// for the first time:
    ///
    ///  * `WKWebsiteDataStore.remove(forIdentifier:)` fails while any live instance for that
    ///    identifier is still around — and one always is, because deleting a profile does
    ///    not close its windows, and every tab's web view holds the store. The error came
    ///    back in a completion handler that was spelled `{ _ in }`, so the store, the
    ///    cookies and the site databases silently stayed on disk.
    ///  * the default profile was skipped entirely (`if id != defaultID`). It uses
    ///    `WKWebsiteDataStore.default()`, which has no identifier to remove, so deleting the
    ///    default profile erased its history and passwords and left every cookie behind.
    ///
    /// So: wipe the contents first, which always works and is the part the user actually
    /// cares about, then try to unregister the store, which only matters for the empty
    /// directory it leaves behind.
    ///
    /// The unregister step reliably fails in the launch that did the deleting —
    /// `WKWebSiteDataStore Code=1 "Data store is in use (by network process)"` — because
    /// WebKit's network process still has the store open. Nothing in-process makes it let
    /// go, so `ProfileManager.sweepOrphanedDataStores` finishes the job at the next launch, when nobody
    /// has opened it yet.
    ///
    /// A profile that never opened a page is skipped entirely, because `dataStore(for:)`
    /// *makes* the store it is asked for: erasing one that has nothing on disk would
    /// register an empty store on the way to emptying it, and that store is then an orphan
    /// for the next launch to sweep. Nothing registered is nothing to erase; the cached
    /// instance, if there is one, is dropped either way.
    static func eraseWebsiteData(for id: UUID) {
        // Only the normal installation's default profile uses `.default()`. A data-dir
        // instance always has its own named store, including its Personal profile.
        guard let storeID = ProfileManager.dataStoreIdentifier(for: id, dataDirectory: Store.overrideDirectory)
        else { return erase(for: id) }
        ProfileManager.registeredDataStores { registered in
            Task { @MainActor in
                guard registered.contains(storeID) else {
                    ProfileManager.releaseDataStore(for: id)
                    return
                }
                erase(for: id)
            }
        }
    }

    /// The erase itself, once the profile is known to have a store worth emptying.
    static func erase(for id: UUID) {
        let store = ProfileManager.dataStore(for: id)
        let storeID = ProfileManager.dataStoreIdentifier(for: id, dataDirectory: Store.overrideDirectory)
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
                         modifiedSince: .distantPast) {
            MainActor.assumeIsolated {
                ProfileManager.releaseDataStore(for: id)
                guard let storeID else { return }
                WKWebsiteDataStore.remove(forIdentifier: storeID) { error in
                    // Not fatal — the data is already gone — but never silent again.
                    if let error { NSLog("Vane: profile store %@ not unregistered: %@", id.uuidString, String(describing: error)) }
                }
            }
        }
    }
}
