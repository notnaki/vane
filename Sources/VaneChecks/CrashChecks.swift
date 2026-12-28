import vane
import AppKit

extension Crash {
    // MARK: - check

    /// Runs entirely in a temp directory against a counting stand-in for the session save;
    /// the real ~/Library/Application Support/Vane is never read or written.
    package static func check() -> [(String, Bool)] {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("vane-crashcheck-\(ProcessInfo.processInfo.processIdentifier)")
        try? FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let realWrite = write
        var saves = 0
        directory = temp
        write = { saves += 1; return true }
        defer {
            timer?.invalidate()
            timer = nil
            directory = nil
            write = realWrite
            crashed = false
            lastSave = .distantPast
            try? FileManager.default.removeItem(at: temp)
        }
        func markerExists() -> Bool { FileManager.default.fileExists(atPath: marker.path) }

        var out: [(String, Bool)] = []
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        // First launch ever: no marker, so nothing crashed.
        out.append(("a first launch with no marker is not a crash", { begin(now: t0); return !didCrashLastLaunch }()))
        out.append(("launching writes the dirty marker", markerExists()))

        // Clean quit.
        markClean()
        out.append(("a clean shutdown clears the marker", !markerExists()))
        out.append(("a clean shutdown saves the session one last time", saves == 1))

        // Launch after that clean quit.
        begin(now: t0)
        out.append(("the launch after a clean shutdown is not a crash", !didCrashLastLaunch))

        // Crash: the marker is simply never cleared, and the next begin() sees it.
        out.append(("the marker survives a run that never cleans up", markerExists()))
        begin(now: t0)
        out.append(("a launch that finds the marker reports a crash", didCrashLastLaunch))
        out.append(("the crashed launch re-arms the marker for itself", markerExists()))

        // ...and the launch after *that* one, if it quits cleanly, is clean again. This is
        // the sequence that a sticky flag would get wrong.
        markClean()
        begin(now: t0)
        out.append(("a clean launch after a crashed one is not itself a crash", !didCrashLastLaunch))
        markClean()

        // Throttling. begin() stamps lastSave, so the clock starts at the launch.
        saves = 0
        begin(now: t0)
        out.append(("launching does not immediately autosave", saves == 0))
        out.append(("an autosave one second in is throttled away",
                    autosave(now: t0.addingTimeInterval(1)) == false && saves == 0))
        out.append(("an autosave just short of the interval is still throttled",
                    autosave(now: t0.addingTimeInterval(interval - 0.5)) == false && saves == 0))
        out.append(("an autosave at the interval writes",
                    autosave(now: t0.addingTimeInterval(interval)) == true && saves == 1))
        out.append(("a second autosave right after the first is throttled",
                    autosave(now: t0.addingTimeInterval(interval + 1)) == false && saves == 1))
        out.append(("the throttle window restarts from the last write, not from launch",
                    autosave(now: t0.addingTimeInterval(interval * 2)) == true && saves == 2))
        // Fifty navigations in a second must cost nothing.
        let before = saves
        for i in 0..<50 { autosave(now: t0.addingTimeInterval(interval * 2 + Double(i) / 50)) }
        out.append(("fifty calls inside one interval cost one write at most", saves == before))
        markClean()
        out.append(("markClean flushes past the throttle", saves == before + 1))
        begin(now: t0)
        write = { false }
        markClean()
        out.append(("a failed final save preserves the crash marker", markerExists()))
        begin(now: t0)
        out.append(("the next launch sees an incomplete final snapshot", didCrashLastLaunch))
        out.append(("a failed autosave reports failure", !autosave(now: t0.addingTimeInterval(interval))))
        write = { true }
        out.append(("a failed autosave does not consume the retry interval",
                    autosave(now: t0.addingTimeInterval(interval))))
        out.append(("a clock set back does not stop the autosaves", autosave(now: t0)))
        markClean()
        out.append(("a successful retry can mark the session clean", !markerExists()))

        let session = temp.appendingPathComponent("session.json")
        let original = Data("saved launch original".utf8)
        try? original.write(to: session)
        let privateName = "session-00000000-0000-0000-0000-000000000001.json"
        try? Data("private sentinel".utf8).write(to: temp.appendingPathComponent(privateName))
        _ = begin(now: t0)
        let preserved = begin(now: t0) && begin(now: t0)
        let recovery = temp.appendingPathComponent("Session Recovery")
        let launches = (try? FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)) ?? []
        out.append(("repeated unclean launches preserve independent originals", preserved && launches.count == 2
                    && launches.allSatisfy { (try? Data(contentsOf: $0.appendingPathComponent("session.json"))) == original }))
        out.append(("crash originals exclude private session files", launches.allSatisfy {
            !FileManager.default.fileExists(atPath: $0.appendingPathComponent(privateName).path)
        }))
        try? FileManager.default.removeItem(at: recovery)
        try? Data().write(to: recovery) // An unavailable archive destination.
        out.append(("startup stops when originals cannot be preserved", !begin(now: t0)
                    && (try? Data(contentsOf: session)) == original && markerExists()))
        directory = temp.appendingPathComponent("missing")
        out.append(("startup stops when the dirty marker cannot be written", !begin(now: t0)))
        directory = temp
        // A crash loop keeps only the newest few launch copies; anything else in the folder
        // that is not a launch copy is left alone.
        try? FileManager.default.removeItem(at: recovery)
        let stray = recovery.appendingPathComponent("not-a-launch", isDirectory: true)
        try? FileManager.default.createDirectory(at: stray, withIntermediateDirectories: true)
        var kept: [URL] = []
        for _ in 0..<(RecoverySnapshots.keptLaunches + 3) {
            try? RecoverySnapshots.preserveLaunch(in: temp)
            let all = (try? FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)) ?? []
            if let newest = all.first(where: { !kept.contains($0.standardizedFileURL) && $0.lastPathComponent != stray.lastPathComponent }) {
                kept.append(newest.standardizedFileURL)
            }
        }
        let survivors = Set(((try? FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)) ?? [])
            .map(\.standardizedFileURL))
        out.append(("repeated unclean launches keep only the newest recovery copies",
                    survivors.count == RecoverySnapshots.keptLaunches + 1
                        && survivors.contains(stray.standardizedFileURL)
                        && Set(kept.suffix(RecoverySnapshots.keptLaunches)).isSubset(of: survivors)))
        return out
    }
}
