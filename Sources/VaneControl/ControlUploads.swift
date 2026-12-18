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

    /// Copies the request's files for `tab` and answers their paths.
    static func receive(_ r: ControlRequest, for tab: UUID) async throws -> [URL] {
        guard let list = r.params["files"] as? [[String: Any]], !list.isEmpty else {
            throw ControlError.bad("upload needs files")
        }
        let sources: [(name: String, fd: Int32)] = try list.map { item in
            guard let index = (item["fd"] as? NSNumber)?.intValue, r.descriptors.indices.contains(index) else {
                throw ControlError.bad("upload's files must be passed with the request; use the vane client")
            }
            return (name(item["name"] as? String), r.descriptors[index])
        }
        let folder = root.appendingPathComponent("\(getpid())").appendingPathComponent(UUID().uuidString)
        folders[tab, default: []].append(folder)
        return try await Task.detached { try copy(sources, into: folder) }.value
    }

    /// Only a file name: no folders, nothing hidden by a leading dot.
    nonisolated static func name(_ raw: String?) -> String {
        let last = ((raw ?? "") as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return last.isEmpty || last.hasPrefix(".") || last.contains("/") ? "upload" : last
    }

    private nonisolated static func copy(_ sources: [(name: String, fd: Int32)], into folder: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var used: Set<String> = []
        return try sources.map { source in
            var info = stat()
            guard fstat(source.fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw ControlError.refused("\(source.name) is not a file")
            }
            var name = source.name, n = 1
            while used.contains(name) { n += 1; name = "\(n)-" + source.name }
            used.insert(name)
            let url = folder.appendingPathComponent(name)
            let out = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard out >= 0 else { throw ControlError("failed", "could not copy \(name): \(String(cString: strerror(errno)))") }
            defer { close(out) }
            lseek(source.fd, 0, SEEK_SET)
            guard fcopyfile(source.fd, out, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
                throw ControlError("failed", "could not copy \(name): \(String(cString: strerror(errno)))")
            }
            return url
        }
    }

    /// Removes the copies of tabs that are gone. Called once per agent request.
    static func sweep() {
        guard !folders.isEmpty else { return }
        let open = Set(TabStore.all.flatMap { $0.everyTab.map(\.id) })
        for (tab, list) in folders where !open.contains(tab) {
            list.forEach { try? FileManager.default.removeItem(at: $0) }
            folders[tab] = nil
        }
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
