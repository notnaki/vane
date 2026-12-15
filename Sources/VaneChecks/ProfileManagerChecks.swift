import vane
import VaneCore
import Foundation
import CryptoKit
import WebKit

@MainActor extension ScopedPaths {
    // MARK: check

    /// Proves the whole mechanism against a real folder outside the container: bookmark,
    /// persist as `Data`, resolve, take access, read through it, drop it. Run this from a
    /// *sandboxed* binary and it is the only thing standing between a user's extensions and
    /// silently vanishing on the second launch.
    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ n: String, _ ok: Bool) { out.append((n, ok)) }

        let fm = FileManager.default
        // ~/Downloads, because it is genuinely outside the container — a container-internal
        // path would pass without the entitlement doing anything — and the downloads
        // entitlement is what lets the check create a scratch folder there. Falls back to
        // the temp directory on a machine with no ~/Downloads, where the API is still
        // exercised but the sandbox boundary is not crossed.
        let name = "vane-scoped-check-\(UUID().uuidString)"
        var folder = fm.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name, isDirectory: true)
        var outside = true
        if (try? fm.createDirectory(at: folder, withIntermediateDirectories: true)) == nil {
            outside = false
            folder = fm.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        assert("~/Downloads is writable, so the bookmark crosses the container boundary", outside)
        defer { try? fm.removeItem(at: folder) }
        let marker = folder.appendingPathComponent("manifest.json")
        try? Data(#"{"manifest_version":3,"name":"x","version":"1"}"#.utf8).write(to: marker)

        let suite = "vane.scoped.check.\(ProcessInfo.processInfo.processIdentifier)"
        guard let defaults = UserDefaults(suiteName: suite) else {
            return [("scratch defaults suite is available", false)]
        }
        defer { UserDefaults.dropScratchSuite(suite) }
        let key = "folders"

        assert("a user-picked folder can be bookmarked", add(folder, to: key, in: defaults))
        assert("the bookmark is stored as Data, not a path string",
               (defaults.array(forKey: key) as? [Data])?.count == 1)
        assert("adding the same folder twice does not duplicate it",
               add(folder, to: key, in: defaults) && (defaults.array(forKey: key) as? [Data])?.count == 1)

        // The relaunch. Forgetting `accessing` is what a new process starts with, so this
        // resolve has to take the extension again from the stored Data alone.
        stopAll()
        let resolved = urls(key, in: defaults)
        assert("a stored bookmark resolves back to the same folder",
               resolved.first?.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path)
        assert("access is granted through the resolved bookmark",
               resolved.first.map { fm.isReadableFile(atPath: $0.appendingPathComponent("manifest.json").path) } == true)
        assert("the folder's contents are actually readable after resolving",
               resolved.first.flatMap { try? Data(contentsOf: $0.appendingPathComponent("manifest.json")) }?.isEmpty == false)

        remove(path: folder.path, from: key, in: defaults)
        assert("removing a folder empties the stored list", raw(key, in: defaults).isEmpty)

        // A new choice must release the old extension; removing the choice must close
        // the remaining one. The check observes tracked scopes when macOS starts one.
        let replacement = folder.deletingLastPathComponent()
            .appendingPathComponent(name + "-replacement", isDirectory: true)
        try? fm.createDirectory(at: replacement, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: replacement) }
        _ = replace(folder, at: key, in: defaults)
        let oldPath = folder.resolvingSymlinksInPath().path
        _ = replace(replacement, at: key, in: defaults)
        assert("replacing a selected folder releases its old scope",
               accessing[oldPath] == nil)
        _ = replace(nil, at: key, in: defaults)
        assert("clearing a selected folder releases its scope",
               accessing[replacement.resolvingSymlinksInPath().path] == nil)

        // A folder that has gone away must fall out of the list instead of being retried.
        _ = add(folder, to: key, in: defaults)
        try? fm.removeItem(at: folder)
        stopAll()
        assert("a bookmark to a deleted folder is dropped, not retried forever",
               urls(key, in: defaults).isEmpty && raw(key, in: defaults).isEmpty)

        // Sanity: is the sandbox even on? ~/Pictures is not covered by any entitlement here.
        let pictures = LegacyData.realHome.appendingPathComponent("Pictures")
        let sandboxed = (try? fm.contentsOfDirectory(atPath: pictures.path)) == nil
        assert("sandbox status: ~/Pictures is \(sandboxed ? "denied (sandboxed)" : "readable (NOT sandboxed)")",
               true)
        return out
    }
}

@MainActor extension ProfileManager {
    // MARK: Offline check

    /// Everything here runs against a throwaway temp directory with a sandboxed manager, so
    /// no keychain, no WebKit, no UserDefaults and never the real Application Support folder.
    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("vane-profiles-\(UUID().uuidString)")
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let isolatedDefault = dataStoreIdentifier(for: defaultID, dataDirectory: "/tmp/vane-isolated-a")!
        let otherProfile = UUID()
        assert("the installed default profile preserves its existing default store",
               dataStoreIdentifier(for: defaultID, dataDirectory: nil) == nil)
        assert("an installed named profile preserves its existing store identifier",
               dataStoreIdentifier(for: otherProfile, dataDirectory: nil) == otherProfile)
        assert("a data-dir default profile never uses the installed default store",
               isolatedDefault != defaultID && isIsolatedDataStore(isolatedDefault))
        assert("a data-dir store identifier survives relaunch",
               dataStoreIdentifier(for: defaultID, dataDirectory: "/tmp/vane-isolated-a") == isolatedDefault)
        assert("different data directories do not share website data",
               dataStoreIdentifier(for: defaultID, dataDirectory: "/tmp/vane-isolated-b") != isolatedDefault)
        assert("profiles inside one data directory do not share website data",
               dataStoreIdentifier(for: otherProfile, dataDirectory: "/tmp/vane-isolated-a") != isolatedDefault)
        assert("equivalent directory spellings use one store",
               dataStoreIdentifier(for: defaultID, dataDirectory: "/tmp/vane-isolated-a/../vane-isolated-a") == isolatedDefault)
        assert("data-dir instances cannot run the global orphan sweep",
               !maySweepDataStores(dataDirectory: "/tmp/vane-isolated-a") && maySweepDataStores(dataDirectory: nil))
        assert("the normal orphan sweep leaves data-dir stores alone",
               !orphanedStores([isolatedDefault, otherProfile], keeping: []).contains(isolatedDefault)
               && orphanedStores([isolatedDefault, otherProfile], keeping: []) == [otherProfile])

        // A Library opened in any profile must still discover the other profiles' Spaces.
        do {
            let directory = root.appendingPathComponent("library")
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let library = ProfileManager(directory: directory, sandboxed: true)
            let school = library.create(name: "School")
            let spare = library.create(name: "Spare")
            let personalSpace = library.createSpace(name: "Sky", in: defaultID)
            let schoolSpace = library.createSpace(name: "Sky", in: school.id)
            let spareSpace = library.createSpace(name: "Reading", in: spare.id)
            assert("the Library fixture saves all three Spaces",
                   library.profiles.flatMap { library.spaces(for: $0.id) }.count == 3)
            library.active = school
            assert("the Library lists all three profiles' Spaces in profile order",
                   library.allSpaces.map(\.id) == [personalSpace.id, schoolSpace.id, spareSpace.id])
            library.active = spare
            assert("changing the active profile does not hide Library Spaces",
                   library.allSpaces.map(\.id) == [personalSpace.id, schoolSpace.id, spareSpace.id])
            let second = library.createSpace(name: "Second", in: school.id)
            assert("Library tab moves within the owning profile are allowed",
                   Library.canMove(from: schoolSpace.id, to: second.id, profile: school.id, profiles: library))
            assert("Library tab moves cannot cross profiles",
                   !Library.canMove(from: schoolSpace.id, to: personalSpace.id, profile: school.id, profiles: library))
            assert("a foreign source cannot move this profile's tabs",
                   !Library.canMove(from: personalSpace.id, to: second.id, profile: school.id, profiles: library))
            assert("a deleted destination cannot receive a Library tab",
                   !Library.canMove(from: schoolSpace.id, to: UUID(), profile: school.id, profiles: library))
            assert("moving a Library tab to its own Space is refused",
                   !Library.canMove(from: schoolSpace.id, to: schoolSpace.id, profile: school.id, profiles: library))
            library.deleteSpace(second.id, in: school.id)
            let revision = library.spacesRevision
            var renamed = spareSpace
            renamed.name = "Updated Reading"
            library.updateSpace(renamed)
            assert("saving another profile's Space invalidates open Library cards",
                   library.spacesRevision > revision
                   && library.allSpaces.first { $0.id == spareSpace.id }?.name == "Updated Reading")
            library.delete(spare.id)
            assert("deleted profiles leave no Library cards",
                   library.allSpaces.map(\.id) == [personalSpace.id, schoolSpace.id])
        }

        // Pre-existing, pre-profiles data sitting in the directory before any profile exists.
        let legacyDB = root.appendingPathComponent("vane.db")
        try? Data("legacy".utf8).write(to: legacyDB)

        let pm = ProfileManager(directory: root, sandboxed: true)
        assert("first launch creates exactly one profile", pm.profiles.count == 1)
        assert("that profile is the fixed default id", pm.profiles[0].id == defaultID)
        assert("the default profile's database is the pre-existing vane.db",
               dbURL(for: defaultID, in: root) == legacyDB)
        assert("pre-existing data is adopted, not orphaned or overwritten",
               (try? Data(contentsOf: legacyDB)).map { String(decoding: $0, as: UTF8.self) } == "legacy")
        assert("the default profile keeps the pre-profiles file names",
               sessionURL(for: defaultID, in: root).lastPathComponent == "session.json"
               && faviconDir(for: defaultID, in: root).lastPathComponent == "favicons"
               && defaultsKey("pinnedTabs", defaultID) == "pinnedTabs")

        let work = pm.create(name: "Work")
        assert("create adds a profile", pm.profiles.count == 2)
        assert("a created profile keeps the name it was given",
               pm.profiles.last?.name == "Work" && !work.isDefault)
        assert("per-profile store paths are distinct",
               Set(pm.profiles.map { dbURL(for: $0.id, in: root).path }).count == 2)
        assert("a non-default profile does not reuse the legacy names",
               dbURL(for: work.id, in: root) != legacyDB
               && sessionURL(for: work.id, in: root).lastPathComponent != "session.json"
               && defaultsKey("pinnedTabs", work.id) != "pinnedTabs")

        pm.rename(work.id, to: "School")
        assert("rename sticks", pm.profiles.first { $0.id == work.id }?.name == "School")
        pm.active = work
        assert("active follows the selection", pm.active.id == work.id)

        let reloaded = ProfileManager(directory: root, sandboxed: true)
        assert("profiles round-trip through disk",
               reloaded.profiles.count == 2 && reloaded.profiles.contains { $0.name == "School" })
        assert("the active selection round-trips", reloaded.active.id == work.id)

        // Make the profile-list destination unwritable while the victim's files remain
        // available. A failed list update must not authorize erasing the only data for it.
        let blockedRoot = root.appendingPathComponent("blocked-delete", isDirectory: true)
        try? fm.createDirectory(at: blockedRoot, withIntermediateDirectories: true)
        let blocked = ProfileManager(directory: blockedRoot, sandboxed: true)
        let victim = blocked.create(name: "Keep Me")
        let victimDB = dbURL(for: victim.id, in: blockedRoot)
        let victimSession = sessionURL(for: victim.id, in: blockedRoot)
        try? Data("database".utf8).write(to: victimDB)
        try? Data("session".utf8).write(to: victimSession)
        let list = blockedRoot.appendingPathComponent("profiles.json")
        let savedList = blockedRoot.appendingPathComponent("profiles.backup.json")
        try? fm.moveItem(at: list, to: savedList)
        try? fm.createDirectory(at: list, withIntermediateDirectories: true)
        let rejectedDelete = blocked.delete(victim.id)
        assert("failed profile-list write refuses profile deletion", !rejectedDelete)
        assert("failed profile deletion retains its in-memory entry", blocked.profiles.contains { $0.id == victim.id })
        assert("failed profile deletion preserves database and session",
               (try? Data(contentsOf: victimDB)) == Data("database".utf8)
               && (try? Data(contentsOf: victimSession)) == Data("session".utf8))
        assert("failed profile deletion leaves the last complete list readable",
               (try? Data(contentsOf: savedList))
                   .flatMap { try? JSONDecoder().decode(Disk.self, from: $0) }?
                   .profiles.contains { $0.id == victim.id } == true)

        let damagedRoot = root.appendingPathComponent("damaged-list", isDirectory: true)
        try? fm.createDirectory(at: damagedRoot, withIntermediateDirectories: true)
        let damagedList = damagedRoot.appendingPathComponent("profiles.json")
        let damagedBytes = Data("incomplete profile JSON".utf8)
        try? damagedBytes.write(to: damagedList)
        _ = ProfileManager(directory: damagedRoot, sandboxed: true)
        assert("opening a damaged profile list preserves the original bytes",
               (try? Data(contentsOf: damagedList)) == damagedBytes)

        let unavailableRoot = root.appendingPathComponent("unavailable-list", isDirectory: true)
        let parkedRoot = root.appendingPathComponent("parked-list", isDirectory: true)
        try? fm.createDirectory(at: unavailableRoot, withIntermediateDirectories: true)
        let durable = ProfileManager(directory: unavailableRoot, sandboxed: true)
        _ = durable.create(name: "Existing Work")
        let originalList = try? Data(contentsOf: unavailableRoot.appendingPathComponent("profiles.json"))
        try? fm.moveItem(at: unavailableRoot, to: parkedRoot)
        let stranded = ProfileManager(directory: unavailableRoot, sandboxed: true)
        try? fm.moveItem(at: parkedRoot, to: unavailableRoot)
        _ = stranded.create(name: "Accidental Replacement")
        assert("a temporarily unavailable directory cannot overwrite its restored profile list",
               originalList != nil
               && (try? Data(contentsOf: unavailableRoot.appendingPathComponent("profiles.json"))) == originalList)

        // Spaces belong to exactly one profile.
        let reading = pm.createSpace(name: "Reading", in: work.id)
        pm.createSpace(name: "Inbox", in: defaultID)
        assert("a new space belongs to the profile it was made in", reading.profileID == work.id)
        assert("spaces list under their own profile", pm.spaces(for: work.id).map(\.name) == ["Reading"])
        assert("a space never shows up under another profile",
               pm.spaces(for: defaultID).map(\.name) == ["Inbox"])
        assert("every space's profileID resolves to a live profile",
               (pm.spaces(for: work.id) + pm.spaces(for: defaultID))
                   .allSatisfy { s in pm.profiles.contains { $0.id == s.profileID } })
        var edited = reading
        edited.tabURLs = [URL(string: "https://example.com/a")!]
        edited.pinnedURLs = [URL(string: "https://example.com/p")!]
        pm.updateSpace(edited)
        assert("space contents round-trip",
               pm.spaces(for: work.id).first?.tabURLs.first?.absoluteString == "https://example.com/a"
               && pm.spaces(for: work.id).first?.pinnedURLs.count == 1)
        assert("updating a space replaces it instead of duplicating it",
               pm.spaces(for: work.id).count == 1)
        // A Space's tabs are not its whole saved state. Its scroll and navigation snapshot
        // lives in a profile file, while each section's folders live in profile-keyed defaults.
        let transferSuite = "vane.check.space-transfer.\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: transferSuite) {
            defer { UserDefaults.dropScratchSuite(transferSuite) }
            let transferRoot = root.appendingPathComponent("transfer", isDirectory: true)
            try? fm.createDirectory(at: transferRoot, withIntermediateDirectories: true)
            let transferManager = ProfileManager(directory: transferRoot, sandboxed: true)
            let transferProfile = transferManager.create(name: "Transfer source")
            let transferring = transferManager.createSpace(name: "Moving", in: transferProfile.id)
            _ = transferManager.createSpace(name: "Spare", in: transferProfile.id)
            _ = transferManager.createSpace(name: "Destination", in: defaultID)
            var transferSpace = transferring
            transferSpace.tabURLs = edited.tabURLs
            transferManager.updateSpace(transferSpace)
            let home = "https://example.com/a"
            let state = Parked(title: "Kept page", state: Data([1, 2, 3]))
            _ = Suspension.SpaceState.save([home: state], space: transferring.id,
                                           profileID: transferProfile.id, in: transferRoot)
            var pinShape = Pins()
            _ = pinShape.newFolder(named: "Pinned group")
            var todayShape = Pins()
            _ = todayShape.newFolder(named: "Today group")
            let pinData = try? JSONEncoder().encode(pinShape)
            let todayData = try? JSONEncoder().encode(todayShape)
            defaults.set(pinData, forKey: TabStore.shapeKey(.pinned, space: transferring.id,
                                                            profileID: transferProfile.id))
            defaults.set(todayData, forKey: TabStore.shapeKey(.today, space: transferring.id,
                                                              profileID: transferProfile.id))
            let moved = transferManager.moveSpace(transferring.id, from: transferProfile.id,
                                                  to: defaultID, defaults: defaults)
            assert("a moved Space keeps its id, urls and new profile",
                   moved?.id == transferring.id && moved?.profileID == defaultID
                   && moved?.tabURLs == edited.tabURLs)
            assert("a moved Space leaves its source profile and enters its destination once",
                   !transferManager.spaces(for: transferProfile.id).contains { $0.id == transferring.id }
                   && transferManager.spaces(for: defaultID).filter { $0.id == transferring.id }.count == 1)
            let transferredState = Suspension.SpaceState.load(space: transferring.id,
                                                               profileID: defaultID, in: transferRoot)[home]
            assert("a moved Space keeps its title but drops opaque state under the new profile",
                   transferredState?.title == state.title && transferredState?.state == nil)
            assert("a moved Space keeps both folder shapes under the new profile",
                   defaults.data(forKey: TabStore.shapeKey(.pinned, space: transferring.id,
                                                            profileID: defaultID)) == pinData
                   && defaults.data(forKey: TabStore.shapeKey(.today, space: transferring.id,
                                                               profileID: defaultID)) == todayData)
            assert("moving a Space removes its old saved state and folder keys",
                   Suspension.SpaceState.load(space: transferring.id, profileID: transferProfile.id,
                                              in: transferRoot).isEmpty
                   && defaults.data(forKey: TabStore.shapeKey(.pinned, space: transferring.id,
                                                                profileID: transferProfile.id)) == nil
                   && defaults.data(forKey: TabStore.shapeKey(.today, space: transferring.id,
                                                               profileID: transferProfile.id)) == nil)
            let last = transferManager.spaces(for: transferProfile.id).first!
            assert("the last Space can move to another profile",
                   transferManager.moveSpace(last.id, from: transferProfile.id,
                                             to: defaultID, defaults: defaults)?.id == last.id)
            assert("moving the last Space leaves its source profile empty on reopen",
                   transferManager.ensureSpaces(for: transferProfile, defaults: defaults).isEmpty)
        } else {
            assert("scratch defaults for Space transfer are available", false)
        }
        // A spaces.json from before spaces had a look must still load, or upgrading throws
        // away every space the user had.
        let legacySpace = #"[{"id":"\#(UUID().uuidString)","name":"Old","profileID":"\#(work.id.uuidString)","tabURLs":[],"pinnedURLs":[]}]"#
        assert("a space written before icons and theme colours existed still decodes",
               (try? JSONDecoder().decode([Space].self, from: Data(legacySpace.utf8)))?.first
                   .map { $0.name == "Old" && $0.icon == nil && $0.colorHex == nil
                          && $0.appearance == nil && $0.tint == nil } == true)
        assert("…and a space written before the gradient and the grain did too, with defaults",
               (try? JSONDecoder().decode([Space].self, from: Data(legacySpace.utf8)))?.first
                   .map { $0.colors == nil && $0.grain == nil } == true)
        let oneColour = ##"[{"id":"\##(UUID().uuidString)","name":"Old","profileID":"\##(work.id.uuidString)","tabURLs":[],"pinnedURLs":[],"colorHex":"#4CAF6E"}]"##
        assert("an older one-colour space reads as a one-colour theme, not as no theme",
               (try? JSONDecoder().decode([Space].self, from: Data(oneColour.utf8)))?.first
                   .map { Spaces.themeColors(of: $0) == ["#4CAF6E"] } == true)
        var themed = edited
        themed.icon = "leaf"
        themed.colorHex = "#4FA07A"
        themed.appearance = "dark"
        themed.tint = 0.4
        themed.colors = ["#4FA07A", "#5A9BD5"]
        themed.grain = 0.6
        pm.updateSpace(themed)
        assert("a space's icon, colour, appearance and tint round-trip",
               pm.spaces(for: work.id).first.map {
                   $0.icon == "leaf" && $0.colorHex == "#4FA07A"
                   && $0.appearance == "dark" && $0.tint == 0.4
               } == true)
        assert("…and so do its extra gradient colours and its grain",
               pm.spaces(for: work.id).first.map {
                   $0.colors == ["#4FA07A", "#5A9BD5"] && $0.grain == 0.6
               } == true)
        pm.updateSpace(edited)
        pm.deleteSpace(reading.id, in: work.id)
        assert("a deleted space is gone", pm.spaces(for: work.id).isEmpty)
        let emptyProfile = pm.profiles.first { $0.id == work.id }!
        assert("opening a profile whose last space was deleted leaves it empty",
               pm.ensureSpaces(for: emptyProfile).isEmpty)
        assert("an empty profile stays empty after reopening the manager",
               ProfileManager(directory: root, sandboxed: true)
                   .ensureSpaces(for: emptyProfile).isEmpty)

        // A missing Spaces file is the legacy fixture; a saved empty list is intentional.
        try? fm.removeItem(at: spacesURL(for: work.id, in: root))

        // A profile that predates Spaces has its tabs in a profile-level defaults key and the
        // session file. Both have to come back inside the Space that is made for it.
        // A throwaway suite, so the real preferences are never read or written here.
        let suite = "vane.check.\(UUID().uuidString)"
        if let defaults = UserDefaults(suiteName: suite) {
            defer { UserDefaults.dropScratchSuite(suite) }
            let rowsKey = TabStore.defaultsKey(.pinned, work.id)
            defaults.set(["https://pinned.example/one"], forKey: rowsKey)
            let made = pm.ensureSpaces(for: pm.profiles.first { $0.id == work.id }!,
                                       defaults: defaults,
                                       sessionTabs: [URL(string: "https://open.example/two")!])
            assert("a profile with no spaces is given exactly one", made.count == 1
                   && pm.spaces(for: work.id).count == 1)
            assert("it is named after the profile and wears its colour",
                   made[0].name == "School" && made[0].colorHex == pm.profiles.first { $0.id == work.id }?.colorHex)
            assert("the profile-level pinned rows moved into it",
                   made[0].pinnedTabURLs?.first?.absoluteString == "https://pinned.example/one")
            assert("the spaceless session tabs moved into it",
                   made[0].tabURLs.first?.absoluteString == "https://open.example/two")
            assert("the profile-level pinnedRows key is deleted, so nothing hands them back twice",
                   defaults.stringArray(forKey: rowsKey) == nil)
            assert("migrating twice makes no second space",
                   pm.ensureSpaces(for: pm.profiles.first { $0.id == work.id }!,
                                   defaults: defaults, sessionTabs: []).map(\.id) == [made[0].id])
            assert("a profile that already has a space is left exactly as it is",
                   pm.ensureSpaces(for: pm.profiles.first { $0.id == defaultID }!,
                                   defaults: defaults, sessionTabs: []).map(\.name) == ["Inbox"])

            // The nastier half: main wrote `pinnedRows` from *any* window whose Space was
            // nil or stale, so a profile can have Spaces and a stranded set of rows at once.
            // Nothing reads that key any more, so leaving it there loses those tabs for good.
            let inboxKey = TabStore.defaultsKey(.pinned, defaultID)
            defaults.set(["https://stranded.example/row"], forKey: inboxKey)
            let inbox = pm.ensureSpaces(for: pm.profiles.first { $0.id == defaultID }!,
                                        defaults: defaults, sessionTabs: [])
            assert("stranded rows on a profile that already has spaces are not left behind",
                   inbox.first?.pinnedTabURLs?.map(\.absoluteString)
                       == ["https://stranded.example/row"])
            assert("...and they go into an existing space rather than making a second one",
                   inbox.count == 1 && inbox.first?.name == "Inbox")
            assert("...and the key goes with them", defaults.stringArray(forKey: inboxKey) == nil)

            // The write has to land before the only other copy is deleted. A manager whose
            // directory is a *file* cannot write anything, which is the whole failure mode.
            let wall = root.appendingPathComponent("not-a-directory")
            try? Data("x".utf8).write(to: wall)
            let stuck = ProfileManager(directory: wall, sandboxed: true)
            let orphan = Profile(name: "Unwritable")
            let orphanKey = TabStore.defaultsKey(.pinned, orphan.id)
            defaults.set(["https://kept.example/row"], forKey: orphanKey)
            assert("a migration that cannot reach the disk invents no space",
                   stuck.ensureSpaces(for: orphan, defaults: defaults, sessionTabs: []).isEmpty)
            assert("...and leaves the rows where the next launch will find them",
                   defaults.stringArray(forKey: orphanKey) == ["https://kept.example/row"])
        } else {
            assert("a throwaway defaults suite can be made", false)
        }
        pm.saveSpaces([], for: work.id)
        pm.updateSpace(edited)

        // A profile's files must actually be on disk before deletion can prove anything.
        try? Data("work".utf8).write(to: dbURL(for: work.id, in: root))
        try? Data("[]".utf8).write(to: sessionURL(for: work.id, in: root))
        assert("deleting a profile succeeds while others remain", pm.delete(work.id))
        assert("deleting a profile removes it from the list",
               pm.profiles.count == 1 && pm.profiles[0].id == defaultID)
        assert("deleting the active profile moves the selection to a survivor",
               pm.active.id == defaultID)
        assert("deleting a profile deletes its database and session",
               !fm.fileExists(atPath: dbURL(for: work.id, in: root).path)
               && !fm.fileExists(atPath: sessionURL(for: work.id, in: root).path))
        assert("deleting a profile removes its spaces",
               pm.spaces(for: work.id).isEmpty
               && !fm.fileExists(atPath: spacesURL(for: work.id, in: root).path))
        assert("the surviving profile's spaces are untouched",
               pm.spaces(for: defaultID).map(\.name) == ["Inbox"])
        // Bytes, not just existence: `vane.db` is a prefix of every other profile's
        // `vane-<uuid>.db`, so the default profile's history is what a sweep that matched
        // on names rather than paths would truncate or rewrite in place.
        assert("deleting a profile leaves the other profile's data alone",
               (try? Data(contentsOf: legacyDB)) == Data("legacy".utf8))

        assert("the last remaining profile cannot be deleted", pm.delete(defaultID) == false)
        assert("...and is still there", pm.profiles.count == 1)
        assert("deleting a profile that does not exist is refused",
               pm.delete(UUID()) == false)

        // Security-scoped bookmarks: the mechanism that makes every user-picked folder
        // survive a relaunch once the app is sandboxed. Pure — files and defaults only.
        out += ScopedPaths.check()

        return out
    }
}
