import WebKit
import vane

/// `chrome.pageCapture.saveAsMHTML`: the tab's page as WebKit archives it (its current
/// document, subresources and frames), rewritten as MHTML. Only a page the extension may
/// access, through its host permissions or `activeTab`, as in Chrome.
@MainActor enum ExtensionPageCaptureAPI {
    nonisolated static let script = #"""
        if (declared.has('pageCapture') && typeof api.pageCapture?.saveAsMHTML !== 'function') define(api, 'pageCapture', {
          saveAsMHTML(details, callback) {
            return answer((async () => {
              if (!Number.isInteger(details?.tabId)) throw new Error('A tab id must be an integer.');
              const text = await ask('pageCapture.save', {}, details.tabId);
              return new Blob([Uint8Array.from(atob(text), character => character.charCodeAt(0))], {type: 'multipart/related'});
            })(), callback);
          }
        });
        """#

    static func save(_ tab: ExtTab?, for context: WKWebExtensionContext) async throws -> String {
        // Only a page that has settled is captured, not one on its way to another address.
        guard let tab, let web = tab.tab?.existingWeb, let url = web.url,
              url == tab.tab?.currentURL else { throw ExtensionHost.Failure("The tab has no page to capture.") }
        func allowed(_ url: URL) -> Bool {
            ["http", "https", "file"].contains(url.scheme?.lowercased())
                && [.grantedExplicitly, .grantedImplicitly].contains(context.permissionStatus(for: url, in: tab))
        }
        guard allowed(url) else { throw ExtensionHost.Failure("Don't have permissions required to capture this page.") }
        let archive = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data, any Error>) in
            web.createWebArchiveData { done.resume(with: $0) }
        }
        // Checked for the page the archive holds, and the one showing now.
        guard let archived = mainResourceURL(archive), allowed(archived),
              let now = web.url, now == tab.tab?.currentURL, allowed(now) else {
            throw ExtensionHost.Failure("Don't have permissions required to capture this page.")
        }
        return try mhtml(archive, title: web.title ?? "", date: .now).base64EncodedString()
    }

    /// The address of the document a WebKit web archive holds.
    nonisolated static func mainResourceURL(_ archive: Data) -> URL? {
        guard let root = try? PropertyListSerialization.propertyList(from: archive, format: nil) as? [String: Any],
              let main = root["WebMainResource"] as? [String: Any],
              let url = main["WebResourceURL"] as? String else { return nil }
        return URL(string: url)
    }

    /// A WebKit web archive (a property list) as MHTML: the main resource first, then every
    /// subresource and frame, each once, base64-encoded.
    nonisolated static func mhtml(_ archive: Data, title: String, date: Date,
                                  boundary: String = "----MultipartBoundary--\(UUID().uuidString)----") throws -> Data {
        guard let root = try PropertyListSerialization.propertyList(from: archive, format: nil) as? [String: Any],
              let main = root["WebMainResource"] as? [String: Any] else { throw ExtensionHost.Failure("The page could not be captured.") }
        var resources: [[String: Any]] = []
        func collect(_ archive: [String: Any]) {
            if let main = archive["WebMainResource"] as? [String: Any] { resources.append(main) }
            resources += archive["WebSubresources"] as? [[String: Any]] ?? []
            for frame in archive["WebSubframeArchives"] as? [[String: Any]] ?? [] { collect(frame) }
        }
        collect(root)
        // A header line never takes a line break from the page.
        func line(_ text: String) -> String { text.filter { !$0.isNewline } }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        var out = """
            From: <Saved by Vane>\r
            Snapshot-Content-Location: \(line(main["WebResourceURL"] as? String ?? ""))\r
            Subject: =?utf-8?B?\(Data(title.utf8).base64EncodedString())?=\r
            Date: \(formatter.string(from: date))\r
            MIME-Version: 1.0\r
            Content-Type: multipart/related;\r
            \ttype="text/html";\r
            \tboundary="\(boundary)"\r
            \r

            """
        var seen = Set<String>()
        for resource in resources {
            guard let data = resource["WebResourceData"] as? Data, let url = resource["WebResourceURL"] as? String,
                  seen.insert(url).inserted else { continue }
            let charset = (resource["WebResourceTextEncodingName"] as? String).map { ";charset=" + line($0) } ?? ""
            out += "--\(boundary)\r\nContent-Type: \(line(resource["WebResourceMIMEType"] as? String ?? "application/octet-stream"))\(charset)\r\n"
                + "Content-Transfer-Encoding: base64\r\nContent-Location: \(line(url))\r\n\r\n"
                + data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed]) + "\r\n\r\n"
        }
        return Data((out + "--\(boundary)--\r\n").utf8)
    }
}
