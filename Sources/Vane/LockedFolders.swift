import AppKit
import Combine
import LocalAuthentication

/// The moments whoever authenticated may no longer be at the Mac: the screen locks, the
/// displays or the Mac sleep, or another user's session comes forward. Everything an
/// authentication opened closes on these. All of them arrive on the main thread.
package enum SessionLock {
    package static let screenIsLocked = Notification.Name("com.apple.screenIsLocked")

    /// The centers are injectable so a test never broadcasts a real screen lock.
    @MainActor package static func publisher(
        workspace: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributed: NotificationCenter = DistributedNotificationCenter.default()
    ) -> AnyPublisher<Notification, Never> {
        Publishers.MergeMany([
            workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification),
            workspace.publisher(for: NSWorkspace.willSleepNotification),
            workspace.publisher(for: NSWorkspace.screensDidSleepNotification),
            distributed.publisher(for: screenIsLocked),
        ]).eraseToAnyPublisher()
    }
}

/// Unlock grants are scoped to a profile and folder, live only in memory, and are shared
/// by all windows. Locking invalidates outstanding authentication replies as well.
@MainActor package final class FolderAuthentication {
    package struct Key: Hashable { let profile: UUID; let folder: UUID }
    package typealias Reply = @MainActor (Bool) -> Void
    package typealias Authenticator = @MainActor (String, @escaping Reply) -> LAContext?

    package static let shared = FolderAuthentication(observingSession: true)
    private var unlocked: Set<Key> = []
    private struct Pending {
        let token: UUID
        var context: LAContext?
        var replies: [Reply]
    }
    private var pending: [Key: Pending] = [:]
    private let authenticate: Authenticator
    let needsInlineAuthentication: Bool
    var inlineAvailable: @MainActor () -> Bool = {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }
    package var systemAuthenticator: Authenticator = FolderAuthentication.systemAuthentication
    private var session: AnyCancellable?

    init(observingSession: Bool = false,
         authenticate: Authenticator? = nil) {
        self.authenticate = authenticate ?? FolderAuthentication.systemAuthentication
        needsInlineAuthentication = authenticate == nil
        if observingSession {
            session = SessionLock.publisher().sink { [weak self] _ in self?.lockAll() }
        }
    }

    package static func systemAuthentication(_ reason: String, _ reply: @escaping Reply) -> LAContext? {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            reply(false)
            return nil
        }
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
            Task { @MainActor in reply(success) }
        }
        return context
    }

    package func grants(for profile: UUID) -> Set<UUID> {
        Set(unlocked.filter { $0.profile == profile }.map(\.folder))
    }

    package func unlock(_ folder: UUID, profile: UUID, reason: String,
                using override: Authenticator? = nil, then reply: @escaping Reply) {
        let key = Key(profile: profile, folder: folder)
        if unlocked.contains(key) { reply(true); return }
        if pending[key] != nil { pending[key]?.replies.append(reply); return }
        let token = UUID()
        pending[key] = Pending(token: token, replies: [reply])
        let context = (override ?? authenticate)(reason) { [weak self] success in
            guard let self, let request = pending[key], request.token == token else { return }
            pending[key] = nil
            if success { unlocked.insert(key); changed(profile, unlocking: true) }
            request.replies.forEach { $0(success) }
        }
        // A test authenticator or unavailable system policy may finish synchronously.
        if pending[key]?.token == token { pending[key]?.context = context }
    }

    package func lock(_ folder: UUID, profile: UUID) {
        let key = Key(profile: profile, folder: folder)
        unlocked.remove(key)
        let request = pending.removeValue(forKey: key)
        request?.context?.invalidate()
        changed(profile)
        request?.replies.forEach { $0(false) }
    }

    func lockAll() {
        unlocked.removeAll()
        let requests = Array(pending.values)
        pending.removeAll()
        requests.forEach { $0.context?.invalidate() }
        for profile in Set(TabStore.all.map(\.profileID)) { changed(profile) }
        requests.flatMap(\.replies).forEach { $0(false) }
    }

    private func changed(_ profile: UUID, unlocking: Bool = false) {
        let stores = TabStore.all.filter { $0.profileID == profile && $0.folderAuthentication === self }
        for store in stores { store.sidebarRowsProtectionRevoked.send() }
        // A grant publishes before its disclosure callback. Defer preview teardown
        // before that publication; revocation still invalidates protected surfaces now.
        if unlocking { stores.forEach { $0.postponeFolderPreparation() } }
        // All windows capture before the first one releases a shared live page.
        for store in stores { store.captureLockedFolderBackdrop() }
        for store in stores { store.enforceFolderLocks() }
    }
}

extension Pins {
    /// Outer protections must be satisfied before inner protections, including the row
    /// itself when it is a folder. A collapsed ordinary folder never blocks tab selection.
    package func lockedFolders(for row: String, unlocked: Set<UUID>) -> [Folder] {
        // Legacy disk readers address rows by URL and can act on every duplicate.
        // Any protected occurrence must therefore block that URL-addressed action.
        let path = entries.indices.filter { entries[$0].id == row }.flatMap { index in
            ancestors(of: index).reversed() + [entries[index].folder?.id].compactMap { $0 }
        }
        var seen = Set<UUID>()
        return path.compactMap { folder($0) }.filter {
            $0.requiresAuthentication == true && !unlocked.contains($0.id) && seen.insert($0.id).inserted
        }
    }
}

/// A sidebar unlock request is presented inside the page card, never in a Vane popup.
@MainActor package final class FolderUnlockRequest {
    let target: UUID
    var replies: [FolderAuthentication.Reply]
    init(target: UUID, reply: @escaping FolderAuthentication.Reply) {
        self.target = target
        self.replies = [reply]
    }
}

extension TabStore {
    package var usesInlineFolderUnlock: Bool {
        Prefs.folderUnlockMethod == .touchID && folderAuthentication.inlineAvailable()
    }

    var folderUnlockPage: Folder? {
        if let request = folderUnlockRequest,
           let shape = holder(of: request.target) {
            return lockedFolders(for: request.target.uuidString).first
                ?? self[keyPath: shape].folder(request.target)
        }
        return lockedPageFolder
    }

    package func cancelFolderUnlock() {
        guard let request = folderUnlockRequest else { return }
        folderUnlockRequest = nil
        for folder in lockedFolders(for: request.target.uuidString) {
            folderAuthentication.lock(folder.id, profile: profileID)
        }
        request.replies.forEach { $0(false) }
    }

    package func runFolderUnlock(using authenticate: @escaping FolderAuthentication.Authenticator,
                         then done: @escaping FolderAuthentication.Reply) {
        guard let request = folderUnlockRequest else { done(false); return }
        unlockFolder(request.target, using: authenticate) { [weak self] success in
            guard let self, folderUnlockRequest === request else { done(false); return }
            if success {
                Motion.list { folderUnlockRequest = nil }
                request.replies.forEach { $0(true) }
            }
            done(success)
        }
    }

    package var unlockedFolders: Set<UUID> { folderAuthentication.grants(for: profileID) }

    func lockedFolders(for row: String) -> [Folder] {
        for shape in [pins, todayShape] where shape.index(of: row) != nil {
            return shape.lockedFolders(for: row, unlocked: unlockedFolders)
        }
        for stash in stashes.values {
            for shape in [stash.pins, stash.todayShape] where shape.index(of: row) != nil {
                return shape.lockedFolders(for: row, unlocked: unlockedFolders)
            }
        }
        return []
    }

    private var folderAccess: FolderAccessIndex.Snapshot {
        let shapes = [pins, todayShape] + stashes.values.flatMap { [$0.pins, $0.todayShape] }
        return folderAccessIndex.resolve(in: shapes, unlocked: unlockedFolders)
    }

    /// Whether any row here is behind a lock right now. Cheap: the index is cached.
    var hasLockedRows: Bool { let access = folderAccess; return !access.blockedIDs.isEmpty || !access.canRejectUnblockedRows }

    func isFolderLocked(_ id: UUID) -> Bool { isTabLocked(id) }
    package func isTabLocked(_ id: UUID) -> Bool {
        let access = folderAccess
        if access.canRejectUnblockedRows, !access.blockedIDs.contains(id) { return false }
        // Keep the existing ancestor/reason semantics for malformed duplicate folder
        // identities. The bulk index may conservatively protect extra occurrences.
        return !lockedFolders(for: id.uuidString).isEmpty
    }

    /// In a Touch ID folder, even an unlocked one. Cheap: the index is cached.
    func isTabProtected(_ id: UUID) -> Bool {
        let access = folderProtectionIndex.resolve(in: [pins, todayShape], unlocked: [])
        return access.blockedIDs.contains(id) || !access.canRejectUnblockedRows
    }

    /// Whether a locked row among all this window's tabs matches: `isTabLocked` for each, with
    /// the index read once instead of rebuilt into a key for every tab.
    func hasLockedTab(where matches: (Tab) -> Bool) -> Bool {
        let access = folderAccess
        guard !access.canRejectUnblockedRows || !access.blockedIDs.isEmpty else { return false }
        return everyTab.contains { tab in
            if access.canRejectUnblockedRows, !access.blockedIDs.contains(tab.id) { return false }
            return matches(tab) && !lockedFolders(for: tab.id.uuidString).isEmpty
        }
    }

    /// A tab to select next, unless it sits behind a lock: selection never hands over to a
    /// lock screen when there is somewhere else to go.
    func unlocked(_ id: Tab.ID?) -> Tab.ID? { id.flatMap { isTabLocked($0) ? nil : $0 } }

    /// Folders a menu may name: a locked folder's own row is in the sidebar, but what is
    /// inside it is not, so a folder under a locked one stays out of Move to Folder.
    func menuFolders(in shape: Pins) -> [Folder] {
        shape.entries.compactMap(\.folder).filter { folder in
            !shape.lockedFolders(for: folder.id.uuidString, unlocked: unlockedFolders).contains { $0.id != folder.id }
        }
    }

    package var accessibleTabs: [Tab] {
        let blocked = folderAccess.blockedIDs
        guard !blocked.isEmpty else { return tabs }
        return tabs.filter { !blocked.contains($0.id) }
    }

    var lockedPageFolder: Folder? {
        guard let current else { return nil }
        let shown = splits.first { $0.contains(current) }?.tabs ?? [current]
        return shown.compactMap { lockedFolders(for: $0.uuidString).first }.first
    }

    /// Called before a locked page can wake or acquire a live presentation.
    package func unlockFolder(_ id: UUID, then done: @escaping FolderAuthentication.Reply = { _ in }) {
        unlockFolder(id, using: nil, then: done)
    }

    private func unlockFolder(_ id: UUID, using authenticate: FolderAuthentication.Authenticator?,
                              then done: @escaping FolderAuthentication.Reply) {
        guard let shape = holder(of: id), self[keyPath: shape].folder(id) != nil else {
            done(false); return
        }
        guard let blocked = lockedFolders(for: id.uuidString).first else { done(true); return }
        if authenticate == nil, folderAuthentication.needsInlineAuthentication {
            if !usesInlineFolderUnlock {
                if let request = folderUnlockRequest {
                    if request.target == id {
                        runFolderUnlock(using: folderAuthentication.systemAuthenticator, then: done)
                        return
                    }
                    cancelFolderUnlock()
                }
                unlockFolder(id, using: folderAuthentication.systemAuthenticator, then: done)
                return
            }
            if let request = folderUnlockRequest, request.target == id {
                request.replies.append(done)
            } else {
                cancelFolderUnlock()
                Motion.list { folderUnlockRequest = FolderUnlockRequest(target: id, reply: done) }
            }
            return
        }
        folderAuthentication.unlock(blocked.id, profile: profileID,
                                    reason: "Unlock the folder “\(blocked.name)”.", using: authenticate) { [weak self] success in
            guard let self, success, holder(of: id) != nil else { done(false); return }
            unlockFolder(id, using: authenticate, then: done)
        }
    }

    func lockFolder(_ id: UUID) {
        guard let shape = holder(of: id) else { return }
        // Revoke every window's retained rows before publishing the protected
        // definition. Shared-shape flushing precedes the authentication callback.
        for store in TabStore.all where store.profileID == profileID {
            store.sidebarRowsProtectionRevoked.send()
        }
        Motion.list {
            self[keyPath: shape].edit(folder: id) {
                $0.requiresAuthentication = true
                $0.collapsed = true
            }
        }
        SharedTabs.flush()
        let nested = self[keyPath: shape].entries.filter {
            guard let index = self[keyPath: shape].index(of: $0.id) else { return false }
            return self[keyPath: shape].ancestors(of: index).contains(id)
        }.compactMap(\.folder)
        for folder in nested { folderAuthentication.lock(folder.id, profile: profileID) }
        folderAuthentication.lock(id, profile: profileID)
        savePins()
        axAnnounce("Folder locked.")
    }

    func removeFolderLock(_ id: UUID) {
        // Removing a protection always requires a fresh system authentication, even if
        // the folder is currently open. Revoke the existing grant before asking again.
        guard let shape = holder(of: id), let folder = self[keyPath: shape].folder(id),
              folder.requiresAuthentication == true else { return }
        folderAuthentication.lock(id, profile: profileID)
        unlockFolder(id) { [weak self] success in
            guard let self, success, let currentShape = holder(of: id) else { return }
            Motion.list { self[keyPath: currentShape].edit(folder: id) { $0.requiresAuthentication = nil } }
            savePins()
            enforceFolderLocks()
        }
    }

    package func captureLockedFolderBackdrop() {
        if lockedPageFolder != nil, lockedFolderBackdrop == nil,
           let tab = tabs.first(where: { $0.id == current }) {
            lockedFolderBackdrop = LockedFolderBackdrop.capture(tab)
        }
    }

    /// Every tab change syncs, and the full pass republishes the whole store four or five
    /// times even when nothing is locked: about 200 chrome redraws and window layouts per
    /// tab opened. With no locked row and no backdrop up, only the cheap upkeep remains.
    func enforceFolderLocksAfterSync() {
        guard !hasLockedRows, lockedFolderBackdrop == nil else { return enforceFolderLocks() }
        var kept = selection
        kept.keep(tabs.map(\.id))
        if kept != selection { selection = kept }
        extensions.sync()
    }

    package func enforceFolderLocks() {
        sidebarPreviewInvalidated.send()
        objectWillChange.send()
        selection.keep(accessibleTabs.map(\.id))
        if lockedPageFolder != nil {
            captureLockedFolderBackdrop()
            findOpen = false
            palette = nil
        } else {
            lockedFolderBackdrop = nil
        }
        renamingTab = renamingTab.flatMap { isTabLocked($0) ? nil : $0 }
        spaceGesture.previews.removeAll()
        let blocked = everyTab.filter { isTabLocked($0.id) }
        if let peek = Peek.live, peek.parent === self,
           blocked.contains(where: { $0.id == peek.source }) { Peek.close(animated: false) }
        if !blocked.isEmpty, let window { MinimizedWindowIcon.protect(window) }
        for tab in blocked { tab.suspendForFolderLock() }
        if !blocked.isEmpty {
            // A sign-in or compose page a locked tab opened goes with it: windows and tabs.
            let roots = Set(blocked.map(\.id))
            let popups = everyTab.filter { $0.popupRoot.map(roots.contains) == true && !roots.contains($0.id) && !$0.stays }
            WebsitePopupWindow.close(openedBy: roots.union(popups.map(\.id)))
            for tab in popups { closedByScript(tab.id) }
        }
        extensions.sync()
        if lockedPageFolder == nil, let current { self.current = current }
        SharedTabs.refreshPresentation()
    }
}
