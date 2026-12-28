import vane
import VaneDownloads
import VaneCore
import AppKit
import WebKit
import CryptoKit
import ImageIO
import Darwin

@MainActor extension Downloads {
    // MARK: Offline check

    /// Everything here runs against throwaway temp directories: never the real
    /// Application Support folder, never ~/Downloads, never the network.
    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("vane-downloads-\(UUID().uuidString)")
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // --- Unique filename policy (pre-existing behaviour, must not regress) ---
        let dl = root.appendingPathComponent("dl", isDirectory: true)
        try? fm.createDirectory(at: dl, withIntermediateDirectories: true)
        assert("a free name is used as-is",
               uniqueDestination(in: dl, suggested: "report.pdf").lastPathComponent == "report.pdf")
        try? Data("a".utf8).write(to: dl.appendingPathComponent("report.pdf"))
        assert("report.pdf becomes report 2.pdf",
               uniqueDestination(in: dl, suggested: "report.pdf").lastPathComponent == "report 2.pdf")
        try? Data("b".utf8).write(to: dl.appendingPathComponent("report 2.pdf"))
        assert("...and then report 3.pdf",
               uniqueDestination(in: dl, suggested: "report.pdf").lastPathComponent == "report 3.pdf")
        try? Data("c".utf8).write(to: dl.appendingPathComponent("notes"))
        assert("an extensionless name still uniquifies",
               uniqueDestination(in: dl, suggested: "notes").lastPathComponent == "notes 2")
        fm.createFile(atPath: dl.appendingPathComponent("logs.tar.gz").path, contents: Data())
        assert("a second archive keeps both its extensions",
               uniqueDestination(in: dl, suggested: "logs.tar.gz").lastPathComponent == "logs 2.tar.gz")
        assert("a slash in the suggested name cannot escape the directory",
               uniqueDestination(in: dl, suggested: "a/b.txt").deletingLastPathComponent().path == dl.path)
        assert("an empty suggested name falls back to 'download'",
               uniqueDestination(in: dl, suggested: "").lastPathComponent == "download")
        for letter in ["a", "ş", "😀"] {
            let long = uniqueDestination(in: dl, suggested: String(repeating: letter, count: 300) + ".tar.gz")
            assert("a name too long for the disk is cut before its extension (\(letter))",
                   long.lastPathComponent.hasSuffix(letter.decomposedStringWithCanonicalMapping + ".tar.gz")
                       && fm.createFile(atPath: long.path, contents: Data()))
        }

        // --- Save panel Replace: written aside, swapped in only once complete ---
        let old = dl.appendingPathComponent("report.pdf")
        assert("a Save panel on a missing file needs no stand-in",
               panelReplacement(for: dl.appendingPathComponent("fresh.pdf")) == nil)
        if let stand = panelReplacement(for: old) {
            // A live Replace row, restored as after a relaunch: its chosen file stays reserved.
            let replaceRoot = root.appendingPathComponent("replace", isDirectory: true)
            try? fm.createDirectory(at: replaceRoot, withIntermediateDirectories: true)
            var row = Record(name: "report.pdf", destination: stand, state: "running")
            row.replacesFile = old
            let replacing = Downloads(profileID: ProfileManager.defaultID, directory: replaceRoot, sandboxed: true)
            replacing.add(row)
            assert("a Replace's chosen file is saved with its row",
                   Downloads(profileID: ProfileManager.defaultID, directory: replaceRoot, sandboxed: true)
                       .items.first?.replacesFile == old)
            let reserved = replacing.writing
            if let second = panelReplacement(for: old) {
                try? Data("second".utf8).write(to: second)
                let aside = replace(old, with: second, reserved: reserved) == nil
                    ? keepAside(second, near: old, or: root, reserved: reserved) : nil
                assert("a second Replace of the same file ends beside it while the first still writes",
                       aside.map { $0 != old && (try? Data(contentsOf: $0)) == Data("second".utf8) } == true
                           && (try? Data(contentsOf: old)) == Data("a".utf8))
                if let aside { try? fm.removeItem(at: aside) }
                try? fm.removeItem(at: second.deletingLastPathComponent())
            } else {
                assert("a second Replace of the same file gets its own stand-in", false)
            }
            assert("an extension's overwrite of a file another download replaces takes a free name",
                   extensionDestination(["report.pdf"], in: dl, overwrite: true, reserved: reserved)
                       .map { $0.file.lastPathComponent != "report.pdf" && $0.replaces == nil } == true)
            assert("Replace writes to a free stand-in under the chosen name",
                   stand != old && stand.lastPathComponent == "report.pdf" && !fm.fileExists(atPath: stand.path))
            assert("until the download completes the old file is untouched",
                   (try? Data(contentsOf: old)) == Data("a".utf8))
            try? Data("new".utf8).write(to: stand)
            assert("a completed download takes the chosen file's place",
                   replace(old, with: stand) == old && (try? Data(contentsOf: old)) == Data("new".utf8))
            try? fm.removeItem(at: stand.deletingLastPathComponent())
            // A swap that cannot happen: the chosen file became a folder meanwhile.
            let gone = dl.appendingPathComponent("swapped.pdf")
            try? Data("x".utf8).write(to: gone)
            if let aside = panelReplacement(for: gone) {
                try? fm.removeItem(at: gone)
                try? fm.createDirectory(at: gone, withIntermediateDirectories: true)
                try? Data("new".utf8).write(to: aside)
                let kept = replace(gone, with: aside) == nil
                    ? keepAside(aside, near: gone, or: root) : nil
                assert("a failed swap moves the download beside the chosen file under a free name",
                       kept?.lastPathComponent == "swapped 2.pdf" && kept?.deletingLastPathComponent().path == dl.path
                           && (try? Data(contentsOf: kept!)) == Data("new".utf8))
                var isFolder: ObjCBool = false
                assert("a failed swap leaves what is at the chosen path alone",
                       fm.fileExists(atPath: gone.path, isDirectory: &isFolder) && isFolder.boolValue)
                try? fm.removeItem(at: aside.deletingLastPathComponent())
            } else {
                assert("a failed swap gets a stand-in", false)
            }
        } else {
            assert("a Save panel's Replace gets a stand-in", false)
        }

        // --- Persistence round-trip ---
        let file = dl.appendingPathComponent("kept.zip")
        try? Data("payload".utf8).write(to: file)
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        let incognito = Downloads(profileID: Profile.incognito.id, directory: root, sandboxed: true)
        incognito.add(Record(name: "private.zip", destination: file,
                             source: URL(string: "https://private.example/file"), state: "done"))
        assert("incognito downloads remain available during the session", incognito.items.count == 1)
        assert("incognito download records never create an index",
               !fm.fileExists(atPath: listURL(for: Profile.incognito.id, in: root).path))
        if let item = incognito.items.first {
            let data = Data("private resume fixture".utf8)
            incognito.writeResume(data, for: item)
            assert("incognito downloads can resume from memory", incognito.readResume(item) == data)
            assert("incognito resume data never creates a directory",
                   !fm.fileExists(atPath: resumeDir(for: Profile.incognito.id, in: root).path))
            incognito.deleteResume(item)
            assert("forgetting private resume data removes it from memory",
                   incognito.readResume(item) == nil && item.resumeFile == nil)
        }
        assert("a fresh incognito download manager restores no records",
               Downloads(profileID: Profile.incognito.id, directory: root, sandboxed: true).items.isEmpty)
        let d = Downloads(profileID: ProfileManager.defaultID, directory: root, sandboxed: true)
        assert("a fresh profile starts with an empty list", d.items.isEmpty)
        d.add(Record(name: "kept.zip", destination: file,
                     source: URL(string: "https://example.com/kept.zip"),
                     total: 7, received: 7, state: "done", completed: when))
        assert("the index is written where the profile suffix says it goes",
               fm.fileExists(atPath: listURL(for: defaultProfile, in: root).path)
               && listURL(for: defaultProfile, in: root).lastPathComponent == "downloads.json")

        let again = Downloads(profileID: ProfileManager.defaultID, directory: root, sandboxed: true)
        let back = again.items.first
        assert("a finished download survives a relaunch", again.items.count == 1)
        assert("filename, destination and source round-trip",
               back?.name == "kept.zip" && back?.url == file
               && back?.source?.absoluteString == "https://example.com/kept.zip")
        assert("byte size and bytes received round-trip", back?.total == 7 && back?.received == 7)
        assert("the completion date round-trips", back?.completed == when)
        assert("a restored finished download reads as done",
               back?.status == .done && back?.state == .done)

        // --- Missing file detection ---
        try? fm.removeItem(at: file)
        let afterDelete = Downloads(profileID: ProfileManager.defaultID, directory: root, sandboxed: true)
        assert("a file deleted since the download is detected on load",
               afterDelete.items.first?.status == .missing)
        assert("a missing file is not offered as done, so no broken Show in Finder",
               afterDelete.items.first?.state != .done)
        afterDelete.reveal(afterDelete.items[0])
        assert("reveal on a missing file marks the row instead of opening Finder",
               afterDelete.items.first?.status == .missing)
        try? Data("payload".utf8).write(to: file)
        afterDelete.refreshMissing()
        assert("putting the file back makes the row whole again",
               afterDelete.items.first?.status == .done && afterDelete.items.first?.state == .done)

        // --- Interrupted-by-quitting ---
        let quitRoot = root.appendingPathComponent("quit", isDirectory: true)
        try? fm.createDirectory(at: quitRoot, withIntermediateDirectories: true)
        let partial = quitRoot.appendingPathComponent("big.iso")
        try? Data(repeating: 0x41, count: 1024).write(to: partial)
        let blob = quitRoot.appendingPathComponent("blob.resume")
        try? (try! PropertyListSerialization.data(fromPropertyList: ["fixture": "resume"], format: .binary, options: 0)).write(to: blob)

        // A row still marked "running" on disk: the process died mid-transfer, so the
        // index is written by hand rather than through `add`, which is what a crash does.
        func plant(_ records: [Record], in dir: URL) {
            try? JSONEncoder().encode(records).write(to: listURL(for: defaultProfile, in: dir))
        }
        // A saved folder bookmark must reopen old rows even after the profile chooses a
        // different download folder. The stale destination paths stand in for a moved
        // folder; the bookmark resolves to its actual location.
        let scopedRoot = root.appendingPathComponent("scoped-history", isDirectory: true)
        let previous = scopedRoot.appendingPathComponent("previous", isDirectory: true)
        let current = scopedRoot.appendingPathComponent("current", isDirectory: true)
        try? fm.createDirectory(at: previous, withIntermediateDirectories: true)
        try? fm.createDirectory(at: current, withIntermediateDirectories: true)
        let oldFinished = previous.appendingPathComponent("finished.zip")
        let oldPartial = previous.appendingPathComponent("partial.iso")
        try? Data("done".utf8).write(to: oldFinished)
        try? Data("half".utf8).write(to: oldPartial)
        var pausedHistory = Record(name: "partial.iso",
                                   destination: current.appendingPathComponent("partial.iso"),
                                   state: "paused")
        pausedHistory.resumeFile = "\(pausedHistory.id.uuidString).resume"
        let savedHistory = [Record(name: "finished.zip",
                                   destination: current.appendingPathComponent("finished.zip"),
                                   state: "done"), pausedHistory]
        let oldBookmark = (try? previous.bookmarkData(options: .withSecurityScope))
            ?? (try? previous.bookmarkData())
        if let oldBookmark,
           let encoded = try? JSONEncoder().encode(savedHistory),
           var rows = try? JSONSerialization.jsonObject(with: encoded) as? [[String: Any]] {
            for i in rows.indices { rows[i]["destinationBookmark"] = oldBookmark.base64EncodedString() }
            if let data = try? JSONSerialization.data(withJSONObject: rows) {
                try? data.write(to: listURL(for: defaultProfile, in: scopedRoot))
            }
        }
        let scopedResume = resumeDir(for: defaultProfile, in: scopedRoot)
        try? fm.createDirectory(at: scopedResume, withIntermediateDirectories: true)
        try? (try! PropertyListSerialization.data(fromPropertyList: ["fixture": "resume"], format: .binary, options: 0))
            .write(to: scopedResume.appendingPathComponent(pausedHistory.resumeFile!))
        let oldHistory = Downloads(profileID: defaultProfile, directory: scopedRoot, sandboxed: true)
        let finishedHistory = oldHistory.items.first { $0.name == "finished.zip" }
        let resumableHistory = oldHistory.items.first { $0.name == "partial.iso" }
        assert("a prior folder bookmark keeps a finished download available",
               finishedHistory?.status == .done
                   && finishedHistory?.url?.resolvingSymlinksInPath().path
                       == oldFinished.resolvingSymlinksInPath().path)
        assert("a prior folder bookmark relocates the partial file",
               resumableHistory?.url?.resolvingSymlinksInPath().path
                   == oldPartial.resolvingSymlinksInPath().path)
        assert("a prior folder bookmark keeps a partial download resumable",
               resumableHistory.map { oldHistory.canResume($0) } == true)
        var savePanelRecord = Record(name: "finished.zip", destination: oldFinished, state: "done")
        savePanelRecord.destinationBookmarkIsFile = true
        let savePanelItem = oldHistory.add(savePanelRecord)
        oldHistory.captureFileGrant(savePanelItem)
        oldHistory.save()
        let fileGrantRecord = (try? Data(contentsOf: listURL(for: defaultProfile, in: scopedRoot)))
            .flatMap { try? JSONDecoder().decode([Record].self, from: $0) }?
            .first { $0.id == savePanelItem.id }
        assert("a new Save panel file gains a bookmark once WebKit creates it",
               fileGrantRecord?.destinationBookmark != nil
                   && fileGrantRecord?.destinationBookmarkIsFile == true)
        assert("a saved file grant restores the file itself after reload",
               Downloads(profileID: defaultProfile, directory: scopedRoot, sandboxed: true)
                   .items.first { $0.id == savePanelItem.id }?.status == .done)
        let migrationSuite = "vane.download-history-migration.\(UUID().uuidString)"
        if let choices = UserDefaults(suiteName: migrationSuite) {
            defer { UserDefaults.dropScratchSuite(migrationSuite) }
            let migrationRoot = root.appendingPathComponent("migration", isDirectory: true)
            try? fm.createDirectory(at: migrationRoot, withIntermediateDirectories: true)
            plant([Record(name: "finished.zip", destination: oldFinished, state: "done")],
                  in: migrationRoot)
            DownloadLocation.setDirectory(previous, for: defaultProfile, defaults: choices)
            _ = Downloads(profileID: defaultProfile, directory: migrationRoot, sandboxed: true,
                          locationDefaults: choices)
            let updated = (try? Data(contentsOf: listURL(for: defaultProfile, in: migrationRoot)))
                .flatMap { try? JSONDecoder().decode([Record].self, from: $0) }
            assert("older rows in the selected folder gain a bookmark before the choice changes",
                   updated?.first?.destinationBookmark != nil)

            // A manager can have loaded while its old choice was unavailable. Selecting
            // that folder again must repair its already-loaded rows as well as the index.
            let laterID = UUID()
            let laterRoot = root.appendingPathComponent("late-migration", isDirectory: true)
            let laterFolder = root.appendingPathComponent("late-selected", isDirectory: true)
            try? fm.createDirectory(at: laterRoot, withIntermediateDirectories: true)
            let later = laterFolder.appendingPathComponent("late.zip")
            try? fm.createDirectory(at: laterFolder, withIntermediateDirectories: true)
            try? Data("late".utf8).write(to: later)
            try? JSONEncoder().encode([Record(name: "late.zip", destination: later, state: "done")])
                .write(to: listURL(for: laterID, in: laterRoot))
            try? fm.removeItem(at: laterFolder)
            let loaded = Downloads(profileID: laterID, directory: laterRoot, sandboxed: true,
                                   locationDefaults: choices)
            Downloads.cache[laterID] = loaded
            defer { Downloads.cache[laterID] = nil }
            let beforeChoice = loaded.items.first?.destinationBookmark == nil
            try? fm.createDirectory(at: laterFolder, withIntermediateDirectories: true)
            try? Data("late".utf8).write(to: later)
            let selectedAgain = DownloadLocation.setDirectory(laterFolder, for: laterID, defaults: choices)
            let repaired = (try? Data(contentsOf: listURL(for: laterID, in: laterRoot)))
                .flatMap { try? JSONDecoder().decode([Record].self, from: $0) }
            assert("reselecting a folder stores its grant", selectedAgain)
            assert("reselecting a folder starts with an ungranted loaded row", beforeChoice)
            assert("reselecting a folder backfills the loaded row",
                   loaded.items.first?.destinationBookmark != nil)
            assert("reselecting a folder persists the repaired row",
                   repaired?.first?.destinationBookmark != nil)

            let uncachedID = UUID()
            let uncachedRoot = root.appendingPathComponent("uncached-migration", isDirectory: true)
            let oldFolder = root.appendingPathComponent("uncached-old", isDirectory: true)
            let newFolder = root.appendingPathComponent("uncached-new", isDirectory: true)
            try? fm.createDirectory(at: uncachedRoot, withIntermediateDirectories: true)
            try? fm.createDirectory(at: oldFolder, withIntermediateDirectories: true)
            try? fm.createDirectory(at: newFolder, withIntermediateDirectories: true)
            let oldFile = oldFolder.appendingPathComponent("legacy.zip")
            try? Data("old".utf8).write(to: oldFile)
            _ = DownloadLocation.setDirectory(oldFolder, for: uncachedID, defaults: choices,
                                              historyDirectory: uncachedRoot)
            try? JSONEncoder().encode([Record(name: "legacy.zip", destination: oldFile,
                                               state: "done")])
                .write(to: listURL(for: uncachedID, in: uncachedRoot))
            assert("settings-first change starts without a cached download manager",
                   Downloads.cache[uncachedID] == nil)
            _ = DownloadLocation.setDirectory(newFolder, for: uncachedID, defaults: choices,
                                              historyDirectory: uncachedRoot)
            let uncachedRows = (try? Data(contentsOf: listURL(for: uncachedID, in: uncachedRoot)))
                .flatMap { try? JSONDecoder().decode([Record].self, from: $0) }
            assert("settings-first change preserves old legacy row grant before replacing it",
                   uncachedRows?.first?.destinationBookmark != nil)
            assert("settings-first migrated row reopens after the old choice is gone",
                   Downloads(profileID: uncachedID, directory: uncachedRoot, sandboxed: true,
                             locationDefaults: choices).items.first?.status == .done)

            let disconnectedID = UUID()
            let disconnectedRoot = root.appendingPathComponent("disconnected-migration", isDirectory: true)
            let disconnectedOld = root.appendingPathComponent("disconnected-old", isDirectory: true)
            let disconnectedNew = root.appendingPathComponent("disconnected-new", isDirectory: true)
            try? fm.createDirectory(at: disconnectedRoot, withIntermediateDirectories: true)
            try? fm.createDirectory(at: disconnectedOld, withIntermediateDirectories: true)
            try? fm.createDirectory(at: disconnectedNew, withIntermediateDirectories: true)
            let disconnectedFile = disconnectedOld.appendingPathComponent("return.zip")
            try? Data("return".utf8).write(to: disconnectedFile)
            _ = DownloadLocation.setDirectory(disconnectedOld, for: disconnectedID,
                                              defaults: choices, historyDirectory: disconnectedRoot)
            let oldGrant = (choices.array(forKey: DownloadLocation.directoryKey(disconnectedID))
                            as? [Data])?.first
            try? JSONEncoder().encode([Record(name: "return.zip", destination: disconnectedFile,
                                               state: "done")])
                .write(to: listURL(for: disconnectedID, in: disconnectedRoot))
            try? fm.removeItem(at: disconnectedOld)
            _ = DownloadLocation.setDirectory(disconnectedNew, for: disconnectedID,
                                              defaults: choices, historyDirectory: disconnectedRoot)
            let disconnectedRows = (try? Data(contentsOf: listURL(for: disconnectedID,
                                                                    in: disconnectedRoot)))
                .flatMap { try? JSONDecoder().decode([Record].self, from: $0) }
            let pendingOld = (choices.array(forKey: DownloadLocation.pendingDirectoryKey(disconnectedID))
                              as? [Data]) ?? []
            assert("changing folders while the old volume is absent retains its raw grant",
                   oldGrant != nil && (disconnectedRows?.first?.destinationBookmark == oldGrant
                                       || pendingOld.contains(oldGrant!)))
            assert("absent-folder grant attaches immediately when its path still resolves",
                   oldGrant.flatMap(ScopedPaths.bookmarkedURL) == nil
                       || disconnectedRows?.first?.destinationBookmark == oldGrant)
            try? fm.createDirectory(at: disconnectedOld, withIntermediateDirectories: true)
            try? Data("return".utf8).write(to: disconnectedFile)
            let reconnected = Downloads(profileID: disconnectedID, directory: disconnectedRoot,
                                        sandboxed: true, locationDefaults: choices)
            let stillPending = (choices.array(forKey: DownloadLocation.pendingDirectoryKey(disconnectedID))
                                as? [Data]) ?? []
            assert("old grant remains recoverable if a recreated folder has a new identity",
                   reconnected.items.first?.destinationBookmark == oldGrant
                       || (oldGrant != nil && stillPending.contains(oldGrant!)))

            // A restored volume retains its file identity. Seed a resolvable pending
            // bookmark directly so the later-load migration can be checked without a mount.
            let pendingID = UUID()
            let pendingRoot = root.appendingPathComponent("pending-migration", isDirectory: true)
            let pendingFolder = root.appendingPathComponent("pending-restored", isDirectory: true)
            try? fm.createDirectory(at: pendingRoot, withIntermediateDirectories: true)
            try? fm.createDirectory(at: pendingFolder, withIntermediateDirectories: true)
            let pendingFile = pendingFolder.appendingPathComponent("restored.zip")
            try? Data("ready".utf8).write(to: pendingFile)
            let pendingGrant = ScopedPaths.bookmarkForLater(pendingFolder)
            choices.set(pendingGrant.map { [$0] }, forKey: DownloadLocation.pendingDirectoryKey(pendingID))
            try? JSONEncoder().encode([Record(name: "restored.zip", destination: pendingFile,
                                               state: "done")])
                .write(to: listURL(for: pendingID, in: pendingRoot))
            let pendingRecovered = Downloads(profileID: pendingID, directory: pendingRoot,
                                             sandboxed: true, locationDefaults: choices)
            assert("a pending old grant attaches to its legacy row after resolution",
                   pendingGrant != nil && pendingRecovered.items.first?.destinationBookmark == pendingGrant
                       && pendingRecovered.items.first?.status == .done)
            assert("resolved pending grant is removed from preferences after migration",
                   choices.object(forKey: DownloadLocation.pendingDirectoryKey(pendingID)) == nil)
        } else {
            assert("a throwaway migration defaults suite is available", false)
        }
        try? fm.removeItem(at: previous)
        if let finishedHistory { oldHistory.reveal(finishedHistory) }
        assert("an unavailable historical folder marks its finished row missing",
               finishedHistory?.status == .missing)
        let pausedWhileDisconnected = resumableHistory.map { oldHistory.resume($0) } == false
        assert("an unavailable historical folder keeps its partial transfer paused",
               pausedWhileDisconnected && resumableHistory?.status == .paused)
        assert("an unavailable historical folder keeps its resume blob",
               fm.fileExists(atPath: scopedResume
                   .appendingPathComponent(pausedHistory.resumeFile!).path))
        var live = Record(name: "big.iso", destination: partial, total: 1_000_000,
                          received: 1024, state: "running")
        plant([live], in: quitRoot)
        let deadReload = Downloads(profileID: ProfileManager.defaultID, directory: quitRoot, sandboxed: true)
        assert("a 'running' row with no resume data comes back as failed, not running",
               deadReload.items.first?.status == .failed)
        assert("...and says it was interrupted",
               deadReload.items.first?.state == .failed("Interrupted by quitting"))
        assert("a dead row is never offered as resumable",
               deadReload.canResume(deadReload.items[0]) == false)

        // Same row, but a resume blob survived the quit.
        let resumeHome = resumeDir(for: defaultProfile, in: quitRoot)
        try? fm.createDirectory(at: resumeHome, withIntermediateDirectories: true)
        live.resumeFile = "\(live.id.uuidString).resume"
        try? fm.copyItem(at: blob, to: resumeHome.appendingPathComponent(live.resumeFile!))
        plant([live], in: quitRoot)
        let liveReload = Downloads(profileID: ProfileManager.defaultID, directory: quitRoot, sandboxed: true)
        assert("a 'running' row with resume data comes back paused, not running",
               liveReload.items.first?.status == .paused)
        assert("a download interrupted by quitting is offered for resume",
               liveReload.canResume(liveReload.items[0]))

        // --- Resume-data staleness ---
        assert("no resume data blocks the resume",
               resumeBlocker(destination: partial, resumeData: nil) != nil)
        assert("empty resume data blocks the resume",
               resumeBlocker(destination: partial, resumeData: Data()) != nil)
        assert("resume data that is not a keyed archive blocks the resume",
               resumeBlocker(destination: partial, resumeData: Data(repeating: 0xFF, count: 128)) != nil)
        let good = try? Data(contentsOf: blob)
        assert("intact resume data plus an intact partial file permits the resume",
               resumeBlocker(destination: partial, resumeData: good) == nil)
        try? fm.removeItem(at: partial)
        assert("a deleted partial file blocks the resume rather than restarting from zero",
               resumeBlocker(destination: partial, resumeData: good) != nil)
        let stale = liveReload.items[0]
        assert("resume() refuses when the partial file is gone", liveReload.resume(stale) == false)
        assert("a refused resume says why, in words",
               { if case .failed(let why) = stale.state { return why.contains("partial file") }; return false }())
        assert("a refused resume stops offering itself", liveReload.canResume(stale) == false)
        assert("a refused resume drops the useless blob",
               !fm.fileExists(atPath: resumeHome.appendingPathComponent("\(stale.id.uuidString).resume").path))

        // --- Per-profile isolation ---
        let workID = UUID()
        let work = Downloads(profileID: workID, directory: root, sandboxed: true)
        work.add(Record(name: "work-only.csv", destination: dl.appendingPathComponent("work-only.csv"),
                        state: "done"))
        assert("a second profile's list is stored under its own name",
               listURL(for: workID, in: root).lastPathComponent
                   == "downloads-\(workID.uuidString.lowercased()).json")
        assert("a download made in one profile does not appear in another",
               Downloads(profileID: ProfileManager.defaultID, directory: root, sandboxed: true)
                   .items.map(\.name) == ["kept.zip"])
        assert("...and the other profile sees only its own",
               Downloads(profileID: workID, directory: root, sandboxed: true)
                   .items.map(\.name) == ["work-only.csv"])
        assert("resume blobs are per profile too",
               resumeDir(for: workID, in: root) != resumeDir(for: defaultProfile, in: root))
        forget(workID, in: root)
        assert("forgetting a profile deletes its list",
               !fm.fileExists(atPath: listURL(for: workID, in: root).path))
        assert("forgetting a profile leaves the other profile's list alone",
               fm.fileExists(atPath: listURL(for: defaultProfile, in: root).path))

        // --- History cap and clear ---
        let capRoot = root.appendingPathComponent("cap", isDirectory: true)
        try? fm.createDirectory(at: capRoot, withIntermediateDirectories: true)
        let capped = Downloads(profileID: ProfileManager.defaultID, directory: capRoot, sandboxed: true)
        // add() inserts at the front, so #0 is the oldest and #(n-1) the newest.
        for n in 0..<(historyLimit + 25) {
            capped.add(Record(name: "f\(n)", destination: capRoot.appendingPathComponent("f\(n)"),
                              state: "done"))
        }
        assert("history is capped at the stated limit", capped.items.count == historyLimit)
        assert("the cap drops the oldest, keeps the newest",
               capped.items.first?.name == "f\(historyLimit + 24)"
               && capped.items.last?.name == "f25")
        assert("the cap survives a relaunch",
               Downloads(profileID: ProfileManager.defaultID, directory: capRoot, sandboxed: true)
                   .items.count == historyLimit)
        // A live row must be exempt: evicting it would strand a resumable transfer.
        var pausedRec = Record(name: "half.iso", destination: capRoot.appendingPathComponent("half.iso"),
                               state: "paused")
        pausedRec.reason = "Paused"
        capped.items.append(capped.add(pausedRec))  // once at the front, once at the very back
        capped.items.removeFirst()
        capped.save()
        assert("a paused row is exempt from the cap",
               capped.items.contains { $0.name == "half.iso" })
        capped.clear()
        assert("clear empties the history", capped.items.count == 1)
        assert("clear keeps a paused download, which is the only handle on it",
               capped.items.first?.name == "half.iso")
        assert("clear survives a relaunch",
               Downloads(profileID: ProfileManager.defaultID, directory: capRoot, sandboxed: true)
                   .items.map(\.name) == ["half.iso"])

        let scopeRoot = root.appendingPathComponent("row-scopes", isDirectory: true)
        let scopedFiles = scopeRoot.appendingPathComponent("files", isDirectory: true)
        try? fm.createDirectory(at: scopedFiles, withIntermediateDirectories: true)
        let sharedGrant = ScopedPaths.bookmarkForLater(scopedFiles)
        if let sharedGrant {
            let firstFile = scopedFiles.appendingPathComponent("first.txt")
            let secondFile = scopedFiles.appendingPathComponent("second.txt")
            try? Data("one".utf8).write(to: firstFile)
            try? Data("two".utf8).write(to: secondFile)
            let first = Record(name: "first.txt", destination: firstFile, state: "done",
                               destinationBookmark: sharedGrant)
            let second = Record(name: "second.txt", destination: secondFile, state: "done",
                                destinationBookmark: sharedGrant)
            try? fm.createDirectory(at: scopeRoot, withIntermediateDirectories: true)
            try? JSONEncoder().encode([first, second])
                .write(to: listURL(for: defaultProfile, in: scopeRoot))
            let scoped = Downloads(profileID: defaultProfile, directory: scopeRoot, sandboxed: true)
            assert("two history rows share a started folder scope",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == 2)
            let scopeSuite = "vane.download-scope-owners.\(UUID().uuidString)"
            if let scopeChoices = UserDefaults(suiteName: scopeSuite) {
                defer { UserDefaults.dropScratchSuite(scopeSuite) }
                _ = ScopedPaths.replace(scopedFiles, at: "chosen", in: scopeChoices)
                assert("a preference and two rows share one folder scope",
                       ScopedPaths.activeOwnerCount(for: scopedFiles) == 3)
                _ = ScopedPaths.replace(nil, at: "chosen", in: scopeChoices)
                assert("replacing the preference keeps both row leases alive",
                       ScopedPaths.activeOwnerCount(for: scopedFiles) == 2)
            } else {
                assert("a scope-owner defaults suite is available", false)
            }
            if let firstItem = scoped.items.first(where: { $0.id == first.id }) { scoped.forget(firstItem) }
            assert("forgetting one row leaves its sibling's scope active",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == 1)
            scoped.clear()
            assert("clearing history releases the final row scope",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == 0)

            let cappedRecords = (0...historyLimit).map { number in
                Record(name: "old-\(number).txt",
                       destination: scopedFiles.appendingPathComponent("old-\(number).txt"),
                       state: "done", destinationBookmark: sharedGrant)
            }
            try? JSONEncoder().encode(cappedRecords)
                .write(to: listURL(for: defaultProfile, in: scopeRoot))
            let cappedScopes = Downloads(profileID: defaultProfile, directory: scopeRoot,
                                         sandboxed: true)
            assert("loaded rows each hold a scope lease before history trimming",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == historyLimit + 1)
            cappedScopes.save()
            assert("history eviction releases only the removed row lease",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == historyLimit)
            cappedScopes.clear()
            let removedProfile = UUID()
            try? JSONEncoder().encode([first])
                .write(to: listURL(for: removedProfile, in: scopeRoot))
            let profileScopes = Downloads(profileID: removedProfile, directory: scopeRoot,
                                          sandboxed: true)
            Downloads.cache[removedProfile] = profileScopes
            assert("a cached profile download holds its row scope",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == 1)
            Downloads.forget(removedProfile, in: scopeRoot)
            assert("deleting a profile releases its row scope",
                   ScopedPaths.activeOwnerCount(for: scopedFiles) == 0)
        } else {
            assert("a shared row grant can be made for lifecycle checks", false)
        }

        // --- Cancelling ---
        let cancelRoot = root.appendingPathComponent("cancel", isDirectory: true)
        try? fm.createDirectory(at: cancelRoot, withIntermediateDirectories: true)
        let halfFile = cancelRoot.appendingPathComponent("half.iso")
        try? Data(repeating: 0x41, count: 512).write(to: halfFile)
        let canceller = Downloads(profileID: ProfileManager.defaultID, directory: cancelRoot,
                                  sandboxed: true)
        var halfRec = Record(name: "half.iso", destination: halfFile, total: 4096,
                             received: 512, state: "paused")
        halfRec.reason = "Paused"
        let half = canceller.add(halfRec)
        canceller.cancel(half)
        assert("cancelling says so on the row", half.state == .failed(cancelledText))
        assert("a cancelled download is not offered for resume", canceller.canResume(half) == false)
        assert("cancelling deletes the half-written file", !fm.fileExists(atPath: halfFile.path))
        assert("a cancelled download survives a relaunch as cancelled",
               Downloads(profileID: ProfileManager.defaultID, directory: cancelRoot, sandboxed: true)
                   .items.first?.status == .failed)
        canceller.forget(half)
        assert("forgetting a row takes it out of the list", canceller.items.isEmpty)
        assert("forgetting a row is written down",
               Downloads(profileID: ProfileManager.defaultID, directory: cancelRoot, sandboxed: true)
                   .items.isEmpty)

        // --- Where downloads go (a scratch defaults suite; never the user's own) ---
        let suite = "vane.check.downloads.\(ProcessInfo.processInfo.processIdentifier)"
        if let scratch = UserDefaults(suiteName: suite) {
            defer { UserDefaults.dropScratchSuite(suite) }
            let id = ProfileManager.defaultID
            let other = UUID()
            assert("with nothing set, downloads go to the system folder",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       == DownloadLocation.systemDownloads)
            assert("nobody is asked where to save by default",
                   DownloadLocation.askEveryTime(for: id, defaults: scratch) == false)
            let picked = root.appendingPathComponent("picked", isDirectory: true)
            try? fm.createDirectory(at: picked, withIntermediateDirectories: true)
            DownloadLocation.setDirectory(picked, for: id, defaults: scratch)
            assert("a chosen folder is persisted as a bookmark, not a path",
                   (scratch.array(forKey: DownloadLocation.directoryKey(id)) as? [Data])?.count == 1)
            assert("a download row copies the chosen folder's grant",
                   DownloadLocation.bookmark(for: picked.appendingPathComponent("report.pdf"),
                                             profileID: id, defaults: scratch)
                       == (scratch.array(forKey: DownloadLocation.directoryKey(id)) as? [Data])?.first)
            let panelFolder = root.appendingPathComponent("panel-selected-folder", isDirectory: true)
            try? fm.createDirectory(at: panelFolder, withIntermediateDirectories: true)
            let selectedFile = panelFolder.appendingPathComponent("picked-by-save-panel.pdf")
            assert("a not-yet-created Save panel file does not borrow its parent grant",
                   DownloadLocation.bookmark(for: selectedFile, profileID: id,
                                             defaults: scratch, selectedFile: true) == nil)
            try? Data("saved".utf8).write(to: selectedFile)
            let selectedGrant = DownloadLocation.bookmark(for: selectedFile, profileID: id,
                                                          defaults: scratch, selectedFile: true)
            let checkOwner = UUID()
            assert("a Save panel file gets its own grant, not a parent folder grant",
                   selectedGrant.flatMap { ScopedPaths.accessBookmark($0, owner: checkOwner) }?
                       .resolvingSymlinksInPath().path == selectedFile.resolvingSymlinksInPath().path)
            ScopedPaths.releaseBookmark(owner: checkOwner)
            assert("a chosen folder is where downloads go",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       .resolvingSymlinksInPath().path == picked.resolvingSymlinksInPath().path)
            assert("the choice is per profile, not global",
                   DownloadLocation.directory(for: other, defaults: scratch)
                       == DownloadLocation.systemDownloads)
            try? fm.removeItem(at: picked)
            assert("a folder that has since been deleted falls back rather than failing",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       == DownloadLocation.systemDownloads)
            let disconnected = root.appendingPathComponent("disconnected", isDirectory: true)
            try? fm.createDirectory(at: disconnected, withIntermediateDirectories: true)
            let bookmark = (try? disconnected.bookmarkData(options: .withSecurityScope))
                ?? (try? disconnected.bookmarkData())
            try? fm.removeItem(at: disconnected)
            scratch.set(bookmark.map { [$0] }, forKey: DownloadLocation.directoryKey(id))
            assert("an unavailable folder falls back until its volume returns",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       == DownloadLocation.systemDownloads)
            assert("an unavailable folder keeps its bookmark for a later relaunch",
                   (scratch.array(forKey: DownloadLocation.directoryKey(id)) as? [Data])?.count == 1)
            let notADirectory = root.appendingPathComponent("afile.txt")
            try? Data("x".utf8).write(to: notADirectory)
            let beforeInvalid = scratch.array(forKey: DownloadLocation.directoryKey(id)) as? [Data]
            assert("a file cannot replace the saved folder",
                   !DownloadLocation.setDirectory(notADirectory, for: id, defaults: scratch)
                       && (scratch.array(forKey: DownloadLocation.directoryKey(id)) as? [Data])
                           == beforeInvalid)
            assert("a file where a folder should be falls back too",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       == DownloadLocation.systemDownloads)
            DownloadLocation.setDirectory(nil, for: id, defaults: scratch)
            assert("clearing the choice goes back to the system folder",
                   scratch.object(forKey: DownloadLocation.directoryKey(id)) == nil)
            scratch.set("", forKey: DownloadLocation.directoryKey(id))
            assert("an empty legacy path stays unset instead of choosing the working directory",
                   DownloadLocation.directory(for: id, defaults: scratch)
                       == DownloadLocation.systemDownloads
                       && scratch.object(forKey: DownloadLocation.directoryKey(id)) == nil)
            DownloadLocation.setAskEveryTime(true, for: id, defaults: scratch)
            assert("asking every time is remembered",
                   DownloadLocation.askEveryTime(for: id, defaults: scratch))
            assert("...for that profile only",
                   DownloadLocation.askEveryTime(for: other, defaults: scratch) == false)
            assert("the system folder is drawn as Downloads",
                   DownloadLocation.label(DownloadLocation.systemDownloads) == "Downloads")
            assert("any other folder is drawn by its own name",
                   DownloadLocation.label(URL(fileURLWithPath: "/Users/x/Desktop/Files")) == "Files")
        } else {
            assert("scratch defaults suite is available", false)
        }

        // --- Sizes, in the words the row draws ---
        assert("a small file is counted in bytes", byteText(512) == "512 bytes")
        assert("one byte is not one bytes", byteText(1) == "1 byte")
        assert("nothing yet reads as zero", byteText(0) == "0 bytes")
        assert("a kilobyte is decimal, like the Finder's", byteText(1000) == "1.0 KB")
        assert("999 bytes is still bytes", byteText(999) == "999 bytes")
        assert("a megabyte reads as one", byteText(1_500_000) == "1.5 MB")
        assert("a big number drops the decimal", byteText(12_345_678) == "12 MB")
        assert("a gigabyte reads as one", byteText(2_400_000_000) == "2.4 GB")
        assert("progress reads as one size out of another",
               sizeText(received: 1_500_000, total: 3_000_000) == "1.5 MB of 3.0 MB")
        assert("a finished download is just its size",
               sizeText(received: 3_000_000, total: 3_000_000, done: true) == "3.0 MB")
        assert("a server that never said how big shows what has arrived",
               sizeText(received: 1_500_000, total: 0) == "1.5 MB")
        assert("a download past its stated size shows what has arrived",
               sizeText(received: 3_100_000, total: 3_000_000) == "3.1 MB")

        // --- Time remaining ---
        assert("half a file at a megabyte a second is a second and a half",
               secondsRemaining(received: 500_000, total: 2_000_000, bytesPerSecond: 1_000_000) == 1.5)
        assert("an unknown size has no ETA",
               secondsRemaining(received: 500_000, total: 0, bytesPerSecond: 1_000_000) == nil)
        assert("a stalled transfer has no ETA",
               secondsRemaining(received: 1, total: 100, bytesPerSecond: 0) == nil)
        assert("no ETA prints nothing at all", etaText(seconds: nil) == "")
        assert("under two seconds is about a second", etaText(seconds: 1.4) == "About a second left")
        assert("seconds are seconds", etaText(seconds: 42) == "42 seconds left")
        assert("just over a minute is about a minute", etaText(seconds: 61) == "About a minute left")
        assert("minutes are minutes", etaText(seconds: 200) == "3 minutes left")
        assert("just under an hour is still minutes", etaText(seconds: 3500) == "58 minutes left")
        assert("just over an hour is about an hour", etaText(seconds: 3700) == "About an hour left")
        assert("hours are hours", etaText(seconds: 7300) == "2 hours left")

        // --- The rate the ETA is built on ---
        assert("the first sample is taken as it is",
               smoothed(previous: 0, bytes: 1000, over: 1) == 1000)
        assert("a later sample only moves the rate part of the way",
               smoothed(previous: 1000, bytes: 2000, over: 1) == 1300)
        assert("a zero-length interval cannot divide by it",
               smoothed(previous: 1000, bytes: 500, over: 0) == 1000)
        assert("a stalled sample drags the rate down without zeroing it",
               smoothed(previous: 1000, bytes: 0, over: 1) == 700)

        return out
    }

    private static var defaultProfile: UUID { ProfileManager.defaultID }
}
