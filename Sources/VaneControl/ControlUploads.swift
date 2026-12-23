import Foundation
import vane

/// Files an agent uploads (`vane browse upload`). The client passes each file open
/// (`ControlFiles`); they are copied, streamed, into this launch's own temporary folder,
/// `tmp/VaneControlUploads/<pid>/<uuid>/<name>`, and the page gets those copies, which
/// WebKit reads from disk at any size. A tab's copies go once the tab is gone, and a
/// launch removes what an ended one left.
@MainActor enum ControlUploads {
    static var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent("VaneControlUploads") }
    private static var folders: [UUID: [URL]] = [:]
    /// What the volume must still have free once the copies are made.
    nonisolated static let spare: Int64 = 1 << 30

    /// Copies the request's files for `tab` and answers their paths. `multiple` false
    /// refuses more than one file before anything is copied.
    static func receive(_ r: ControlRequest, for tab: UUID, multiple: Bool = true) async throws -> [URL] {
        guard let list = r.params["files"] as? [[String: Any]], !list.isEmpty else {
            throw ControlError.bad("upload needs files")
        }
        guard multiple || list.count == 1 else { throw ControlError.refused("that file input takes one file") }
        let sources: [(name: String, fd: Int32)] = try list.map { item in
            guard let index = (item["fd"] as? NSNumber)?.intValue, r.descriptors.indices.contains(index) else {
                throw ControlError.bad("upload's files must be passed with the request; use the vane client")
            }
            return (name(item["name"] as? String), r.descriptors[index])
        }
        let sizes: [Int64] = try sources.map { source in
            var info = stat()
            guard fstat(source.fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw ControlError.refused("\(source.name) is not a file")
            }
            return Int64(info.st_size)
        }
        var volume = statfs()
        let total = sizes.reduce(0, +)
        if statfs(FileManager.default.temporaryDirectory.path, &volume) == 0,
           Int64(volume.f_bavail) * Int64(volume.f_bsize) - total < spare {
            throw ControlError.refused("not enough disk space to copy \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) "
                + "of uploads and keep 1 GB free")
        }
        // Made here, before it is listed for the tab: a sweep mid-copy removes it for good,
        // and the copy then fails instead of making it again.
        let folder = root.appendingPathComponent("\(getpid())").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders[tab, default: []].append(folder)
        let files = zip(sources, sizes).map { (name: $0.name, fd: $0.fd, size: $1) }
        // Stop cancels the request, not this detached copy: the flag reaches it between chunks.
        let stop = StopFlag()
        do {
            return try await withTaskCancellationHandler {
                try await Task.detached { try copy(files, into: folder, stop: stop) }.value
            } onCancel: { stop.set() }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Set once, read between chunks on the copy's thread.
    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    /// Only a file name: no folders, nothing hidden by a leading dot.
    nonisolated static func name(_ raw: String?) -> String {
        let last = ((raw ?? "") as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return last.isEmpty || last.hasPrefix(".") || last.contains("/") ? "upload" : last
    }

    /// Copies at most each file's size when it was checked, so a file still growing can't fill the disk.
    private nonisolated static func copy(_ sources: [(name: String, fd: Int32, size: Int64)], into folder: URL,
                                         stop: StopFlag) throws -> [URL] {
        var used: Set<String> = []
        var chunk = [UInt8](repeating: 0, count: 1 << 20)
        return try sources.map { source in
            var name = source.name, n = 1
            // The volume ignores case: "A.txt" and "a.txt" are one file.
            while !used.insert(name.lowercased()).inserted { n += 1; name = "\(n)-" + source.name }
            let url = folder.appendingPathComponent(name)
            func failed() -> ControlError { ControlError("failed", "could not copy \(name): \(String(cString: strerror(errno)))") }
            // The folder isn't made again here: one swept because its tab closed stays gone.
            let out = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard out >= 0 else { throw errno == ENOENT ? ControlError.refused("the tab closed during the upload") : failed() }
            defer { close(out) }
            var offset: Int64 = 0
            while offset < source.size {
                if stop.isSet { throw CancellationError() }
                let want = Int(min(Int64(chunk.count), source.size - offset))
                let got = chunk.withUnsafeMutableBytes { pread(source.fd, $0.baseAddress, want, off_t(offset)) }
                if got < 0 && errno == EINTR { continue }
                guard got >= 0 else { throw failed() }
                if got == 0 { break }    // the file shrank: what there is
                var written = 0
                while written < got {
                    let w = chunk.withUnsafeBytes { write(out, $0.baseAddress! + written, got - written) }
                    if w < 0 && errno == EINTR { continue }
                    guard w > 0 else { throw failed() }
                    written += w
                }
                offset += Int64(got)
            }
            return url
        }
    }

    /// Removes the copies of tabs that are gone. Called once per agent request, as a backstop to `forget`.
    static func sweep() {
        guard !folders.isEmpty else { return }
        let open = Set(TabStore.all.flatMap { $0.everyTab.map(\.id) })
        for tab in folders.keys where !open.contains(tab) { forget(tab: tab) }
    }

    /// A closed tab's copies (`ControlHooks.tabClosed`).
    static func forget(tab: UUID) {
        folders.removeValue(forKey: tab)?.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    /// At launch: the folders of Vane processes that have ended (another copy may share the tmp folder).
    static func removeLeftovers() {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        for entry in entries {
            guard let pid = Int32(entry), pid != getpid(), kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: root.appendingPathComponent(entry))
        }
    }
}
