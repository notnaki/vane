import AppKit
import Darwin

/// System screenshots (⌘⇧3, ⌘⇧4, ⌘⇧5) in Media, ready to drag onto a page. Opt-in.
///
/// The sandbox can only see Downloads, and macOS saves screenshots to the Desktop or to
/// whatever the Screenshot app's Options say, so turning this on is choosing that folder.
/// A screenshot is a file in it carrying the `kMDItemIsScreenCapture` attribute macOS writes
/// on every capture — no Spotlight query, so a folder Spotlight skips still works.
///
/// Rows go into the default profile's list. Media already shows every regular profile's
/// rows together, so that is everywhere but private windows, which never see them.
/// The file stays where macOS put it: the row points at it, like any finished download.
///
/// ponytail: one directory watch and a high-water mark of the newest capture listed. Only
/// captures newer than the mark are added, so turning this on does not import the Desktop's
/// history, a capture taken while Vane was closed shows up at the next launch, and a row the
/// history cap trimmed never comes back. Ceiling: a capture whose file lands after a newer
/// one (a floating thumbnail still showing) is skipped; key the mark per file if that bites.
@MainActor package enum Screenshots {
    static let folderKey = "screenshotFolder"
    static let seenKey = "screenshotsSeenUntil"
    nonisolated static let attribute = "com.apple.metadata:kMDItemIsScreenCapture"

    private static var source: DispatchSourceFileSystemObject?
    private static var pending: Task<Void, Never>?

    static var isOn: Bool { !ScopedPaths.savedChoices(folderKey).isEmpty }

    /// The folder picker that turns this on. Nil when cancelled or refused.
    static func choose() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        panel.prompt = "Choose"
        panel.message = "Choose the folder your screenshots are saved to. It is the Desktop unless you changed it in the Screenshot app’s Options."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        guard ScopedPaths.replace(url, at: folderKey) else {
            let alert = NSAlert()
            alert.messageText = "Could not use this folder"
            alert.informativeText = "Choose a folder Vane can reopen after relaunch."
            alert.runModal()
            return nil
        }
        UserDefaults.vane.set(Date.now, forKey: seenKey)
        watch()
        return url
    }

    /// Rows already listed stay; they are ordinary finished files now.
    static func turnOff() {
        stop()
        ScopedPaths.replace(nil, at: folderKey)
        UserDefaults.vane.removeObject(forKey: seenKey)
    }

    /// At launch, and after a folder is chosen. Catches up first, then watches.
    package static func watch() {
        stop()
        guard let folder = ScopedPaths.availableURL(folderKey) else { return }
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        watcher.setEventHandler { MainActor.assumeIsolated { scanSoon() } }
        watcher.setCancelHandler { close(fd) }
        watcher.resume()
        source = watcher
        scan(folder)
    }

    private static func stop() {
        source?.cancel()
        source = nil
        pending?.cancel()
        pending = nil
    }

    /// screencapture writes a hidden file and renames it, and the attribute may trail the
    /// rename; a second's settle keeps a burst of folder events to one scan.
    private static func scanSoon() {
        pending?.cancel()
        pending = Task {
            guard (try? await Task.sleep(for: .seconds(1))) != nil,
                  let folder = ScopedPaths.availableURL(folderKey) else { return }
            scan(folder)
        }
    }

    private static func scan(_ folder: URL) {
        guard let grant = ScopedPaths.savedChoices(folderKey).first?.data else { return }
        let since = UserDefaults.vane.object(forKey: seenKey) as? Date ?? .now
        let found = captures(in: folder, after: since)
        guard let newest = found.last?.created else { return }
        let downloads = Downloads.manager(for: ProfileManager.defaultID)
        for shot in found { downloads.addScreenshot(shot.url, created: shot.created, grant: grant) }
        UserDefaults.vane.set(newest, forKey: seenKey)
    }

    /// Screenshots in `folder` created after `date`, oldest first.
    nonisolated static func captures(in folder: URL, after date: Date) -> [(url: URL, created: Date)] {
        let keys: Set<URLResourceKey> = [.creationDateKey, .isRegularFileKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)) ?? []
        return files.compactMap { url -> (url: URL, created: Date)? in
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true,
                  let created = values.creationDate, created > date,
                  getxattr(url.path, attribute, nil, 0, 0, 0) > 0 else { return nil }
            return (url, created)
        }.sorted { $0.created < $1.created }
    }
}

extension Downloads {
    /// A finished row for a file macOS wrote. `grant` is the folder's bookmark, so the row
    /// reopens the file after relaunch the way a download's row reopens its folder.
    func addScreenshot(_ file: URL, created: Date, grant: Data?) {
        let path = file.standardizedFileURL.path
        guard !items.contains(where: { $0.url?.standardizedFileURL.path == path }) else { return }
        let size = Self.validFileSize(file) ?? 0
        add(Record(name: file.lastPathComponent, destination: file, total: size, received: size,
                   state: "done", completed: created, destinationBookmark: grant, started: created, screenshot: true))
    }
}
