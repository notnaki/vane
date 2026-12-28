import AppKit
import ImageIO
import Darwin
import vane

/// The downloads list on disk (Sources/Vane/Downloads.swift keeps the transfers): loading
/// and saving the per-profile index, clearing history, and saving captures into Media.
/// `vane` reaches these through `DownloadsHooks`.
extension Downloads {
    func loadList() {
        guard profileID != Profile.incognito.id else { return }
        let url = Self.listURL(for: profileID, in: directory)
        guard let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([Record].self, from: data) else {
            listUnreadable = SnapshotPersistence.isFile(url)
            return
        }
        var upgraded = false
        items = records.map { r in
            var r = r
            // "running" on disk means the process died mid-transfer. There is no WKDownload
            // to adopt, so it is interrupted: resumable if a blob survived, dead if not.
            let dead = r.state == "running" && r.resumeFile == nil
            if r.state == "running" {
                r.state = r.resumeFile == nil ? "failed" : "paused"
                if r.reason.isEmpty { r.reason = r.resumeFile == nil ? "Interrupted by quitting" : "Paused" }
            }
            // History whose file the user has since deleted or moved must not offer a
            // broken "Show in Finder".
            let item = Item(record: r)
            // After a crash nothing had removed what arrived, and in Finder it passes for the
            // file. Only one surely cut short goes: the index may have missed the end of a whole one.
            if dead, let file = restoredDestination(item), let size = Self.validFileSize(file), size < r.total {
                removePartial(item)
            }
            if !sandboxed { return item }
            // Older indexes have no row bookmark. While the current folder's grant is
            // still available, give those rows their own copy before the user changes it.
            if item.destinationBookmark == nil, item.destinationBookmarkIsFile != true,
               let target = item.url,
               let grant = currentFolderGrant(for: target) {
                item.destinationBookmark = grant
                upgraded = true
            }
            let destination = restoredDestination(item)
            if item.status == .paused {
                if item.destinationBookmark != nil && destination == nil {
                    item.state = .failed("Download folder unavailable. Reconnect it to resume.")
                } else if let why = resumeProblem(item) {
                    item.status = .failed
                    item.state = .failed(why)
                    deleteResume(item)
                    removePartial(item)
                    upgraded = true
                }
            }
            if r.state == "done", let d = destination,
               Self.validFileSize(d) != nil { return item }
            if r.state == "done" {
                item.status = .missing
                item.state = .failed(Self.missingText)
            }
            return item
        }
        for i in items {
            i.onProgress = { [weak self, weak i] in
                if let i { self?.capturePartialIdentity(i) }
                self?.throttledSave()
            }
        }
        if !sandboxed {
            refreshDestinations()
            return
        }
        if backfillPendingRows() {
            upgraded = true
            for item in items where item.status == .missing {
                if let destination = restoredDestination(item),
                   Self.validFileSize(destination) != nil {
                    item.status = .done
                    item.state = .done
                }
            }
        }
        if upgraded { saveList() }
    }

    /// Trims to the cap and writes the index. Called on every state change and, throttled,
    /// while bytes are arriving.
    func saveList() {
        guard !invalidated else { return }
        changed()
        lastSave = .now
        lastIndexWrite = .now
        var keep: [Item] = []
        var evicted: [Item] = []
        var finished = 0
        for i in items {
            // A capture saved to Media is a kept file, not history: evicting its row would trash it.
            if i.status.isLive || isCapture(i) { keep.append(i); continue }
            finished += 1
            if finished <= Self.historyLimit { keep.append(i) } else { evicted.append(i) }
        }
        for e in evicted { drop(e) }
        if !evicted.isEmpty { items = keep }
        guard profileID != Profile.incognito.id else { return }
        guard let data = try? JSONEncoder().encode(keep.map(\.record)) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = Self.listURL(for: profileID, in: directory)
        if listUnreadable {
            guard SnapshotPersistence.keepUnreadable(url) != nil else { return }
            listUnreadable = false
        }
        try? data.write(to: url, options: .atomic)
    }

    /// Clears the history. Running and paused rows stay: the list is the only handle on
    /// them, and "clear" should not silently throw away a resumable transfer.
    /// Captures saved to Media stay too: they are kept files, and dropping their rows would trash them.
    func clearHistory() {
        let keep = items.filter { $0.status.isLive || isCapture($0) }
        for i in items where !i.status.isLive && !isCapture(i) { drop(i) }
        items = keep
        // The user asked for the history gone, so no copy of an unreadable list is kept
        // either, whether this save would make one or an earlier one already did.
        listUnreadable = false
        saveList()
        guard profileID != Profile.incognito.id else { return }
        SnapshotPersistence.removeUnreadableCopies(of: Self.listURL(for: profileID, in: directory))
    }

    enum CaptureSaveError: LocalizedError {
        case unavailable, invalid
        var errorDescription: String? {
            switch self {
            case .unavailable: "This capture cannot be saved to Media right now. Private captures stay temporary."
            case .invalid: "The captured image is invalid or too large. Try capturing a smaller region."
            }
        }
    }

    /// Captures are saved files in the existing Media pipeline, not a second library.
    /// Publish only after both the PNG and the shared saved-file index are durable.
    @discardableResult package func saveCapture(_ png: Data, title: String, source: URL?) async throws -> Item {
        guard !invalidated, profileID != Profile.incognito.id,
              !AppLifecycle.shared.persistenceExitInProgress else { throw CaptureSaveError.unavailable }
        let root = directory
        let folder = Self.captureDirectory(for: profileID, in: root)
        let id = UUID()
        let cleaned = String(String.UnicodeScalarView(title.unicodeScalars.map {
            $0.properties.generalCategory == .control || $0.properties.isBidiControl || "/\\:".unicodeScalars.contains($0) ? " " : $0
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        var prefix = cleaned.isEmpty ? "Vane Capture" : String(cleaned.prefix(100))
        while prefix.utf8.count > 100 { prefix.removeLast() }
        let name = "\(prefix) – \(id.uuidString.prefix(8)).png"
        let file = folder.appendingPathComponent(name)
        do {
            try await Task.detached(priority: .userInitiated) {
                guard !png.isEmpty, png.count <= 32 * 1024 * 1024,
                      png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
                      let image = CGImageSourceCreateWithData(png as CFData, nil),
                      CGImageSourceGetStatus(image) == .statusComplete else { throw CaptureSaveError.invalid }
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                try BackupIO.directory(folder)
                try BackupIO.write(png, file)
            }.value
            guard !invalidated, !AppLifecycle.shared.persistenceExitInProgress else { throw CaptureSaveError.unavailable }
            let list = Self.listURL(for: profileID, in: directory)
            if FileManager.default.fileExists(atPath: list.path) {
                // Never turn an unreadable existing index into an apparently empty list.
                _ = try JSONDecoder().decode([Record].self, from: BackupIO.read(list))
            }
            let item = Item(record: Record(id: id, name: name, destination: file, source: source,
                total: Int64(png.count), received: Int64(png.count), state: "done", completed: .now, started: .now))
            var finished = 0
            let candidate = ([item] + items).filter { row in
                if row.status.isLive || isCapture(row) { return true }
                finished += 1
                return finished <= Self.historyLimit
            }
            try BackupIO.write(JSONEncoder().encode(candidate.map(\.record)), list)
            for evicted in items where !candidate.contains(where: { $0 === evicted }) { drop(evicted) }
            items = candidate
            lastSave = .now
            return item
        } catch {
            try? FileManager.default.removeItem(at: file)
            if invalidated { _ = rmdir(folder.path) }
            throw error
        }
    }
}
