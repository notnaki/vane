import Foundation
import WebKit
import vane

/// Blocking services and immutable page conversion must never inherit a UI task's executor.
enum NativePageWork {
    static func run<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler {
            let value = try await worker.value
            try Task.checkCancellation()
            return value
        } onCancel: { worker.cancel() }
    }
}

enum ViewSourcePage {
    /// Bounds native input and worst-case escaping to 8 MiB and 48 MiB respectively.
    static let maximumBytes = 8 * 1024 * 1024
    static let script = "(() => { const html = document.documentElement.outerHTML; return html.length <= \(maximumBytes) ? html : null; })()"
    struct TooLarge: LocalizedError {
        var errorDescription: String? { "This page is too large to view its source (8 MB limit)." }
    }

    static func build(_ html: String) throws -> String {
        guard html.utf8.count <= maximumBytes else { throw TooLarge() }
        // Same tokens as the error pages, so dark mode and Vane's palette carry over.
        var output = """
            <meta charset=utf-8><style>\(PageStyle.css)
            body { display: block; height: auto; padding: 0; }
            pre { margin: 0; padding: 20px 24px; tab-size: 4; white-space: pre-wrap; word-break: break-word;
                  font: 12px/1.6 ui-monospace, SFMono-Regular, Menlo, monospace; }
            ::selection { background: color-mix(in srgb, var(--accent) 30%, transparent); }
            </style><pre>
            """
        output.reserveCapacity(html.utf8.count + output.utf8.count + 6)
        // One pass and one output allocation; no intermediate full-DOM escaped copies.
        for (offset, scalar) in html.unicodeScalars.enumerated() {
            if offset.isMultiple(of: 65_536) { try Task.checkCancellation() }
            switch scalar {
            case "&": output += "&amp;"
            case "<": output += "&lt;"
            case ">": output += "&gt;"
            default: output.unicodeScalars.append(scalar)
            }
        }
        output += "</pre>"
        return output
    }
}

extension Tab {
    /// ⌥⌘U. ponytail: WebKit has no view-source: handler, so this is the page's own HTML
    /// in a <pre>. No syntax highlighting — that is what the inspector is for.
    func showSource(into store: TabStore) {
        // An Easel, Settings or an empty tab has no page, and asking for `web` would make one.
        guard let page = existingWeb else { return }
        viewSourceTask?.cancel()
        let request = UUID()
        viewSourceRequest = request
        let pageURL = page.url, document = readingDocumentGeneration
        let host = pageURL?.host ?? "page", profile = profileID
        page.evaluateJavaScript(ViewSourcePage.script) { [weak self, weak store, weak page] html, error in
            guard let self, let store, let page, error == nil, !self.tornDown,
                  self.existingWeb === page, page.url == pageURL,
                  self.readingDocumentGeneration == document, self.viewSourceRequest == request,
                  store.profileID == profile else { return }
            guard let html = html as? String else {
                Toasts.show("Page too large to show", kind: .info, detail: ViewSourcePage.TooLarge().localizedDescription, in: store)
                return
            }
            self.viewSourceTask = Task { [weak self, weak store, weak page] in
                do {
                    let source = try await NativePageWork.run { try ViewSourcePage.build(html) }
                    guard let self, let store, let page, !self.tornDown, !self.suspended,
                          self.existingWeb === page, page.url == pageURL,
                          self.readingDocumentGeneration == document, self.viewSourceRequest == request,
                  store.profileID == profile else { return }
                    let tab = store.newBlankTab()
                    tab.title = "Source of " + host
                    tab.web.loadHTMLString(source, baseURL: nil)
                } catch {
                    guard let self, let store, let page, !self.tornDown,
                          self.existingWeb === page, page.url == pageURL,
                          self.readingDocumentGeneration == document, self.viewSourceRequest == request,
                          !Task.isCancelled else { return }
                    Toasts.show("Couldn’t show page source", kind: .error, detail: error.localizedDescription, in: store)
                }
            }
        }
    }
}
