import AppKit
import WebKit
import VaneCore
import vane
import VanePasswords

/// Settings → "Erase Everything…": every profile, Space and tab, every saved password,
/// cookie and sign-in, history, bookmarks, extensions and settings, and then Vane starts
/// over. Behind a word the user has to type — a button alone is one mis-click from losing
/// everything, and "are you sure?" is answered by reflex.
@MainActor package enum EraseEverything {
    nonisolated static let word = "ERASE"

    /// Exactly the word, spaces forgiven. Case is not: "erase" is a word one types by
    /// accident, "ERASE" is a decision.
    nonisolated static func accepts(_ typed: String) -> Bool {
        typed.trimmingCharacters(in: .whitespaces) == word
    }

    package static func ask() {
        // After the Settings button's action returns: see `StyledAlert.runModal`.
        Task { askNow() }
    }

    private static func askNow() {
        let alert = StyledAlert()
        alert.alertStyle = .critical
        alert.messageText = "Erase everything and start Vane over?"
        alert.informativeText = "Every profile, Space and tab, every saved password, cookie and "
            + "sign-in, history, bookmarks, extensions and settings. Nothing brings it back. "
            + "Type \(word) to unlock the button."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = word
        field.setAccessibilityLabel("Type \(word) to unlock the button")
        alert.accessoryView = field
        let erase = alert.addButton(withTitle: "Erase Everything")
        erase.hasDestructiveAction = true
        erase.isEnabled = false
        alert.addButton(withTitle: "Cancel")
        // The button follows the field: it is only ever pressable while the word is in it,
        // so Return on an empty field does nothing rather than everything.
        let watcher = Watcher { erase.isEnabled = accepts(field.stringValue) }
        field.delegate = watcher
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn, accepts(field.stringValue) else { return }
        withExtendedLifetime(watcher) {}
        Task {
            do {
                try await wipe()
                relaunch()
                // `exit`, not `terminate`: termination saves would recreate erased files.
                exit(0)
            } catch let failure as LibraryPartlyErased {
                SyncHooks.setICloudHalted(true)  // holds even if the user turns iCloud back on
                // The data folder is half gone: autosave and iCloud would write a broken
                // library back (and sync its losses), so they stay stopped until relaunch.
                let alert = StyledAlert()
                alert.alertStyle = .critical
                alert.messageText = "Vane could not erase everything"
                alert.informativeText = failure.localizedDescription
                    + " Saving and iCloud sync are paused. Quit and reopen Vane, then try again."
                alert.runModal()
            } catch {
                // Failed before the data folder was touched (web data or Keychain): the
                // library is intact, so the writers stopped for the wipe start again.
                Crash.resumeAutosave()
                SyncHooks.resumeICloud()
                let failure = StyledAlert()
                failure.alertStyle = .critical
                failure.messageText = "Vane could not erase everything"
                failure.informativeText = "Some data may already have been removed. " + error.localizedDescription
                    + " Vane has not reset or restarted. Resolve the problem and try again."
                failure.runModal()
            }
        }
    }

    /// The data folder's removal failed partway; the library is no longer whole.
    struct LibraryPartlyErased: LocalizedError {
        let detail: String
        var errorDescription: String? { "Vane's data folder could not be deleted: \(detail)" }
    }

    /// Web data first — its removal is asynchronous and has to finish before the process
    /// goes — then the keychain, then the files and the preferences.
    static func wipe() async throws {
        // Writers that would put files back between the delete and `exit(0)` stop first:
        // the session autosave timer, and iCloud sync (waiting out a sync in flight, whose
        // journal and apply writes land in the data directory).
        Crash.stopAutosave()
        await SyncHooks.suspendICloud()
        FavouritePreviews.shared.preferencesChanged()
        let types = WKWebsiteDataStore.allWebsiteDataTypes().union(["_WKWebsiteDataTypeCredentials"])
        for id in ProfileManager.shared.profiles.map(\.id) {
            // Extensions' `storage.local`/`.sync` live in the extension controller's own
            // store, not the profile's website data, and a reinstalled extension gets the
            // same context identifier, so whatever stays here comes back with it.
            await ExtensionHost.removePersistentData(for: id)
            removeExtensionState(for: id)
            FavouritePreviews.shared.beginClearing(profileID: id)
            defer { FavouritePreviews.shared.endClearing(profileID: id) }
            await ProfileManager.dataStore(for: id).removeData(ofTypes: types, modifiedSince: .distantPast)
            if let sid = ProfileManager.dataStoreIdentifier(for: id, dataDirectory: Store.overrideDirectory) {
                try? await WKWebsiteDataStore.remove(forIdentifier: sid)
            }
        }
        await WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast)

        // Scoped erasure removes this instance's web passwords and dedicated native
        // integration tokens, including its default profile, without touching neighbours.
        guard try await Passwords.perform({ Passwords.deleteEverything() }) else {
            throw BackupError.storage("Passwords or sign-in credentials could not be deleted from Keychain.")
        }

        do { try FileManager.default.removeItem(at: Store.directory) }
        catch CocoaError.fileNoSuchFile {}
        catch {
            throw LibraryPartlyErased(detail: error.localizedDescription)
        }
        if let dir = Store.overrideDirectory {
            let suite = UserDefaults.suiteName(forDataDir: dir)
            UserDefaults.vane.removePersistentDomain(forName: suite)
        } else if let id = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: id)
        }
        UserDefaults.vane.synchronize()
    }

    /// What the controller keeps per extension beyond its storage (granted permissions,
    /// rule state) sits in WebKit's folder for this controller. Only this instance's
    /// controller folders go; `Default` only in this app's own WebKit folder.
    private static func removeExtensionState(for profileID: UUID) {
        guard profileID != Profile.incognito.id else { return }
        let identifier = ExtensionHost.controllerIdentifier(for: profileID, dataDirectory: Store.overrideDirectory)
        let library = URL.libraryDirectory.appendingPathComponent("WebKit")
        var roots = Bundle.main.bundleIdentifier.map { [library.appendingPathComponent($0)] } ?? []
        if identifier != nil { roots.append(library) }
        for root in roots {
            try? FileManager.default.removeItem(at: root.appendingPathComponent("WebExtensions")
                .appendingPathComponent(identifier?.uuidString ?? "Default"))
        }
    }

    /// The same detached shell `Updater.restart` uses: waits for this pid to go, then opens
    /// Vane again — by bundle id, not by path. A quarantined copy runs translocated, from a
    /// random path under /private/var; opening *that* path started a second Vane with its
    /// own Dock tile beside the real one. Whether it manages is not our problem any more.
    private static func relaunch() {
        func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let target = Bundle.main.bundleIdentifier.map { "-b " + quoted($0) } ?? quoted(Bundle.main.bundleURL.path)
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.1; done; "
            + "for i in 1 2 3; do /usr/bin/open \(target) && exit 0; sleep 1; done"]
        try? helper.run()
    }

    /// Says when a type-to-confirm field changes, so its button can follow.
    final class Watcher: NSObject, NSTextFieldDelegate {
        let changed: () -> Void
        init(_ changed: @escaping () -> Void) { self.changed = changed }
        func controlTextDidChange(_ note: Notification) { changed() }
    }

    package static func check() -> [(String, Bool)] {
        [
            ("the word unlocks it", accepts("ERASE")),
            ("stray spaces are forgiven", accepts("  ERASE ")),
            ("lower case is not the word", !accepts("erase")),
            ("nothing is not the word", !accepts("")),
            ("more than the word is not the word", !accepts("ERASE EVERYTHING")),
        ]
    }
}
