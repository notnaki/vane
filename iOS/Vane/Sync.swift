import UIKit

/// The Mac's `ICloudController.performSync`, minus Keychain secrets, extensions and removal UI.
/// The journal, transport and conflict rules are the Mac's own files.
@MainActor @Observable final class Sync {
    private(set) var status = "iCloud sync is off"
    private(set) var busy = false
    private(set) var lastSuccess: Date?
    /// Why nothing has synced since Vane opened, once a try has ended without success.
    var problem: String? {
        guard enabled, !busy, lastSuccess == nil, status != "Waiting to sync", status != "Downloading from iCloud…" else { return nil }
        return status
    }
    let available: Bool
    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "icloud.enabled")
            status = enabled ? "Waiting to sync" : "iCloud sync is off"
            // As on the Mac: an exchange on its way stops here, and what it had not sent stays.
            if enabled { Task { await run() } } else { transport.revoke() }
        }
    }
    private let library: Library
    private let transport = ICloudKitTransport(removalDirectory: Store.directory, removalStorage: BackupIO.self)
    private var journal: ICloudJournal?
    private var again = false
    /// As on the Mac: the journal as a round that applied all of it left it. A round that finds
    /// it the same, and is sent nothing, has nothing to do here.
    private var settled: (revision: UUID, enabled: Set<ICloudCategory>, at: Date)?
    private var debounce: Task<Void, Never>?

    init(library: Library) {
        self.library = library
        enabled = UserDefaults.standard.bool(forKey: "icloud.enabled")
        switch ICloudKitTransport.capability() {
        case .success: available = true
        case .failure(let error): available = false; status = error.localizedDescription
        }
        if available && enabled { status = "Waiting to sync" }
    }

    /// Coalesces a burst of local edits into one exchange, two seconds after the first of them:
    /// a steady run of edits must not hold it back for as long as it lasts.
    func soon() {
        guard debounce == nil else { return }
        debounce = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            debounce = nil
            await run()
        }
    }

    /// Leaving the app: edits still waiting (or on their way) go now, in the time iOS allows
    /// for that, rather than when Vane is next opened.
    func finishInBackground() {
        guard enabled, available, debounce != nil || busy else { return }
        debounce?.cancel(); debounce = nil
        endBackground()
        let mine = UIApplication.shared.beginBackgroundTask { [weak self] in self?.endBackground() }
        background = mine
        Task { _ = await runFresh(); if background == mine { endBackground() } }
    }
    private var background = UIBackgroundTaskIdentifier.invalid
    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }

    /// Every record iCloud has exchanged with this phone, live or deleted. One of these that
    /// the library no longer holds was deleted here, so an import must not bring it back.
    func knownKeys() async throws -> Set<String> {
        let directory = Store.directory, device = library.deviceID
        var journal = journal
        if journal == nil, FileManager.default.fileExists(atPath: directory.appending(path: "icloud-journal.json").path) {
            journal = try await Task.detached { try ICloudJournal(directory: directory, deviceID: device) }.value
        }
        guard let journal else { return [] }
        let all = Set(ICloudCategory.allCases)
        return Set((await journal.items(enabled: all) + journal.deleted(enabled: all)).map(\.key))
    }

    /// Drops every synced history record from this phone's journal without recording a
    /// deletion, for Clear History while history sync is off. The journal remembers what it
    /// last saw in the library; clearing the records without this would make the next sync
    /// with history on read their absence as "deleted here" and remove them from every
    /// other device. Forgotten instead, they stay in iCloud and on the other devices, and
    /// this phone simply no longer holds a copy. Runs as an exchange of its own, so no sync
    /// can read the journal half-way. False when the journal could not be changed, in which
    /// case the library must keep its records too.
    func forgetHistoryHere() async -> Bool {
        while busy { try? await Task.sleep(for: .milliseconds(200)) }
        busy = true
        defer { busy = false; if again { again = false; Task { await run() } } }
        let directory = Store.directory, device = library.deviceID
        do {
            if journal == nil {
                // No journal yet means nothing was ever synced, so there is nothing to forget.
                guard FileManager.default.fileExists(atPath: directory.appending(path: "icloud-journal.json").path) else { return true }
                journal = try await Task.detached { try ICloudJournal(directory: directory, deviceID: device) }.value
            }
            try await journal?.reset([.history])
            return true
        } catch {
            return false
        }
    }

    /// A complete exchange that starts now: waits out one already running, then runs. True when it succeeded.
    func runFresh() async -> Bool {
        // ponytail: polls the busy flag; a continuation list if this ever needs to be instant.
        // A library that comes in parts takes one exchange per part: all of them, not the first.
        repeat {
            while busy { try? await Task.sleep(for: .milliseconds(200)) }
            await run()
        } while status == "Downloading from iCloud…"
        return status == "Up to date"
    }

    /// The Sync Now button: applies everything again, as on the Mac.
    func syncEverything() async { settled = nil; await run() }

    func run() async {
        guard enabled, available else { return }
        guard !busy else { again = true; return }
        busy = true
        defer {
            busy = false
            if !self.enabled { status = "iCloud sync is off" }
            if again { again = false; Task { await run() } }
        }
        let enabled = library.categories
        do {
            status = "Checking iCloud…"
            if journal == nil {
                let directory = Store.directory, device = library.deviceID
                journal = try await Task.detached { try ICloudJournal(directory: directory, deviceID: device) }.value
            }
            let journal = journal!
            if await journal.deviceID != library.deviceID { try await journal.adopt(device: library.deviceID) }
            if try await transport.hasPendingRemovals() { status = "Finish removing iCloud data on your Mac first"; return }
            let account = try await transport.account()
            // A different Apple Account never receives the previous account's library,
            // nor the categories switched off just now: they could be switched on again later.
            if await journal.resets(for: account) { library.dropSynced(Set(ICloudCategory.allCases)) }
            try await journal.bindAccount(account, allowMerge: true)
            if library.lost { library.restore(await journal.items(enabled: Set(ICloudCategory.allCases))) }
            // As on the Mac: a phone new to this account takes in what is there, then sends.
            let joining = await journal.joining(enabled), new = !(await journal.joined)
            try await journal.capture(try await library.capture(enabled), enabled: enabled)
            try await journal.mergeFences(try await transport.exchangeFences(await journal.deletionFences()), joining: new)
            status = "Syncing…"
            let refetches = await journal.refetches, waiting = await journal.pending(enabled: enabled).count
            let pending = await journal.outgoing(enabled: enabled.subtracting(joining))
            let result = try await transport.exchange(
                pending: pending, enabled: enabled,
                state: await journal.engineState, epochs: await journal.epochs,
                persistState: { data in try await journal.setEngineState(data, expectedAccount: account, refetches: refetches) })
            guard try await transport.account() == account else { throw ICloudFailure.accountChanged }
            guard self.enabled else { throw CancellationError() }
            if !result.reset.isEmpty {
                // Removed from iCloud on a Mac: drop the copies here rather than upload them again.
                try await journal.reset(result.reset)
                try await journal.setEpochs(result.epochs)
                library.dropSynced(result.reset)
                status = "iCloud data was removed on another device"
                return
            }
            // Every return to the app comes here: not the whole library again when nothing is new.
            // Once an hour all the same, as on the Mac.
            let revision = await journal.revision
            let idle = settled.map { $0.revision == revision && $0.enabled == enabled && abs($0.at.timeIntervalSinceNow) < 3600 } == true
                && result.received.isEmpty && result.acknowledged.isEmpty && result.complete && joining.isEmpty && (pending.isEmpty || result.unsent != nil)
            if !idle {
                let before = try await library.capture(enabled)
                try await journal.capture(before, enabled: enabled)
                _ = try await journal.merge(result.received, joining: joining)
                // As on the Mac: a phone set up from this one's backup writes under this identity.
                // The next launch takes a new one; this one's rows are then left to the other phone.
                if await journal.sharesDevice, UserDefaults.standard.string(forKey: "icloud.deviceID") == library.deviceID {
                    UserDefaults.standard.set(UUID().uuidString, forKey: "icloud.deviceID")
                }
                let items = await journal.items(enabled: enabled), deleted = await journal.deleted(enabled: enabled)
                try await ICloudApplyContext.$baseline.withValue(Dictionary(before.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })) {
                    try await library.apply(items, deleted: deleted, enabled: enabled)
                }
                try await journal.markApplied(try await library.capture(enabled), enabled: enabled, joined: result.complete)
            }
            try await journal.acknowledge(result.acknowledged)
            if let state = result.state { try await journal.setEngineState(state, expectedAccount: account, refetches: refetches) }
            try await journal.setEpochs(result.epochs)
            // Only part of iCloud came in: fetch the rest before anything that needs all of it.
            if !result.complete { again = true; status = "Downloading from iCloud…"; return }
            // What this round did not send: what is new here, and what was past `outgoing`'s limit.
            if !joining.isEmpty || (pending.count < waiting && !result.acknowledged.isEmpty),
               !(await journal.outgoing(enabled: enabled)).isEmpty { again = true }
            if !idle { settled = (await journal.revision, enabled, .now) }
            if let unsent = result.unsent { throw unsent }
            lastSuccess = .now
            status = "Up to date"
        } catch ICloudFailure.accountChanged {
            _ = try? await transport.rebindAccount()
            status = "Your Apple Account changed. Syncing again with the new account."
            again = true
        } catch is CancellationError {
            status = "iCloud sync is paused"
        } catch {
            status = error.localizedDescription
        }
    }
}
