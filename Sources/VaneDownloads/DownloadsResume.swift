import AppKit
import WebKit
import vane

/// Pause, resume and retry. The WKDownload delegate callbacks stay in
/// Sources/Vane/Downloads.swift; `vane` reaches these through `DownloadsHooks`.
extension Downloads {
    /// Retry is a new WebKit request and a new row. It uses today's folder choice (or a
    /// new Save panel for a file-specific grant), and never hands WebKit an existing file.
    @discardableResult
    func retryDownload(_ item: Item) -> Bool {
        guard canRetry(item), let source = item.source else { return false }
        item.operation = UUID()
        let operation = item.operation
        #if DEBUG
        let itemID = item.id
        #endif
        item.retryPending = true
        deleteResume(item)
        removePartial(item)
        resumeWebView(for: item).startDownload(using: HTTPSOnly.downloadRequest(source, profileID: profileID)) { [weak self, weak item] download in
            #if DEBUG
            let identity = NativeCallbackIdentity(kind: .retry, itemID: itemID, operation: operation)
            #endif
            let deliver: @MainActor () -> Void = { [weak self, weak item] in
                guard let self, let item, !self.invalidated, item.retryPending,
                      item.operation == operation, self.items.contains(where: { $0 === item }) else {
                    download.cancel { _ in
                        #if DEBUG
                        self?.nativeCallbackObserver?(identity, .cancelled)
                        #endif
                    }
                    return
                }
                self.retryOrigins[ObjectIdentifier(download)] = RetryOrigin(item: item, operation: operation)
                self.attach(download, alwaysAsk: item.destinationBookmarkIsFile == true,
                            suggestedFilename: item.name, from: self.resumeWebView(for: item))
            }
            #if DEBUG
            self?.nativeCallbackObserver?(identity, .arrived)
            if let gate = self?.nativeCallbackGate { gate(identity, deliver); return }
            #endif
            deliver()
        }
        return true
    }

    func pauseDownload(_ item: Item) {
        guard items.contains(where: { $0 === item }), item.status == .running else { return }
        if item.resumePending {
            item.pausedByUser = true
            item.status = .paused
            item.state = .failed("Pausing…")
            saveList()
            return
        }
        guard let d = item.download else { return }
        item.operation = UUID()
        let operation = item.operation
        item.pausedByUser = true
        item.status = .paused
        item.state = .failed("Pausing…")
        d.cancel { [weak self] data in
            guard let self, item.operation == operation,
                  self.items.contains(where: { $0 === item }), item.download === d else { return }
            self.resuming.removeValue(forKey: ObjectIdentifier(d))
            self.retryOrigins.removeValue(forKey: ObjectIdentifier(d))?.item.retryPending = false
            d.delegate = nil
            item.unwatch()
            self.finish(item, error: "Paused", resumeData: data)
        }
    }

    /// Restarts a paused or interrupted transfer. Returns false — and says why on the row —
    /// when it cannot, rather than starting over from zero.
    @discardableResult
    func resumeDownload(_ item: Item) -> Bool {
        guard !invalidated, items.contains(where: { $0 === item }), item.status == .paused,
              item.download == nil, !item.resumePending else { return false }
        if asynchronousDestinationInspection {
            item.resumePending = true
            item.operation = UUID()
            let request = destinationRequest(item)
            item.destinationResumeOperation = request.operation
            let probe = destinationProbe
            Task {
                let result = await Task.detached(priority: .utility) { probe(request) }.value
                guard !invalidated, items.contains(where: { $0 === item }),
                      item.resumePending, destinationRequest(item) == request else {
                    if item.destinationResumeOperation == request.operation {
                        item.destinationResumeOperation = nil
                        item.resumePending = false
                    }
                    return
                }
                item.destinationResumeOperation = nil
                item.resumePending = false
                if result.unavailable {
                    item.state = .failed("Download folder unavailable. Reconnect it to resume.")
                    saveList()
                    return
                }
                guard result.resumeIssue == nil, let data = result.resumeData else {
                    deleteResume(item)
                    item.status = .failed
                    item.state = .failed(result.resumeIssue ?? "Cannot resume: saved resume data is unavailable.")
                    saveList()
                    return
                }
                if let url = result.url { item.url = url }
                if let bookmark = result.bookmark { item.destinationBookmark = bookmark }
                item.destinationLease = result.lease
                startResume(item, data: data, operation: request.operation)
            }
            return true
        }
        if item.destinationBookmark != nil && restoredDestination(item) == nil {
            item.status = .paused
            item.state = .failed("Download folder unavailable. Reconnect it to resume.")
            saveList()
            return false
        }
        let data = readResume(item)
        if let why = resumeProblem(item) {
            deleteResume(item)
            item.status = .failed
            item.state = .failed(why)
            saveList()
            return false
        }
        item.operation = UUID()
        startResume(item, data: data!, operation: item.operation)
        return true
    }

    /// Resume data replays the transfer's last request (after any redirect) without
    /// navigation or redirect policy, so both it and the original source must pass.
    static func resumeBlocked(source: URL?, transfer: URL?, profileID: UUID) -> Bool {
        [source, transfer].compactMap { $0 }.contains { HTTPSOnly.blocksDownload($0, profileID: profileID) }
    }

    private func startResume(_ item: Item, data: Data, operation: UUID) {
        if Self.resumeBlocked(source: item.source, transfer: item.transfer, profileID: profileID) {
            item.status = .failed
            item.state = .failed("HTTPS-Only blocks resuming this download over HTTP. Download it again.")
            saveList()
            return
        }
        item.status = .running
        item.state = .running
        item.pausedByUser = false
        // From the disk: WebKit's own count can hold the first part twice (see `finish`).
        item.resumedFrom = item.url.flatMap { Self.validFileSize($0) } ?? 0
        saveList()
        item.resumePending = true
        resumeWebView(for: item).resumeDownload(fromResumeData: data) { [weak self] d in
            #if DEBUG
            let identity = NativeCallbackIdentity(kind: .resume, itemID: item.id, operation: operation)
            #endif
            let deliver: @MainActor () -> Void = { [weak self] in
                item.resumePending = false
                guard let self, item.operation == operation, item.status.isLive,
                      self.items.contains(where: { $0 === item }) else {
                    d.cancel { [weak self] _ in
                        self?.removePartial(item)
                        #if DEBUG
                        self?.nativeCallbackObserver?(identity, .cancelled)
                        #endif
                    }
                    return
                }
                self.resuming[ObjectIdentifier(d)] = item
                item.watch(d)
                d.delegate = self
                if item.pausedByUser {
                    item.status = .running
                    self.pauseDownload(item)
                }
            }
            #if DEBUG
            self?.nativeCallbackObserver?(identity, .arrived)
            if let gate = self?.nativeCallbackGate { gate(identity, deliver); return }
            #endif
            deliver()
        }
    }

    /// Quit is the common interruption, and `cancel` hands back its resume data
    /// asynchronously — after the process would already be gone. So spin the main runloop
    /// for up to two seconds. Ugly, and the only difference between a resumable download
    /// and a dead one on ⌘Q.
    func pauseAllDownloads() {
        // Nothing private is remembered, so nobody could finish these after a quit: they go,
        // half-written files included, as when the last private window closes.
        if profileID == Profile.incognito.id {
            for item in items where item.status.isLive { cancel(item) }
            return
        }
        let pending = items.filter { $0.status == .running || ($0.pausedByUser && $0.status == .paused) }
        guard !pending.isEmpty else { return }
        for i in pending where i.status == .running { pauseDownload(i) }
        let deadline = Date.now.addingTimeInterval(2)
        while Date.now < deadline && pending.contains(where: { ($0.download != nil || $0.resumePending) && $0.pausedByUser }) {
            RunLoop.current.run(mode: .default, before: Date.now.addingTimeInterval(0.05))
        }
        saveList()
    }
}
