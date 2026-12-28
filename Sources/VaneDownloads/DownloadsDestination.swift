import AppKit
import WebKit
import Darwin
import vane
import VaneCore

/// Where a download goes and what happens once it is complete: the destination decision
/// (folder, Save panel, extension paths, Replace), the finished file's move into place and
/// quarantine, destination inspection on a worker, and legacy rows' folder grants.
/// The WKDownload delegate methods stay in Sources/Vane/Downloads.swift as forwarders;
/// `vane` reaches these through `DownloadsHooks`.
extension Downloads {
    /// A folder may have been inaccessible when this manager loaded. Once the user
    /// chooses it again, repair the rows already in memory and persist their grants.
    static func backfillCachedRows(for id: UUID, folder: URL, grant: Data) {
        guard let manager = cache[id] else { return }
        var changed = false
        let selected = folder.resolvingSymlinksInPath().path
        for item in manager.items where item.destinationBookmark == nil
            && item.destinationBookmarkIsFile != true {
            guard item.url?.deletingLastPathComponent().resolvingSymlinksInPath().path == selected else {
                continue
            }
            item.destinationBookmark = grant
            changed = true
        }
        if changed {
            manager.refreshMissing()
            manager.save()
        }
    }

    /// Settings can be opened before the downloads manager. Upgrade old JSON rows while
    /// the previous folder's extension is still active, before replacing that choice.
    static func backfillPersistedRows(for id: UUID, in directory: URL,
                                                  folder: URL, grant: Data) {
        let list = listURL(for: id, in: directory)
        guard let data = try? Data(contentsOf: list),
              var records = try? JSONDecoder().decode([Record].self, from: data) else { return }
        let selected = folder.resolvingSymlinksInPath().path
        var changed = false
        for index in records.indices where records[index].destinationBookmark == nil
            && records[index].destinationBookmarkIsFile != true {
            guard records[index].destination?.deletingLastPathComponent()
                .resolvingSymlinksInPath().path == selected else { continue }
            records[index].destinationBookmark = grant
            changed = true
        }
        if changed, let encoded = try? JSONEncoder().encode(records) {
            try? encoded.write(to: list, options: .atomic)
        }
    }

    nonisolated static func inspectDestination(_ request: DestinationRequest) -> DestinationResult {
        let record = request.record
        var result = DestinationResult(request: request, bookmark: record.destinationBookmark)
        guard let saved = record.destination else { return result }
        // Migrate legacy rows on the worker without discarding unavailable grants.
        if result.bookmark == nil, record.destinationBookmarkIsFile != true {
            for grant in request.fallbackGrants {
                guard let lease = DownloadDestinationLease(grant),
                      lease.url.resolvingSymlinksInPath().path == saved.deletingLastPathComponent().resolvingSymlinksInPath().path else { continue }
                result.bookmark = grant; result.lease = lease
                break
            }
        }
        if let bookmark = result.bookmark {
            guard let lease = result.lease ?? DownloadDestinationLease(bookmark) else { result.unavailable = true; return result }
            result.lease = lease
            if record.destinationBookmarkIsFile == true { result.url = lease.url }
            else {
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: lease.url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                    result.unavailable = true; return result
                }
                result.url = lease.url.appendingPathComponent(saved.lastPathComponent)
            }
        } else if record.destinationBookmarkIsFile != true { result.url = saved }
        else { result.unavailable = true; return result }
        result.readable = result.url.flatMap { validFileSize($0) } != nil
        if record.state == "paused" {
            if let identity = record.partialIdentity, let url = result.url, FileIdentity.at(url) != identity {
                result.resumeIssue = "Cannot resume: the partial file was moved or replaced. Retry starts from the beginning."
            } else {
                let data = request.inMemoryResumeData ?? record.resumeFile.flatMap { name -> Data? in
                    guard URL(fileURLWithPath: name).lastPathComponent == name else { return nil }
                    return try? Data(contentsOf: request.resumeDirectory.appendingPathComponent(name))
                }
                result.resumeData = data
                if let expected = record.resumeChecksum, let data, checksum(data) != expected {
                    result.resumeIssue = "Cannot resume: the saved resume data is damaged. Retry starts from the beginning."
                } else { result.resumeIssue = resumeBlocker(destination: result.url, resumeData: data) }
            }
        }
        return result
    }

    /// Where an extension's `path` lands under `dir`, its folders made: nil when `dir` is
    /// gone or an existing folder on the way leads out of it (a symlink). `overwrite` never
    /// touches the old file now: the download goes beside it and `replaces` names the plain
    /// file it takes the place of once complete (`replace`), so a failed transfer loses
    /// nothing. A path another download is writing is never a target.
    package nonisolated static func extensionDestination(_ path: [String], in dir: URL, overwrite: Bool,
                                                 fm: FileManager = .default,
                                                 reserved: [URL] = [],
                                                 rules: [FileAccessDisk.Rule] = FileAccessDisk.defaultRules) -> (file: URL, replaces: String?)? {
        var isFolder: ObjCBool = false
        guard let name = path.last, fm.fileExists(atPath: dir.path, isDirectory: &isFolder), isFolder.boolValue else { return nil }
        let folder = path.dropLast().reduce(dir) { $0.appendingPathComponent($1, isDirectory: true) }
        let root = dir.resolvingSymlinksInPath().path
        // A download folder set to home must not let `Library/LaunchAgents/…` through: the
        // folders a site may never write to (File System Access's list) apply below it too.
        // A folder the user chose there themselves still takes downloads. Judged by real
        // paths too, so a link inside the folder (`~/Agents` → `~/Library/LaunchAgents`) is no way in.
        let rootClosed = FileAccessDisk.isClosed(FileAccessDisk.real(dir.path) ?? root, rules: rules)
        func closed(_ path: String) -> Bool { !rootClosed && FileAccessDisk.isClosed(path, rules: rules) }
        guard !closed(([root] + path).joined(separator: "/")) else { return nil }
        func inside(_ url: URL) -> Bool {
            let resolved = url.resolvingSymlinksInPath().path
            return resolved == root || resolved.hasPrefix(root + "/")
        }
        var existing = folder
        while existing.path.count > dir.path.count, !fm.fileExists(atPath: existing.path) { existing.deleteLastPathComponent() }
        guard inside(existing), !closed(FileAccessDisk.real(existing.path) ?? existing.path),
              (try? fm.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
              inside(folder), !closed((FileAccessDisk.real(folder.path) ?? folder.path) + "/" + name) else { return nil }
        let file = folder.appendingPathComponent(name)
        let unique = uniqueDestination(in: folder, suggested: name, fm: fm, reserved: reserved)
        let plain = (try? fm.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType) == .typeRegular
        return (unique, overwrite && unique != file && plain && !isReserved(file, reserved) ? name : nil)
    }

    /// `overwrite`'s last step: the finished `file` takes `target`'s place, unless another
    /// download now writes there or it is no longer a plain file. nil leaves `file` as is.
    package nonisolated static func replace(_ target: URL, with file: URL, fm: FileManager = .default, reserved: [URL] = []) -> URL? {
        guard !isReserved(target, reserved) else { return nil }
        guard let type = try? fm.attributesOfItem(atPath: target.path)[.type] as? FileAttributeType else {
            return (try? fm.moveItem(at: file, to: target)) != nil ? target : nil
        }
        guard type == .typeRegular else { return nil }
        do { _ = try fm.replaceItemAt(target, withItemAt: file); return target } catch { return nil }
    }

    /// Where a download the Save panel chose over an existing `chosen` file is written until
    /// it completes: macOS's safe-save folder on that volume (a sandboxed app picked a single
    /// file may not create files beside it), under the chosen name. nil when `chosen` is not
    /// an existing plain file. One another download is writing gets a stand-in too: WebKit
    /// drops a download sent to an existing file without a word, and `keepAside` sorts it out.
    package nonisolated static func panelReplacement(for chosen: URL, fm: FileManager = .default) -> URL? {
        guard (try? fm.attributesOfItem(atPath: chosen.path)[.type] as? FileAttributeType) == .typeRegular,
              let holder = try? fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                       appropriateFor: chosen, create: true) else { return nil }
        return holder.appendingPathComponent(chosen.lastPathComponent)
    }

    /// A Replace that cannot happen (the chosen file is locked, a folder now, or another
    /// download's): the finished `file` still leaves the temporary folder macOS empties, for
    /// a free name beside `chosen` ("report 2.pdf") or else in `fallback`. Never overwrites.
    /// nil leaves `file` where it is.
    package nonisolated static func keepAside(_ file: URL, near chosen: URL, or fallback: URL,
                                      fm: FileManager = .default, reserved: [URL] = []) -> URL? {
        for dir in [chosen.deletingLastPathComponent(), fallback] {
            let free = uniqueDestination(in: dir, suggested: chosen.lastPathComponent, fm: fm, reserved: reserved)
            if (try? fm.moveItem(at: file, to: free)) != nil { return free }
        }
        return nil
    }

    /// A server filename wins over the anchor's download attribute. Otherwise preserve
    /// that attribute, including its extension, rather than the URL's endpoint name. It is
    /// `unhidden` like the server's name, so a page's suggestion is never a hidden file.
    nonisolated static func saveAsFilename(anchor: String?, server: String, disposition: String?) -> String {
        let server = filenameWithoutBidiControls(server)
        if disposition?.range(of: #"(?:^|;)\s*filename\*?\s*="#,
                              options: [.regularExpression, .caseInsensitive]) != nil { return server }
        guard let anchor else { return server }
        let safe = unhidden(anchor)
            .replacingOccurrences(of: "/", with: "_", options: .literal).replacingOccurrences(of: "\\", with: "_", options: .literal)
        return safe.isEmpty ? server : safe
    }

    /// A site never names a hidden file (`.zshrc`, `.git`) in a download folder that may be
    /// home or a project: leading dots go, as in Chrome's generated names, after the bidi
    /// controls that could stand in front of one (`"\u{200E}.zshrc"`).
    nonisolated static func unhidden(_ name: String) -> String {
        FileName.safe(name)
    }

    /// Straight to the profile's download folder, never overwriting — unless the profile
    /// asks to be asked, in which case a save panel decides and cancelling it cancels the
    /// download rather than leaving a row that never starts.
    func decideDestination(for download: WKDownload, response: URLResponse,
                           suggestedFilename: String,
                           completionHandler: @escaping @MainActor (URL?) -> Void) {
        let pending = pendingDownloads[ObjectIdentifier(download)]
        let asked = extensionRequests.removeValue(forKey: ObjectIdentifier(download))
        var started: Item?
        defer { asked?.done(started.map { .success($0) } ?? .failure(ExtensionHost.Failure("Download canceled."))) }
        guard acceptsRetryOrigin(download),
              pending != nil || resuming[ObjectIdentifier(download)] != nil else {
            completionHandler(nil)
            return
        }
        // A resumed transfer must land back on its own partial file. Uniquifying here would
        // hand WebKit an empty "report 2.pdf" and restart from zero — exactly the silent
        // failure the brief forbids.
        if let entry = resuming.removeValue(forKey: ObjectIdentifier(download)) {
            guard items.contains(where: { $0 === entry }), entry.download === download,
                  entry.status.isLive else { completionHandler(nil); return }
            save()
            completionHandler(entry.url)
            return
        }
        if let reason = Self.refusal(status: (response as? HTTPURLResponse)?.statusCode ?? 200) {
            started = refuse(download, reason)
            started?.byExtension = asked?.by
            completionHandler(nil)
            return
        }
        let privateStore = privateSources.removeValue(forKey: ObjectIdentifier(download))
        let origin = origins.removeValue(forKey: ObjectIdentifier(download))
        var target = Self.uniqueDestination(in: destinationDirectory, suggested: Self.unhidden(suggestedFilename),
                                            reserved: Array(Self.pendingDestinations.values))
        let anchorFilename = saveAsDownloads.removeValue(forKey: ObjectIdentifier(download))
        let chosenByPanel = anchorFilename != nil || DownloadLocation.askEveryTime(for: profileID)
        var replaces: String?
        var replacesFile: URL?
        if chosenByPanel {
            let disposition = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
            let name = asked?.path?.last ?? Self.saveAsFilename(anchor: anchorFilename, server: Self.unhidden(suggestedFilename), disposition: disposition)
            guard let chosen = askWhereToSave(suggested: name,
                                              in: destinationDirectory) else {
                pendingDownloads[ObjectIdentifier(download)] = nil
                completionHandler(nil)      // cancelled: no file, and no row either
                return
            }
            target = chosen
            // WebKit never writes over an existing file. Replace is honoured once the
            // transfer completes, so a failed one leaves the old file as it was.
            if let stand = Self.panelReplacement(for: chosen) {
                target = stand
                replacesFile = chosen
            }
        } else if let asked, let path = asked.path {
            if let chosen = Self.extensionDestination(path, in: destinationDirectory, overwrite: asked.overwrite,
                                                      reserved: writing) {
                target = chosen.file
                replaces = chosen.replaces
            } else if FileManager.default.fileExists(atPath: destinationDirectory.path) {
                pendingDownloads[ObjectIdentifier(download)] = nil
                completionHandler(nil)      // a path out of the folder
                return
            }   // A missing folder: the check below says so on the row.
        }
        guard acceptsRetryOrigin(download), pendingDownloads[ObjectIdentifier(download)] != nil else {
            completionHandler(nil)
            return
        }
        pendingDownloads.removeValue(forKey: ObjectIdentifier(download))
        let entry = Item(download, name: target.lastPathComponent)
        entry.url = target
        entry.destinationBookmarkIsFile = chosenByPanel ? true : nil
        entry.destinationBookmark = DownloadLocation.bookmark(for: target, profileID: profileID,
                                                             selectedFile: chosenByPanel)
        entry.source = download.originalRequest?.url ?? response.url
        entry.transfer = response.url
        // A data: URL is the whole file, often a blob the page or extension read; the row and
        // downloads.json keep no copy of it.
        if entry.source?.scheme?.lowercased() == "data" { entry.source = nil }
        if entry.transfer?.scheme?.lowercased() == "data" { entry.transfer = nil }
        if let asked {
            entry.byExtension = asked.by
            entry.replaces = replaces
            entry.namedByExtension = asked.path != nil
        }
        entry.replacesFile = replacesFile
        entry.sourceMethod = download.originalRequest?.httpMethod
        entry.sourceWeb = origin?.web ?? download.webView
        if profileID == Profile.incognito.id {
            entry.privateStore = privateStore ?? download.webView?.configuration.websiteDataStore
        }
        entry.total = response.expectedContentLength > 0 ? response.expectedContentLength : 0
        entry.onProgress = { [weak self, weak entry] in
            if let entry {
                self?.captureFileGrant(entry)
                self?.capturePartialIdentity(entry)
            }
            self?.throttledSave()
        }
        items.insert(entry, at: 0)
        Self.pendingDestinations[entry.scopeOwner] = target
        save()
        started = entry
        // Some WebKit versions do not promptly report an unwritable destination.
        // Check automatic folders only: Save panels grant the selected file, not its parent.
        if !chosenByPanel {
            let parent = target.deletingLastPathComponent()
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory),
                  isDirectory.boolValue, FileManager.default.isWritableFile(atPath: parent.path) else {
                entry.unwatch()
                finish(entry, error: "The download folder is missing or not writable. Choose an available folder", resumeData: nil)
                completionHandler(nil)
                return
            }
        } else if FileManager.default.fileExists(atPath: target.path) {
            // A folder has that name, or no stand-in could be made. WebKit would drop the
            // download and never report it, leaving a row that runs forever.
            entry.unwatch()
            finish(entry, error: "“\(target.lastPathComponent)” is already there and could not be replaced", resumeData: nil)
            completionHandler(nil)
            return
        }
        completionHandler(target)
        if let window = origin?.window {
            NotificationCenter.default.post(name: DownloadFeedback.started,
                object: DownloadFeedback.Start(name: entry.name, profileID: profileID, window: window))
        }
    }

    /// The save panel, run where WebKit is waiting for an answer. Modal on purpose: the
    /// delegate's completion handler is the download, and there is nothing useful to do
    /// with the window until the user has said where the file goes.
    private func askWhereToSave(suggested: String, in directory: URL) -> URL? {
        let panel = NSSavePanel()
        let suggested = Self.filenameWithoutBidiControls(suggested)
        // Cut to what a disk takes, or Save would only complain that the name is too long.
        let (stem, ext) = FileName.parts(suggested.isEmpty ? "download" : suggested)
        panel.nameFieldStringValue = stem + ext
        panel.directoryURL = directory
        panel.canCreateDirectories = true
        panel.message = "Where should this download be saved?"
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// The PDF as it is on screen, not asked for again: a statement can be the answer to a form,
    /// or behind a sign-in that has run out.
    func savePDF(_ pdf: Data, suggestedFilename: String, source: URL?, from web: WKWebView) {
        let ask = DownloadLocation.askEveryTime(for: profileID), name = Self.unhidden(suggestedFilename)
        let place: URL? = ask ? askWhereToSave(suggested: name, in: destinationDirectory)
            : Self.uniqueDestination(in: destinationDirectory, suggested: name, reserved: writing)
        guard let target = place else { return }
        do { try pdf.write(to: target, options: .atomic) } catch {
            Toasts.show("Couldn’t save PDF", kind: .error, detail: error.localizedDescription)
            return
        }
        Self.quarantine(target, source: source, page: web.url, isPrivate: profileID == Profile.incognito.id)
        let size = Int64(pdf.count)
        let item = add(Record(name: target.lastPathComponent, destination: target,
                              source: source?.scheme?.lowercased() == "data" ? nil : source,
                              total: size, received: size, state: "done", completed: .now,
                              destinationBookmark: DownloadLocation.bookmark(for: target, profileID: profileID, selectedFile: ask),
                              destinationBookmarkIsFile: ask ? true : nil))
        NotificationCenter.default.post(name: DownloadFeedback.started,
            object: DownloadFeedback.Start(name: item.name, profileID: profileID, window: DownloadFeedback.host(of: web.window)))
        InteractionSounds.play(.complete)
    }

    func finishDownload(_ download: WKDownload) {
        resuming.removeValue(forKey: ObjectIdentifier(download))
        retryOrigins.removeValue(forKey: ObjectIdentifier(download))?.item.retryPending = false
        guard let i = item(for: download) else { return }
        Self.pendingDestinations[i.scopeOwner] = nil
        captureFileGrant(i)
        guard var destination = restoredDestination(i),
              let size = Self.validFileSize(destination, expected: i.total > 0 ? i.total : nil) else {
            i.unwatch()
            finish(i, error: "The downloaded file is unavailable or unreadable. Retry the download.", resumeData: nil)
            return
        }
        // Asked for the rest, a site can answer with an error page (an expired link), which
        // WebKit saves in the file's place. The whole file is never less than its first part.
        guard size >= i.resumedFrom else {
            i.unwatch()
            finish(i, error: "The site did not send the rest of this file", resumeData: nil)
            return
        }
        if let name = i.replaces {
            i.replaces = nil
            if let replaced = Self.replace(destination.deletingLastPathComponent().appendingPathComponent(name), with: destination,
                                           reserved: writing) {
                destination = replaced
                i.url = replaced
                i.name = Self.filenameWithoutBidiControls(name)
            }
        }
        if let chosen = i.replacesFile {
            i.replacesFile = nil
            let holder = destination.deletingLastPathComponent()
            let reserved = writing
            if let placed = Self.replace(chosen, with: destination, reserved: reserved)
                ?? Self.keepAside(destination, near: chosen, or: destinationDirectory, reserved: reserved) {
                destination = placed
                i.url = placed
                i.name = Self.filenameWithoutBidiControls(placed.lastPathComponent)
                i.destinationBookmark = ScopedPaths.bookmarkForLater(placed) ?? i.destinationBookmark
            }
            _ = rmdir(holder.path)      // the stand-in folder, only once empty
        }
        Self.quarantine(destination, source: i.source, page: i.sourceWeb?.url,
                        isPrivate: profileID == Profile.incognito.id)
        if !i.namedByExtension, i.destinationBookmarkIsFile != true { TidyHooks.tidyDownload(download, self) }     // before unwatch() nils out item.download
        i.unwatch()
        i.state = .done
        i.status = .done
        i.fraction = 1
        // The file on disk is the only byte count that cannot be wrong.
        i.received = size
        i.total = size
        i.completed = .now
        i.partialIdentity = nil
        deleteResume(i)
        save()
        InteractionSounds.play(.complete)
    }
}
