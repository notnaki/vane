import Foundation
import Darwin
import VaneCore

package enum BackupPaths {
    package static func names(for id: UUID) -> Set<String> {
        let suffix = ProfileManager.suffix(id)
        return Set(["spaces\(suffix).json", "session\(suffix).json", "spacestate\(suffix).json",
                    "vane\(suffix).db", "easels-\(id.uuidString).json", "space-templates\(suffix).json"])
    }
    package static func isOwned(_ name: String) -> Bool {
        if ReadingQueueFiles.parseOwnedName(name) != nil { return true }
        if name == "profiles.json" { return true }
        if name.hasPrefix("FilterLists/") {
            let part = String(name.dropFirst("FilterLists/".count))
            return part.hasSuffix(".txt") && UUID(uuidString: String(part.dropLast(4))) != nil
                && !part.contains("/") && !part.contains("\\")
        }
        guard !name.contains("/"), !name.contains("\\") else { return false }
        for (prefix, ext) in [("spaces", ".json"), ("session", ".json"), ("spacestate", ".json"), ("vane", ".db"),
                              ("space-templates", ".json")] {
            if name == prefix + ext { return true }
            if name.hasPrefix(prefix + "-"), name.hasSuffix(ext) {
                let value = String(name.dropFirst(prefix.count + 1).dropLast(ext.count))
                if let id = UUID(uuidString: value), value == id.uuidString.lowercased(),
                   id != ProfileManager.defaultID { return true }
            }
        }
        if name.hasPrefix("easels-"), name.hasSuffix(".json") {
            let value = String(name.dropFirst(7).dropLast(5))
            return UUID(uuidString: value).map { value == $0.uuidString } ?? false
        }
        return false
    }
    package static func isOriginal(_ name: String) -> Bool {
        if isOwned(name) { return true }
        // Operational fallback generations participate in exact restore rollback,
        // but are never accepted as extra files in a healthy exported backup.
        if name.hasSuffix(".previous") {
            let base = String(name.dropLast(".previous".count))
            if (base.hasPrefix("session") || base.hasPrefix("spacestate")), isOwned(base) { return true }
        }
        for suffix in ["-wal", "-shm"] where name.hasSuffix(suffix) {
            let base = String(name.dropLast(suffix.count))
            if base.hasSuffix(".db"), isOwned(base) { return true }
        }
        return false
    }
}

extension BackupCodec {
    package static func validate(_ archive: BackupArchive) throws {
        try validate(archive, allowed: archive.damage != nil && archive.reason == .beforeRestore
            ? BackupPaths.isOriginal : BackupPaths.isOwned)
    }
    package static func encode(_ archive: BackupArchive, password: String? = nil) throws -> Data {
        try validate(archive)
        let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
        let data = try encoder.encode(archive)
        guard data.count <= limit else { throw BackupError.tooLarge }
        return try password.map { try BackupEncryption.seal(data, password: $0) } ?? data
    }
    package static func decode(_ data: Data, password: String? = nil) throws -> BackupArchive {
        let archive = try unseal(data, password: password)
        try validate(archive)
        return archive
    }
    package static func read(_ url: URL, password: String? = nil) throws -> BackupArchive { try decode(BackupIO.read(url), password: password) }
    package static func write(_ archive: BackupArchive, to url: URL, password: String? = nil,
                      writer: (Data, URL) throws -> Void = BackupIO.write) throws {
        try BackupIO.checkFile(url, mayBeMissing: true)
        try writer(encode(archive, password: password), url)
    }
}

/// Private, durable replacement writes. The temp inode starts at 0600; fsync the
/// payload and its directory so a journal never promises bytes that only lived in RAM.
package enum BackupIO: ICloudRemovalStorage {
    package static func checkFile(_ url: URL, mayBeMissing: Bool = false) throws {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if mayBeMissing && errno == ENOENT { return }
            throw posixError()
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw BackupError.storage("Choose a regular file; symbolic links are not supported.") }
    }
    package static func directory(_ url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true else { throw BackupError.storage("The recovery folder is not a regular directory.") }
        } else {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            try syncDirectory(url.deletingLastPathComponent())
        }
    }
    package static func read(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw BackupError.storage("The backup source is not a regular file.") }
        guard info.st_size >= 0, info.st_size <= BackupCodec.limit else { throw BackupError.tooLarge }
        let data = try handle.read(upToCount: BackupCodec.limit + 1) ?? Data()
        guard data.count <= BackupCodec.limit else { throw BackupError.tooLarge }
        return data
    }
    package static func write(_ data: Data, _ url: URL) throws {
        try checkFile(url, mayBeMissing: true)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".backup-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temp) }
        try handle.write(contentsOf: data)
        guard fsync(fd) == 0 else { throw posixError() }
        try handle.close()
        guard rename(temp.path, url.path) == 0 else { throw posixError() }
        try syncDirectory(url.deletingLastPathComponent())
    }
    /// A save-panel URL: the sandbox grants that file only, so the sibling temp
    /// file `write` uses gets EPERM. Write in place; a failed new file is removed.
    package static func writeSelected(_ data: Data, _ url: URL) throws {
        try checkFile(url, mayBeMissing: true)
        let existed = FileManager.default.fileExists(atPath: url.path)
        // Writing in place empties the old file first: not onto a disk the new one won't fit.
        // ponytail: a disk pulled out mid-write still loses the old copy.
        if existed, let room = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey, .fileSizeKey]),
           let free = room.volumeAvailableCapacity, free + (room.fileSize ?? 0) < data.count { throw CocoaError(.fileWriteOutOfSpace) }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            // The create mode only applies to a new file; an overwritten one keeps its own. Another
            // person's file can be written to and not made private: refused before it is emptied.
            guard fchmod(fd, 0o600) == 0, ftruncate(fd, 0) == 0 else { throw posixError() }
            try handle.write(contentsOf: data)
            guard fsync(fd) == 0 else { throw posixError() }
            try handle.close()
        } catch {
            try? handle.close()
            if !existed { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }
    package static func remove(_ url: URL) throws {
        try checkFile(url)
        try FileManager.default.removeItem(at: url)
        try syncDirectory(url.deletingLastPathComponent())
    }
    package static func syncDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw posixError() }
    }
    package static func posixError() -> Error { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
