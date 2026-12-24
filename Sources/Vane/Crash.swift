import AppKit

/// A dirty marker detects unclean exits, including force quit. Saved originals are
/// preserved before restoration; pages from an unclean launch load fresh URLs when shown.
/// No unsafe signal handlers: the periodic snapshot bounds unsaved changes to 30 seconds
/// when storage is working. A missing/unwritable marker cannot safely begin a session.
@MainActor package enum Crash {

    /// Pointed at a temp directory under `check()`; nil means the real Store directory.
    package static var directory: URL?
    package static var marker: URL {
        (directory ?? Store.directory).appendingPathComponent("running")
    }

    /// 30 seconds. Long enough that it is nothing next to what a browser writes anyway
    /// (a few hundred bytes of urls, once), short enough that the worst case is losing the
    /// last half-minute of tab changes. Crucially it is *time*-based, not navigation-based:
    /// a redirect-heavy site can fire twenty navigations a second and still cost one write.
    package static let interval: TimeInterval = 30

    package static var timer: Timer?
    private static var windowOrderObserver: (any NSObjectProtocol)?
    package static var lastSave: Date = .distantPast
    package static var crashed = false

    /// True when the previous run did not shut down cleanly. Fixed at `begin()`, so it
    /// keeps answering the same way for the rest of the launch.
    package static var didCrashLastLaunch: Bool { crashed }

    /// The save itself, behind a variable so `check()` can count calls without writing to
    /// the user's real session.json.
    package static var write: () -> Bool = { Session.save() }

    /// Call before restoring anything — the marker has to be read before it is rewritten.
    @discardableResult
    package static func begin(now: Date = .now) -> Bool {
        timer?.invalidate()
        timer = nil
        crashed = FileManager.default.fileExists(atPath: marker.path)
        do {
            if crashed { try RecoverySnapshots.preserveLaunch(in: marker.deletingLastPathComponent()) }
        } catch {
            NSLog("Vane: cannot preserve session recovery originals: %@", error.localizedDescription)
            return false
        }
        guard SnapshotPersistence.write(Data(), to: marker) else { return false }
        lastSave = now
        // Window order decides which window restores in front; it publishes nothing.
        if windowOrderObserver == nil {
            windowOrderObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeMainNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { Session.dirty = true }
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            // Nobody waits for an autosave, so its writes stay out of the way.
            Task(priority: .utility) { @MainActor in _ = await autosavePersisted() }
        }
        timer?.tolerance = interval / 10
        return true
    }

    /// Normal termination. Save once more, then clear the marker so the next launch knows
    /// this one ended on purpose.
    package static func markClean() {
        timer?.invalidate()
        timer = nil
        // A clean exit with an incomplete snapshot still needs recovery next launch.
        guard write() else { return }
        try? FileManager.default.removeItem(at: marker)
    }

    /// Throttled: returns false when it was called again too soon. The timer alone would
    /// be enough, but going through here means any other caller (a future "save on tab
    /// close") can't turn the session file into a write amplifier.
    @discardableResult
    package static func autosave(now: Date = .now) -> Bool {
        // A clock set back counts as due: otherwise saves stop until it catches up.
        guard now < lastSave || now.timeIntervalSince(lastSave) >= interval else { return false }
        guard write() else { return false }
        lastSave = now
        return true
    }

    private static var saving = false

    /// Timer saves capture native values on MainActor and await worker IO without
    /// occupying it. A failed write remains dirty and can be retried next interval.
    @discardableResult
    static func autosavePersisted(now: Date = .now) async -> Bool {
        // Slack equal to the timer's tolerance, so a late fire never skips the next cycle.
        guard !saving, now < lastSave || now.timeIntervalSince(lastSave) >= interval - interval / 10 else { return false }
        // Nothing published since the last save: skip serialising every tab's
        // interactionState. Scroll offsets change without a publish, so a full save
        // still runs at least every `cleanSavesSkipped + 1` intervals (5 min).
        if !Session.dirty, cleanSkips < cleanSavesSkipped { cleanSkips += 1; return false }
        saving = true
        defer { saving = false }
        cleanSkips = 0
        guard Session.enqueueSave() else { Session.dirty = true; return false }
        // Cleared after the (synchronous, main-actor) capture, so a publish the capture
        // itself causes does not re-mark it, and before the await, so a change while the
        // write is in flight does.
        Session.dirty = false
        guard await Session.flushPersistence() else { Session.dirty = true; return false }
        lastSave = now
        return true
    }

    private static let cleanSavesSkipped = 9
    private static var cleanSkips = 0

    package static func stopAutosave() { timer?.invalidate(); timer = nil }
    package static func resumeAutosave() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { _ in
            Task(priority: .utility) { @MainActor in _ = await autosavePersisted() }
        }
        timer?.tolerance = interval / 10
    }

    package static func markDirtyAsync() async -> Bool {
        let marker = marker
        return await SessionPersistence.shared.perform { SnapshotPersistence.write(Data(), to: marker) }
    }

    /// A clean marker is published only after every accepted session/Boost write has
    /// completed. Failure keeps the marker and original recovery generations intact.
    package static func markCleanAsync() async -> Bool {
        stopAutosave()
        guard Session.enqueueSave(), await Session.flushPersistence() else { return false }
        let marker = marker
        return await SessionPersistence.shared.perform {
            do {
                try FileManager.default.removeItem(at: marker)
                return true
            } catch CocoaError.fileNoSuchFile { return true }
            catch { NSLog("Vane: could not clear session marker: %@", error.localizedDescription); return false }
        }
    }

    /// Stands in for `Session.restore()` in main.swift. On a clean launch it *is*
    /// `Session.restore()` — the alert only exists on the crash path, so the normal
    /// restore is untouched.
    @discardableResult
    package static func offerRestore() -> Bool {
        guard crashed else { return Session.restore() }
        // Settings › General decides; the alert is only for whoever asked to be asked.
        switch Prefs.afterCrash {
        case "fresh": return false
        case "ask": break
        default: return Session.restore()
        }
        let alert = StyledAlert()
        alert.symbol = "arrow.counterclockwise"
        alert.messageText = "Vane quit unexpectedly the last time it was open."
        alert.informativeText = "Reopen the saved windows and tabs? Pages load when shown, without resubmitting saved forms. Unsaved form input may be lost."
        alert.addButton(withTitle: "Reopen Tabs")   // default: the user's work is the safe choice here
        alert.addButton(withTitle: "Start Fresh")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        return Session.restore()
    }
}
