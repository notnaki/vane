import Foundation

/// Session generations are published atomically. Damaged or unsupported originals are
/// evidence, never an empty session: preserve them before publishing replacement bytes.
package enum RecoverySnapshots {
    struct Generations: Equatable, Sendable {
        let current: Data?
        let previous: Data?
        static func capture(_ file: URL) throws -> Self {
            func read(_ url: URL) throws -> Data? {
                do { return try Data(contentsOf: url) }
                catch CocoaError.fileReadNoSuchFile { return nil }
            }
            return try Self(current: read(file), previous: read(file.appendingPathExtension("previous")))
        }
        func restore(_ file: URL) -> Bool {
            func replace(_ data: Data?, _ url: URL) -> Bool {
                if let data { return SnapshotPersistence.write(data, to: url) }
                do { try FileManager.default.removeItem(at: url); return true }
                catch CocoaError.fileNoSuchFile { return true }
                catch { return false }
            }
            return replace(previous, file.appendingPathExtension("previous")) && replace(current, file)
        }
    }

    static func read(_ file: URL, valid: (Data) -> Bool) -> Data? {
        for candidate in [file, file.appendingPathExtension("previous")] {
            if let data = try? Data(contentsOf: candidate), valid(data) { return data }
        }
        return nil
    }

    @discardableResult
    static func write(_ data: Data, to file: URL, valid: (Data) -> Bool) -> Bool {
        guard valid(data) else { return false }
        do {
            let original: Data?
            do { original = try Data(contentsOf: file) }
            catch CocoaError.fileReadNoSuchFile { original = nil }
            if original == data { return true }
            if let original {
                if valid(original) {
                    guard SnapshotPersistence.write(original, to: file.appendingPathExtension("previous")) else { return false }
                } else {
                    // A unique sibling also survives a failure publishing the replacement.
                    let preserved = file.appendingPathExtension("damaged-\(UUID().uuidString)")
                    guard SnapshotPersistence.write(original, to: preserved) else { return false }
                }
            }
            return SnapshotPersistence.write(data, to: file)
        } catch {
            NSLog("Vane: preserving unreadable %@: %@", file.lastPathComponent, error.localizedDescription)
            return false
        }
    }

    /// Explicit profile deletion also removes its local recovery generations. Other
    /// profiles and user-created/exported library backups remain independent.
    package static func forget(profileID: UUID, in directory: URL) {
        let fm = FileManager.default
        let names = [ProfileManager.sessionURL(for: profileID, in: directory).lastPathComponent,
                     ProfileManager.spacesURL(for: profileID, in: directory).lastPathComponent,
                     Suspension.SpaceState.url(for: profileID, in: directory).lastPathComponent]
        func removeCopies(in folder: URL) {
            guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return }
            for file in files where names.contains(where: { name in
                file.lastPathComponent == name || file.lastPathComponent == name + ".previous"
                    || file.lastPathComponent.hasPrefix(name + ".damaged-")
            }) { try? fm.removeItem(at: file) }
        }
        removeCopies(in: directory)
        let root = directory.appendingPathComponent("Session Recovery", isDirectory: true)
        for folder in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? [] {
            // Never traverse an unexpected symlink while erasing local copies.
            guard let values = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            removeCopies(in: folder)
        }
    }

    /// Runs before profile/session restoration can mutate any saved state. Each unclean
    /// launch gets an independent directory, including the launch after another failed
    /// restore. Failure aborts startup rather than risking the originals.
    package static func preserveLaunch(in directory: URL) throws {
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter {
            let name = $0.lastPathComponent
            return (name.hasPrefix("session") || name.hasPrefix("spaces") || name.hasPrefix("spacestate")
                    || name == "profiles.json")
                && (name.hasSuffix(".json") || name.hasSuffix(".json.previous"))
                && !name.contains("00000000-0000-0000-0000-000000000001")
        }
        guard !files.isEmpty else { return }
        let archive = directory.appendingPathComponent("Session Recovery", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        for file in files { try fm.copyItem(at: file, to: archive.appendingPathComponent(file.lastPathComponent)) }
        prune(archive.deletingLastPathComponent(), keeping: keptLaunches)
    }

    /// How many unclean launches keep their copies. Each holds a full set of session
    /// files, and a crash loop would otherwise add one per launch forever.
    package static let keptLaunches = 3

    /// Removes all but the newest `count` launch folders in `root`. Only after the new
    /// copy is complete, so the newest originals are never the ones at risk.
    static func prune(_ root: URL, keeping count: Int) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .creationDateKey]
        let folders = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))) ?? []).compactMap { url -> (URL, Date)? in
            // Never traverse or remove an unexpected symlink or file.
            guard let values = try? url.resourceValues(forKeys: keys), values.isDirectory == true,
                  values.isSymbolicLink != true, UUID(uuidString: url.lastPathComponent) != nil else { return nil }
            return (url, values.creationDate ?? .distantPast)
        }
        for (folder, _) in folders.sorted(by: { $0.1 > $1.1 }).dropFirst(max(0, count)) {
            try? fm.removeItem(at: folder)
        }
    }
}
