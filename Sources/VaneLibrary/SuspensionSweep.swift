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
        // Slides on another display, with another tab in the window.
        let fullScreen: Bool = tab.existingWeb.map { $0.fullscreenState != .notInFullscreen } ?? false
        return Suspension.Facts(active: active, pinned: tab.stays, stashed: stashed,
              isPrivate: tab.isPrivate, playing: tab.inMeetCall || DocumentPictureInPicture.isOpen(from: tab) || DevicesHooks.inUse(tab.id) || TabShares.shared.busy(tab.id)
                || ExtensionDebugger.driven.contains(tab.id) || tab.agentUse != nil || fullScreen,
              loading: tab.loading,
              kept: KeepLoadedRule.matches(tab.currentURL, in: Prefs.keepLoaded), warm: warm, suspended: tab.suspended,
              loaded: tab.existingWeb?.url != nil,
              // Not for what plays muted: clip after clip would keep it awake.
              idle: Archive.idle(now: now, lastActive: tab.lastActive, lastQuiet: TabAudio.isMuted(tab) ? .distantPast : tab.lastQuiet))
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
                // Suspending: time asleep must not count as silence.
                do { try await Task.sleep(for: limit, clock: .suspending) } catch { return }
                probe.finish(false)
            }
            web.evaluateJavaScript("1") { _, _ in probe.finish(true) }
        }
    }

    private static var idleLimit: TimeInterval {
        BatterySaver.idleLimit(normal: Prefs.suspendAfter, saving: BatterySaver.shared.isActive || Suspension.overBudget)
    }

    /// Footprint of the processes behind the loaded tabs: what Activity Monitor shows, compressed
    /// pages included. Same-site tabs can share a process, so each one is counted once.
    private static func pageMemory(_ tabs: [Tab]) -> UInt64 {
        let selector = NSSelectorFromString("_webProcessIdentifier")
        var pids = Set<Int32>()
        for tab in tabs {
            guard let web = tab.existingWeb, web.responds(to: selector),
                  let pid = (web.value(forKey: "_webProcessIdentifier") as? NSNumber)?.int32Value, pid > 0 else { continue }
            pids.insert(pid)
        }
        return pids.reduce(0) { $0 + footprint(pid: $1) }
    }

    /// The sandbox denies `proc_pid_rusage` on another process but allows its task name port,
    /// and `TASK_VM_INFO` through that port reports `phys_footprint` (checked with a sandboxed
    /// probe, Dec 2026: matches `footprint -p`). Resident size, the old measure, leaves out
    /// compressed pages, so a long-lived 141 MB page read as 89 MB.
    private static func footprint(pid: Int32) -> UInt64 {
        var task: mach_port_name_t = 0
        guard task_name_for_pid(mach_task_self_, pid, &task) == KERN_SUCCESS else { return 0 }
        defer { mach_port_deallocate(mach_task_self_, task) }
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(task, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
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
        fresh.playing = fresh.playing || playing || tab.pictureInPicture
            || (MediaState.shared.isPlaying(tab) && !TabAudio.isMuted(tab))
        fresh.hasInput = hasInput
        let currentLimit = underPressure ? 0 : idleLimit
        // Last, since the page hears it is being left: work the draft check cannot see.
        guard Prefs.suspendTabs, Suspension.shouldSuspend(fresh, after: currentLimit), await tab.canLeaveAlone(),
              tab.existingWeb === web, tab.readingDocumentGeneration == document, tab.lastActive == lastActive,
              tab.presentationOwner == owner, let last = currentFacts(tab, now: .now), !last.active, !last.playing else { return }
        tab.suspend()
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

    /// Once, on waking from a long sleep (`Suspension.longSleep`). A page that no longer runs
    /// script is rebuilt wherever it is, the one on screen too: it is dead already, and any
    /// input in it with it. A page that still answers is left exactly as it was.
    ///
    /// The check waits a few seconds and asks twice before calling a page dead: every
    /// content process thaws at once on wake, and a page that is only slow must not lose
    /// what is in it. A page held by a sheet (an alert, a print panel) or a debugger cannot
    /// answer either, and is skipped.
    static func refreshAfterSleep() {
        Task { @MainActor in
            do { try await Task.sleep(for: .seconds(5), clock: .suspending) } catch { return }
            for tab in Suspension.Membership(stores: TabStore.all).tabs {
                Task { @MainActor [weak tab] in
                    if let tab { await reviveIfDead(tab) }
                }
            }
        }
    }

    private static func reviveIfDead(_ tab: Tab) async {
        let identity = ObjectIdentifier(tab)
        // The idle sweep may be probing this tab right now; give it a moment rather than skip it.
        for _ in 0..<10 where checking.contains(identity) {
            do { try await Task.sleep(for: .seconds(1), clock: .suspending) } catch { return }
        }
        guard !checking.contains(identity), !tab.suspended, let web = tab.existingWeb,
              let initial = currentFacts(tab, now: .now), initial.loaded, !initial.isPrivate else { return }
        checking.insert(identity)
        defer { checking.remove(identity) }
        let pageURL = web.url
        func blocked() -> Bool { web.window?.attachedSheet != nil || ExtensionDebugger.driven.contains(tab.id) }
        if blocked() { return }
        if await answers(web) || blocked() { return }
        if await answers(web) { return }
        guard !blocked(), tab.existingWeb === web, web.url == pageURL,
              let current = currentFacts(tab, now: .now), !current.isPrivate else { return }
        if current.active { tab.revive() } else { tab.suspend() }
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
