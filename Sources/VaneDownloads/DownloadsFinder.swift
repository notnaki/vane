import AppKit
import vane

/// Checking saved destinations, and opening or revealing finished files in the Finder.
/// `vane` reaches these through `DownloadsHooks`.
extension Downloads {
    /// Opening/hovering downloads only snapshots row values. Bookmark resolution,
    /// external metadata/readability and paused-blob checks all run on the worker.
    func refreshDestinations() {
        guard !invalidated else { return }
        // Offline `check()` deliberately runs without an event loop; keep its existing
        // synchronous fixture behavior. Production and injected latency checks use IO workers.
        if !asynchronousDestinationInspection { refreshMissingForOfflineCheck(); return }
        guard destinationRefresh == nil else { destinationRefreshRequested = true; return }
        destinationRefreshGeneration &+= 1
        let generation = destinationRefreshGeneration
        var requests = items.filter { $0.status == .done || $0.status == .missing || $0.status == .paused }
            .map(destinationRequest)
        let probe = destinationProbe
        destinationRefreshRequested = false
        destinationRefresh = Task {
            while true {
                let batch = requests
                let results = await Task.detached(priority: .utility) { batch.map(probe) }.value
                guard !invalidated, generation == destinationRefreshGeneration else { return }
                var changed = false
                for result in results {
                    guard let item = items.first(where: { $0.id == result.request.id }),
                          destinationRequest(item) == result.request else { continue }
                    if item.url != result.url, let url = result.url { item.url = url; changed = true }
                    if item.destinationBookmark != result.bookmark, let bookmark = result.bookmark {
                        item.destinationBookmark = bookmark; changed = true
                    }
                    item.destinationLease = result.lease
                    let eligibility: Item.ResumeEligibility = result.unavailable ? .pending
                        : result.resumeIssue == nil && result.readable ? .available : .unavailable
                    if item.resumeEligibility != eligibility { item.resumeEligibility = eligibility; changed = true }
                    if item.status == .done || item.status == .missing {
                        let want: Item.Status = result.readable ? .done : .missing
                        if item.status != want {
                            item.status = want
                            item.state = result.readable ? .done : .failed(Self.missingText)
                            changed = true
                        }
                    } else if item.status == .paused {
                        // This check's own words cover the reason before them ("Interrupted —
                        // …"), which comes back when the check clears. That reason is not
                        // saved: after a relaunch it reads "Paused".
                        var shown: String?
                        if case .failed(let old) = item.state { shown = old }
                        let ours = shown.map { $0.hasPrefix("Download folder unavailable") || $0.hasPrefix("Cannot resume") } ?? false
                        var reason: String?
                        if result.unavailable { reason = "Download folder unavailable. Reconnect it to resume." }
                        else if let issue = result.resumeIssue { reason = issue }
                        if reason != nil, !ours { item.reasonBeforeCheck = shown }
                        if reason == nil, ours { reason = item.reasonBeforeCheck ?? "Paused"; item.reasonBeforeCheck = nil }
                        if let reason, item.state != .failed(reason) { item.state = .failed(reason); changed = true }
                    }
                    item.inspectedDestination = destinationRequest(item)
                }
                if changed { saveList() }
                guard destinationRefreshRequested else { break }
                destinationRefreshRequested = false
                requests = items.filter { $0.status == .done || $0.status == .missing || $0.status == .paused }
                    .map(destinationRequest)
            }
            destinationRefresh = nil
        }
    }

    private func refreshMissingForOfflineCheck() {
        var changed = backfillPendingRows()
        for item in items where item.status == .done || item.status == .missing {
            let there = restoredDestination(item).map { Self.validFileSize($0) != nil } ?? false
            let want: Item.Status = there ? .done : .missing
            if item.status != want {
                item.status = want
                item.state = there ? .done : .failed(Self.missingText)
                changed = true
            }
        }
        if changed { saveList() }
    }

    // MARK: Finder

    private func markMissing(_ item: Item) {
        item.status = .missing
        item.state = .failed(Self.missingText)
        saveList()
    }

    /// Clicking a finished download opens it, the way it does in Arc's Library.
    func openFile(_ item: Item) {
        if asynchronousDestinationInspection { inspectForFileAction(item, reveal: false); return }
        guard let url = restoredDestination(item),
              FileManager.default.fileExists(atPath: url.path) else {
            markMissing(item)
            return
        }
        openQuarantined(url, item)
    }

    /// Gatekeeper only checks a file that carries quarantine. Finishing a download stamps it,
    /// but that can fail; stamp it again here, and if it still won't take, show the file in
    /// Finder rather than open it unchecked (GHSA-3q55-53j5-c8rx).
    private func openQuarantined(_ url: URL, _ item: Item) {
        let stamped = (try? url.resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties != nil
            || Self.quarantine(url, source: item.source, page: nil, isPrivate: profileID == Profile.incognito.id)
        if stamped { NSWorkspace.shared.open(url) } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    func revealFile(_ item: Item) {
        if asynchronousDestinationInspection { inspectForFileAction(item, reveal: true); return }
        // The row may have been finished weeks ago; do not open Finder onto nothing.
        guard let url = restoredDestination(item),
              FileManager.default.fileExists(atPath: url.path) else {
            markMissing(item)
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func inspectForFileAction(_ item: Item, reveal: Bool) {
        guard !invalidated, items.contains(where: { $0 === item }) else { return }
        let request = destinationRequest(item)
        let probe = destinationProbe
        Task {
            let result = await Task.detached(priority: .utility) { probe(request) }.value
            guard !invalidated, items.contains(where: { $0 === item }),
                  destinationRequest(item) == request else { return }
            guard result.readable, let url = result.url else { markMissing(item); return }
            item.url = url
            if let bookmark = result.bookmark { item.destinationBookmark = bookmark }
            item.destinationLease = result.lease
            item.inspectedDestination = destinationRequest(item)
            saveList()
            if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            else { openQuarantined(url, item) }
        }
    }
}
