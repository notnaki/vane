import Foundation
import Synchronization
import vane
import VaneUpdater

/// Fetching a store extension: its download, the version rule, and the verified unpack.
extension ChromeWebStore {
    var downloadURL: URL { storeURL("redirect") }

    private func storeURL(_ response: String) -> URL {
        var components = URLComponents(string: "https://clients2.google.com/service/update2/crx")!
        components.queryItems = [URLQueryItem(name: "response", value: response),
            URLQueryItem(name: "prodversion", value: Settings.chromeVersion),
            URLQueryItem(name: "acceptformat", value: "crx3"),
            URLQueryItem(name: "x", value: "id=\(id)&installsource=ondemand&uc")]
        return components.url!
    }

    /// The version the store has, without downloading it: some are many megabytes, and
    /// most days nothing is new. Nil when it does not say.
    func latestVersion() async -> String? {
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard isValid, let (data, _) = try? await session.data(from: storeURL("updatecheck")) else { return nil }
        return Self.version(in: data)
    }

    static func version(in reply: Data) -> String? {
        let xml = try? XMLDocument(data: reply, options: .nodeLoadExternalEntitiesNever)
        return try? xml?.nodes(forXPath: "//*[local-name()='updatecheck'][@status='ok']/@version").first?.stringValue
    }

    static func trustedDownload(_ url: URL) -> Bool {
        url.scheme == "https" && url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
            && ["clients2.google.com", "clients2.googleusercontent.com"].contains(url.host ?? "")
    }

    package static func isNewer(_ candidate: String, than current: String) -> Bool {
        func version(_ text: String) -> [Int]? {
            let parts = text.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...4).contains(parts.count) else { return nil }
            let values = parts.compactMap { part -> Int? in
                guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                      let number = Int(part), number <= 65_535 else { return nil }
                return number
            }
            guard values.count == parts.count else { return nil }
            return values + Array(repeating: 0, count: 4 - values.count)
        }
        guard let candidate = version(candidate), let current = version(current) else { return false }
        return current.lexicographicallyPrecedes(candidate)
    }

    /// Caller owns the private workspace and removes it on every outcome.
    package func prepare(in workspace: URL) async throws -> URL {
        guard isValid else { throw Failure(detail: "The saved store extension ID is invalid.") }
        let cancellation = Mutex<(cancelled: Bool, download: UpdateDownload?)>((false, nil))
        let package = workspace.appendingPathComponent("extension.crx")
        _ = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                do {
                    let download = try UpdateDownload.start(url: downloadURL, destination: package,
                        maxBytes: Int64(ChromeExtensionPackage.maximumBytes), trusted: Self.trustedDownload) {
                            continuation.resume(with: $0)
                        }
                    cancellation.withLock { state in
                        state.download = download
                        if state.cancelled { download.cancel() }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            cancellation.withLock { state in state.cancelled = true; state.download?.cancel() }
        }
        try Task.checkCancellation()
        return try await Task.detached(priority: .utility) {
            let zip = try ChromeExtensionPackage.verifiedZIP(Data(contentsOf: package, options: .mappedIfSafe), id: id)
            let archive = workspace.appendingPathComponent("extension.zip")
            try zip.write(to: archive, options: .withoutOverwriting)
            var limits = UpdateArchive.Limits()
            limits.compressedBytes = Int64(ChromeExtensionPackage.maximumBytes)
            limits.fileBytes = Int64(ExtensionCodeStore.fileLimit)
            limits.totalBytes = Int64(ExtensionCodeStore.totalLimit)
            limits.entries = ExtensionCodeStore.entryLimit
            let folder = workspace.appendingPathComponent("unpacked", isDirectory: true)
            try UpdateArchive.extract(zip: archive, to: folder, limits: limits)
            return folder
        }.value
    }
}
