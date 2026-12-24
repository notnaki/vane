import Foundation
import Darwin
import Synchronization

/// Accepted extension code belongs to the profile, independently of the source bookmark.
/// Revision names and identities are UUIDs; no manifest-controlled path is a store path.
package struct ExtensionCodeStore: Sendable {
    package struct Record: Codable, Sendable {
        package init(identity: String, revision: String, sourcePath: String, name: String, version: String, summary: String, required: ExtensionAccess, optional: ExtensionAccess, compatibility: [String], integratedCapabilities: Set<String>? = nil, safari: SafariExtensionSource? = nil, store: ChromeWebStore? = nil, nativeMessagingErrorCompatibilityVersion: Int? = nil, iCloudIdentity: String? = nil, iCloudStoreID: String? = nil) {
            self.identity = identity; self.revision = revision; self.sourcePath = sourcePath; self.name = name; self.version = version; self.summary = summary; self.required = required; self.optional = optional; self.compatibility = compatibility; self.integratedCapabilities = integratedCapabilities; self.safari = safari; self.store = store; self.nativeMessagingErrorCompatibilityVersion = nativeMessagingErrorCompatibilityVersion; self.iCloudIdentity = iCloudIdentity; self.iCloudStoreID = iCloudStoreID
        }
        package var identity: String
        package var revision: String
        package var sourcePath: String
        package var name: String
        package var version: String
        package var summary: String
        package var required: ExtensionAccess
        package var optional: ExtensionAccess
        package var compatibility: [String]
        package var integratedCapabilities: Set<String>? = nil
        package var safari: SafariExtensionSource? = nil
        package var store: ChromeWebStore? = nil
        // Older installs retain their original scheme: changing origin strands IndexedDB and localStorage.
        package var usesSafariWebExtensionScheme: Bool? = nil
        // Some packages recognize their own popup by a runtime-ID/path suffix.
        // Keep the UUID prefix for per-install isolation. Never derive this from sync input.
        package var storeHostSuffix: String? = nil
        package var pageHost: String { identity.lowercased() + (storeHostSuffix.map { "." + $0 } ?? "") }
        package var installedAt: Date? = nil
        // Approval of error callbacks only; never native-host authorization.
        package var nativeMessagingErrorCompatibilityVersion: Int? = nil
        // Cloud entity identity is distinct from an existing local runtime/storage identity.
        package var iCloudIdentity: String? = nil
        // Portable installation source, without asserting a verified store runtime ID.
        package var iCloudStoreID: String? = nil
    }

    package struct Stage: Sendable {
        package let revision: String
        package let url: URL
        // A stage remains live through validation and consent, across store instances.
        private let lease: StageLease
        package init(revision: String, url: URL, lease: StageLease) {
            self.revision = revision
            self.url = url
            self.lease = lease
        }
    }

    package static let activeStages = Mutex<[String: Set<String>]>([:])

    package final class StageLease: Sendable {
        let root: String
        let revision: String
        let lock: AdvisoryLock?
        package init(root: String, revision: String, lock: AdvisoryLock?) {
            self.root = root; self.revision = revision; self.lock = lock
        }
        deinit {
            ExtensionCodeStore.activeStages.withLock { active in
                active[root]?.remove(revision)
                if active[root]?.isEmpty == true { active[root] = nil }
            }
        }
    }

    package final class AdvisoryLock: Sendable {
        let descriptor: Int32
        init(_ descriptor: Int32) { self.descriptor = descriptor }
        deinit { close(descriptor) }
    }

    package struct Problem: LocalizedError {
        package let errorDescription: String?
        package init(_ detail: String) { errorDescription = detail }
    }

    package static let fileLimit = 64 * 1024 * 1024
    // Filter-list extensions ship hundreds of megabytes of rulesets (AdBlock 6.54: 330 MB).
    package static let totalLimit = 512 * 1024 * 1024
    package static let entryLimit = 20_000
    package let root: URL

    package init(profileID: UUID, directory: URL = Store.directory) {
        root = directory.appendingPathComponent("Extensions", isDirectory: true)
            .appendingPathComponent(profileID.uuidString.lowercased(), isDirectory: true)
    }

    package var index: URL { root.appendingPathComponent("installations.json") }

    package func records() throws -> [String: Record] {
        guard FileManager.default.fileExists(atPath: index.path) else { return [:] }
        try checkDirectory(root)
        let data = try readRegular(index, limit: 4 * 1024 * 1024)
        let records = try JSONDecoder().decode([String: Record].self, from: data)
        try validate(records)
        return records
    }

    package func validate(_ records: [String: Record]) throws {
        guard records.count <= 1000,
              Set(records.values.map { $0.identity.lowercased() }).count == records.count,
              Set(records.values.map { $0.revision.lowercased() }).count == records.count,
              records.allSatisfy({ key, record in
                  UUID(uuidString: record.identity) != nil && UUID(uuidString: record.revision) != nil
                      && (record.iCloudIdentity.map { UUID(uuidString: $0) != nil } ?? true)
                      && (record.storeHostSuffix.map(ChromeWebStore.validID) ?? true)
                      && (record.iCloudStoreID.map(ChromeWebStore.validID) ?? true)
                      && (record.safari.map { $0.isValid && $0.key == key } ?? !key.hasPrefix("/safari-extension/"))
                      && (record.store.map { $0.isValid && $0.key == key && record.safari == nil } ?? !key.hasPrefix("/chrome-web-store/"))
              }),
              Set(records.values.compactMap { $0.safari?.runtimeID }).count == records.values.filter({ $0.safari != nil }).count else {
            throw Problem("Saved extension metadata is invalid or exceeds the 1,000 installation limit. Your extension files have been retained.")
        }
    }

    package func code(for record: Record) -> URL {
        root.appendingPathComponent("revisions", isDirectory: true).appendingPathComponent(record.revision, isDirectory: true)
    }

    /// A Safari extension's frozen bundle, where `stage(_:appExtension:)` put it.
    package func bundle(for record: Record) -> URL? {
        record.safari == nil ? nil : code(for: record).appendingPathComponent("extension.appex", isDirectory: true)
    }

    /// The folder holding a record's manifest: the one it was reviewed from and is loaded from.
    package func resources(for record: Record) -> URL {
        bundle(for: record).map { $0.appendingPathComponent("Contents/Resources", isDirectory: true) } ?? code(for: record)
    }

    /// A current readable index and an unowned revision lease prove code unused.
    /// Recovery metadata may contain other references, so retain its code. Advisory
    /// locks coordinate publication and acceptance with other Vane processes.
    /// `keeping`: revisions the caller has just read as installed. Each of the others costs a
    /// fresh read of the index, which at launch was one per extension before the first window.
    func sweepUnreferencedRevisions(keeping: Set<String> = []) throws {
        try Self.activeStages.withLock { active in
            let base = open(root.deletingLastPathComponent().deletingLastPathComponent().path,
                            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard base >= 0 else { return }
            defer { close(base) }
            let extensions = openat(base, "Extensions", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard extensions >= 0 else { return }
            defer { close(extensions) }
            let profile = openat(extensions, root.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard profile >= 0 else { return }
            defer { close(profile) }
            guard let transaction = try advisoryLock(profile, name: ".revisions.lock", nonBlocking: true) else { return }
            defer { withExtendedLifetime(transaction) {} }
            guard !(try directoryNames(profile)).contains(where: { $0.hasPrefix("metadata-recovery-") }) else { return }
            let revisions = openat(profile, "revisions", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard revisions >= 0 else { return }
            defer { close(revisions) }
            for name in try directoryNames(revisions) {
                guard UUID(uuidString: name) != nil, !keeping.contains(name.lowercased()),
                      !(active[root.resolvingSymlinksInPath().standardizedFileURL.path] ?? []).contains(name.lowercased()) else { continue }
                var info = stat()
                guard fstatat(revisions, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT == S_IFDIR else { continue }
                // Unleased revisions can belong to an older Vane process that does
                // not participate in this protocol. Their inactivity is unknowable.
                guard let lease = try advisoryLock(profile, name: Self.leaseName(name), nonBlocking: true, create: false) else { continue }
                // A different process may have committed this revision while we waited
                // for its lease. Re-read the index after acquiring it, never a snapshot.
                let metadata = openat(profile, "installations.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard metadata >= 0 else { return }
                let data = try readRegular(metadata, limit: 4 * 1024 * 1024)
                let records = try JSONDecoder().decode([String: Record].self, from: data)
                try validate(records)
                if !records.values.contains(where: { $0.revision.lowercased() == name.lowercased() }) {
                    try removeDirectory(name, parent: revisions)
                    _ = unlinkat(profile, Self.leaseName(name), 0)
                }
                withExtendedLifetime(lease) {}
            }
        }
    }

    package static func leaseName(_ revision: String) -> String { ".revision-" + revision.lowercased() + ".lease" }

    package func advisoryLock(_ parent: Int32, name: String, nonBlocking: Bool, create: Bool = true) throws -> AdvisoryLock? {
        let descriptor = openat(parent, name, O_RDWR | (create ? O_CREAT : 0) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            if nonBlocking { return nil }
            throw Problem("Extension storage could not be locked safely. Check profile storage permissions and retry.")
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            if nonBlocking { return nil }
            throw Problem("The extension storage lock is not a regular file.")
        }
        var result: Int32
        repeat { result = flock(descriptor, LOCK_EX | (nonBlocking ? LOCK_NB : 0)) } while result != 0 && errno == EINTR
        guard result == 0 else {
            let code = errno
            close(descriptor)
            if nonBlocking || code == ENOTSUP || code == ENOSYS || code == EINVAL { return nil }
            throw Problem("Extension storage could not be locked safely. Retry when its disk is available.")
        }
        return AdvisoryLock(descriptor)
    }

    package func directoryNames(_ descriptor: Int32) throws -> [String] {
        let listingFD = dup(descriptor)
        guard listingFD >= 0 else { throw Problem("Extension storage could not be read. Existing files are retained.") }
        guard let listing = fdopendir(listingFD) else {
            close(listingFD)
            throw Problem("Extension storage could not be read. Existing files are retained.")
        }
        defer { closedir(listing) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(listing) else {
                guard errno == 0 else { throw Problem("Extension storage could not be read. Existing files are retained.") }
                return names
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    /// Anchored descriptors prevent a replaced profile/revisions directory or an
    /// internal symlink from redirecting cleanup into another profile or source.
    private func removeDirectory(_ name: String, parent: Int32, depth: Int = 0) throws {
        guard depth <= 64 else { throw Problem("An unused extension revision has too many nested folders to remove safely.") }
        let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return }
        defer { close(directory) }
        var opened = stat()
        guard fstat(directory, &opened) == 0 else { return }
        for child in try directoryNames(directory) {
            var info = stat()
            guard fstatat(directory, child, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            if info.st_mode & S_IFMT == S_IFDIR { try removeDirectory(child, parent: directory, depth: depth + 1) }
            else if unlinkat(directory, child, 0) != 0 { throw Problem("An unused extension revision could not be removed.") }
        }
        var current = stat()
        guard fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == opened.st_dev, current.st_ino == opened.st_ino else { return }
        guard unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw Problem("An unused extension revision could not be removed.") }
    }

    package static func removeProfile(_ profileID: UUID, directory: URL = Store.directory) throws {
        let store = Self(profileID: profileID, directory: directory)
        if FileManager.default.fileExists(atPath: store.root.path) {
            try store.checkDirectory(store.root)
            try FileManager.default.removeItem(at: store.root)
        }
    }

    package func checkDirectory(_ directory: URL) throws {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw Problem("Vane’s extension storage is unavailable or is a symbolic link. Restore the profile’s Extensions folder and retry.")
        }
    }

    private func readRegular(_ url: URL, limit: Int) throws -> Data {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw Problem("Saved extension metadata is unreadable. Restore its file permissions and retry.") }
        return try readRegular(descriptor, limit: limit)
    }

    package func readRegular(_ descriptor: Int32, limit: Int) throws -> Data {
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, info.st_size <= limit else { throw Problem("Saved extension metadata is invalid or too large.") }
        // Large accepted resources stay file-backed: the runtime snapshot keeps every
        // resource for the extension's lifetime, and clean mapped pages can be evicted.
        // Accepted revisions are never rewritten in place (see resources(in:)).
        // ponytail: an outside process truncating a mapped file under Vane's container would
        // fault (SIGBUS) on the next read of an unread page; copy instead if that ever matters.
        if info.st_size >= 1024 * 1024 {
            let size = Int(info.st_size)
            guard let mapped = mmap(nil, size, PROT_READ, MAP_PRIVATE, descriptor, 0), mapped != MAP_FAILED else {
                throw Problem("An accepted extension resource is unreadable.")
            }
            return Data(bytesNoCopy: mapped, count: size, deallocator: .custom { pointer, count in munmap(pointer, count) })
        }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw Problem("Saved extension metadata is too large.") }
        return data
    }
}
