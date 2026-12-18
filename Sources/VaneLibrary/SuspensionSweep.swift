import Foundation
import WebKit
import vane

/// The idle-tab sweep and the memory-pressure relief: which loaded tabs to suspend, after
/// asking WebKit about playback and unsubmitted input. vane's `Suspension` keeps the decision
/// table (`shouldSuspend`), the timer and the memory-pressure source, and calls these through
/// `LibraryHooks` once a minute or on a pressure event, never per frame.
@MainActor enum SuspensionSweep {
    /// The cheap facts: everything that can be read without talking to the web content
    /// process. `playing` and `hasInput` are filled in later, only for tabs that got this
    /// far, because both cost a round trip into WebKit.
    private static func facts(_ tab: Tab, now: Date, active: Bool, stashed: Bool, warm: Bool) -> Suspension.Facts {
        Suspension.Facts(active: active, pinned: tab.stays, stashed: stashed,
              isPrivate: tab.isPrivate, playing: tab.inMeetCall || DevicesHooks.inUse(tab.id) || ExtensionDebugger.driven.contains(tab.id),
              loading: tab.loading,
              kept: KeepLoadedRule.matches(tab.currentURL, in: Prefs.keepLoaded), warm: warm, suspended: tab.suspended,
              loaded: tab.existingWeb?.url != nil, idle: now.timeIntervalSince(tab.lastActive))
    }

    /// Asynchronous probes must use current ownership rather than the sweep snapshot.
    /// Search only for this object, combining membership, selection and stash checks in
    /// one traversal instead of rebuilding the whole session's tab array for each probe.
    private static func currentFacts(_ tab: Tab, now: Date) -> Suspension.Facts? {
        var visible = false, active = false, stashed = false, warm = false
        for store in TabStore.all {
            if store.tabs.contains(where: { $0 === tab }) {
                visible = true
                if store.current == tab.id || store.activeSplit?.contains(tab.id) == true { active = true }
            }
            for (space, stash) in store.stashes where stash.tabs.contains(where: { $0 === tab }) {
                stashed = true
                if Habits.landing(of: stash, space: space).contains(where: { $0 === tab }) { warm = true }
            }
        }
        guard visible || stashed else { return nil }
        return facts(tab, now: now, active: active, stashed: stashed && !visible, warm: warm || Habits.keepsReady(tab.id))
    }

    private final class BoundedProbe {
        var continuation: CheckedContinuation<Bool, Never>?
        var timeout: Task<Void, Never>?
        func finish(_ protected: Bool) {
            guard let continuation else { return }
            self.continuation = nil
            timeout?.cancel(); timeout = nil
            continuation.resume(returning: protected)
        }
    }

    /// Failure to hear from the media process is uncertain too. Bound the wait so a
    /// stalled request cannot retain the tab's in-flight slot forever.
    private static func protectedPlayback(in web: WKWebView) async -> Bool {
        await withCheckedContinuation { continuation in
            let probe = BoundedProbe()
            probe.continuation = continuation
            probe.timeout = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                probe.finish(true)
            }
            web.requestMediaPlaybackState { probe.finish($0 == .playing) }
        }
    }

    /// Whether the page's content process still runs script. One that froze over sleep
    /// never answers, so the wait is bounded and silence is the answer. Any reply counts,
    /// an error included: a process that can say no is alive.
    private static func answers(_ web: WKWebView, within limit: Duration = .seconds(10)) async -> Bool {
        await withCheckedContinuation { continuation in
            let probe = BoundedProbe()
            probe.continuation = continuation
            probe.timeout = Task { @MainActor in
                do { try await Task.sleep(for: limit) } catch { return }
                probe.finish(false)
            }
            web.evaluateJavaScript("1") { _, _ in probe.finish(true) }
        }
    }

    private static var idleLimit: TimeInterval {
        BatterySaver.idleLimit(normal: Prefs.suspendAfter, saving: BatterySaver.shared.isActive || Suspension.overBudget)
    }

    /// Resident memory of the processes behind the loaded tabs. Same-site tabs can share a
    /// process, so each one is counted once.
    private static func pageMemory(_ tabs: [Tab]) -> UInt64 {
        let selector = NSSelectorFromString("_webProcessIdentifier")
        var pids = Set<Int32>()
        for tab in tabs {
            guard let web = tab.existingWeb, web.responds(to: selector),
                  let pid = (web.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value, pid > 0 else { continue }
            pids.insert(pid)
        }
        return pids.reduce(0) { total, pid in
            var info = proc_taskinfo()
            let size = Int32(MemoryLayout<proc_taskinfo>.size)
            return proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size ? total + info.pti_resident_size : total
        }
    }

    private static var checking = Set<ObjectIdentifier>()

    /// Both pressure and the timer use the same protection checks. The draft probe is
    /// injectable so lifecycle races can be exercised without blocking a content process.
    static func suspendIfEligible(_ tab: Tab, underPressure: Bool,
                                  draftCheck: @MainActor (Tab) async -> Bool) async {
        await suspendIfEligible(tab, underPressure: underPressure, initial: nil, draftCheck: draftCheck)
    }

    private static func suspendIfEligible(_ tab: Tab, underPressure: Bool, initial: Suspension.Facts?,
                                         draftCheck: @MainActor (Tab) async -> Bool = { await $0.hasUnsubmittedInput() }) async {
        let limit = underPressure ? 0 : idleLimit
        let identity = ObjectIdentifier(tab)
        guard !checking.contains(identity), Prefs.suspendTabs,
              let initial = initial ?? currentFacts(tab, now: .now), Suspension.shouldSuspend(initial, after: limit),
              let web = tab.existingWeb else { return }
        checking.insert(identity)
        defer { checking.remove(identity) }
        let pageURL = web.url
        let document = tab.readingDocumentGeneration
        let lastActive = tab.lastActive
        let owner = tab.presentationOwner
        let playing: Bool
        if tab.pictureInPicture { playing = true }
        else { playing = await protectedPlayback(in: web) && !TabAudio.isMuted(tab) }
        let hasInput = await draftCheck(tab)
        guard tab.existingWeb === web, web.url == pageURL,
              tab.readingDocumentGeneration == document, tab.lastActive == lastActive,
              tab.presentationOwner == owner, var fresh = currentFacts(tab, now: .now) else { return }
        fresh.playing = playing || tab.pictureInPicture || tab.inMeetCall || DevicesHooks.inUse(tab.id)
            || ExtensionDebugger.driven.contains(tab.id)
            || (MediaState.shared.isPlaying(tab) && !TabAudio.isMuted(tab))
        fresh.hasInput = hasInput
        let currentLimit = underPressure ? 0 : idleLimit
        if Prefs.suspendTabs, Suspension.shouldSuspend(fresh, after: currentLimit) { tab.suspend() }
    }

    static func sweep(now: Date) {
        guard Prefs.suspendTabs else { return }
        let membership = Suspension.Membership(stores: TabStore.all)
        Suspension.overBudget = Suspension.isOverBudget(used: pageMemory(membership.tabs), physical: ProcessInfo.processInfo.physicalMemory)
        let limit = idleLimit
        for tab in membership.tabs {
            let initial = facts(tab, now: now, active: membership.isActive(tab), stashed: membership.isStashed(tab),
                                warm: membership.isWarm(tab))
            guard Suspension.shouldSuspend(initial, after: limit) else { continue }
            Task { @MainActor [weak tab] in
                if let tab { await suspendIfEligible(tab, underPressure: false, initial: initial) }
            }
        }
    }

    /// Once, on waking from a long sleep (`Suspension.shouldRefreshAfterSleep`). A page that
    /// no longer runs script is rebuilt wherever it is, the one on screen too: it is dead
    /// already, and any input in it with it. Every other background favorite and pin is
    /// parked under the sweep's own protections and reloads when it is next shown.
    static func refreshAfterSleep() {
        let now = Date.now
        let membership = Suspension.Membership(stores: TabStore.all)
        for tab in membership.tabs {
            let initial = facts(tab, now: now, active: membership.isActive(tab), stashed: membership.isStashed(tab),
                                warm: membership.isWarm(tab))
            guard !initial.suspended, initial.loaded, !initial.isPrivate,
                  initial.active || Suspension.shouldRefreshAfterSleep(initial) else { continue }
            Task { @MainActor [weak tab] in
                if let tab { await refreshIfStale(tab) }
            }
        }
    }

    private static func refreshIfStale(_ tab: Tab) async {
        let identity = ObjectIdentifier(tab)
        guard !checking.contains(identity), let web = tab.existingWeb else { return }
        checking.insert(identity)
        defer { checking.remove(identity) }
        let pageURL = web.url
        guard await answers(web) else {
            guard tab.existingWeb === web, let current = currentFacts(tab, now: .now), !current.isPrivate else { return }
            if current.active { tab.revive() } else { tab.suspend() }
            return
        }
        guard let initial = currentFacts(tab, now: .now), Suspension.shouldRefreshAfterSleep(initial) else { return }
        let playing: Bool
        if tab.pictureInPicture { playing = true }
        else { playing = await protectedPlayback(in: web) && !TabAudio.isMuted(tab) }
        let hasInput = await tab.hasUnsubmittedInput()
        guard tab.existingWeb === web, web.url == pageURL, var fresh = currentFacts(tab, now: .now) else { return }
        fresh.playing = playing || tab.pictureInPicture || tab.inMeetCall || DevicesHooks.inUse(tab.id)
            || ExtensionDebugger.driven.contains(tab.id)
            || (MediaState.shared.isPlaying(tab) && !TabAudio.isMuted(tab))
        fresh.hasInput = hasInput
        if Suspension.shouldRefreshAfterSleep(fresh) { tab.suspend() }
    }

    /// Pressure changes the idle threshold, never the media or draft protections.
    static func relieve(critical: Bool) {
        guard Prefs.suspendTabs else { return }
        let now = Date.now
        let membership = Suspension.Membership(stores: TabStore.all)
        let eligible = membership.tabs.compactMap { tab -> (tab: Tab, facts: Suspension.Facts)? in
            let initial = facts(tab, now: now, active: membership.isActive(tab), stashed: membership.isStashed(tab),
                                warm: membership.isWarm(tab))
            return Suspension.shouldSuspend(initial, after: 0) ? (tab, initial) : nil
        }
        let ordered = Suspension.lru(eligible.map { (id: $0.tab.id, lastActive: $0.tab.lastActive) })
        let doomed = Set(Suspension.victims(ordered, critical: critical))
        for (tab, initial) in eligible where doomed.contains(tab.id) {
            Task { @MainActor [weak tab] in
                if let tab { await suspendIfEligible(tab, underPressure: true, initial: initial) }
            }
        }
    }
}
