import AppKit
import vane

/// The quit's persistence drain and its two "Keep Vane Open / Quit Without Saving"
/// questions, moved out of vane's AppLifecycle.swift. vane keeps the terminate state
/// machine (`applicationShouldTerminate`, `finishTermination`) and reaches this through
/// `QuitHooks`, once per quit, never per frame. Same order, same awaits.
@MainActor enum QuitPersistence {
    /// Every accepted write, in order, before AppKit is told the quit may go ahead. False
    /// when anything failed; the dirty recovery marker is then left in place.
    static func drain(discarding: Bool, passwordDeleteFailures: Int) async -> Bool {
        var succeeded = true
        await SyncHooks.suspendICloud()
        await ImportOperations.drain()
        await PendingSessionTransactions.drain()
        await ProfileManager.shared.waitForTransactions()
        await Library.waitForMoves()
        do { try await EaselStore.drainAllPendingWrites(directory: Store.directory) } catch { succeeded = false }
        do { try await Store.flushAllPendingWrites() } catch { succeeded = false }
        do { try await EaselStore.flushAll(directory: Store.directory) } catch { succeeded = false }
        // An undoable delete still on its toast is accepted intent: run it now, and
        // treat a failure like any other unsaved change rather than quitting silently.
        if !(await PasswordsHooks.finishPendingDeletionForQuit(passwordDeleteFailures)) { succeeded = false }
        // Not a loss: someone else's copy of the app can't take an icon, and each quit warned of it.
        _ = await AppIcon.flushPersistence()
        await PerformanceLog.shared.saveNow()
        await SyncHooks.finishICloud()
        await UpdaterHooks.markHealthyLaunch()
        if succeeded && !discarding {
            if !(await Crash.markCleanAsync()) { succeeded = false }
        } else {
            // Even explicit discard waits for accepted workers so process exit cannot
            // interrupt a generation or bundle replacement halfway through publication.
            if !Session.enqueueSave() { succeeded = false }
            if !(await Session.flushPersistence()) { succeeded = false }
        }
        // Late navigation completions can enqueue Store work while workers are
        // awaited. Drain again, and inspect/reply in the same MainActor turn.
        for _ in 0..<3 where Store.hasUnflushedWrites {
            do { try await Store.flushAllPendingWrites() } catch { succeeded = false; break }
        }
        if Store.hasUnflushedWrites || ImportOperations.hasPendingOperations || Passwords.hasPendingOperations { succeeded = false }
        if !succeeded { _ = await Crash.markDirtyAsync() }
        return succeeded
    }

    /// True when the user chose Quit Without Saving.
    static func askDiscard(_ message: String, _ detail: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: "Keep Vane Open")
        alert.addButton(withTitle: "Quit Without Saving")
        alert.buttons.last?.hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

extension QuitHooks {
    /// Called once at launch (and by the test bundle) from `installFeatures()`.
    @MainActor package static func install() {
        drain = { await QuitPersistence.drain(discarding: $0, passwordDeleteFailures: $1) }
        askDiscard = { QuitPersistence.askDiscard($0, $1) }
    }
}
