import AppKit
import UniformTypeIdentifiers
import WebKit

/// Native upload sheets belong to the requesting tab document and window. Returning
/// the panel's URLs lets WebKit grant its content process access to the selected files.
@MainActor package enum FileUploads {
    @MainActor private final class Pending {
        let panel = NSOpenPanel()
        weak var window: NSWindow?
        let isCurrent: @MainActor () -> Bool
        let completion: @MainActor ([URL]?) -> Void
        var closeObserver: NSObjectProtocol?
        var explanation: StyledAlert?

        init(window: NSWindow, isCurrent: @escaping @MainActor () -> Bool,
             completion: @escaping @MainActor ([URL]?) -> Void) {
            self.window = window; self.isCurrent = isCurrent; self.completion = completion
        }

        func stopObserving() {
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            closeObserver = nil
        }
    }
    private static var pending: [UUID: Pending] = [:]

    // Confirmed on 27.0.1, kept for the 27.0 release family pending a verified
    // engine fix. WKUIDelegate grants selected roots, but WebKit's form policy
    // rejects enumerated children before our navigation delegate is called.
    static func directoryUploadsUnavailable(on version: OperatingSystemVersion =
        ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        version.majorVersion == 27 && version.minorVersion == 0
    }

    static func choose(parameters: WKOpenPanelParameters, tab: Tab, web: WKWebView,
                       completion: @escaping @MainActor ([URL]?) -> Void) {
        guard tab.existingWeb === web else { completion(nil); return }
        choose(parameters: parameters, id: tab.id, web: web, isCurrent: { [weak tab, weak web] in
            guard let tab, let web else { return false }
            return tab.existingWeb === web
        }, completion: completion)
    }

    /// Extension pages share the same panel ownership and directory safeguards.
    /// The caller revokes this request when its document or presentation goes away.
    static func choose(parameters: WKOpenPanelParameters, id: UUID, web: WKWebView,
                       isCurrent: @escaping @MainActor () -> Bool,
                       completion: @escaping @MainActor ([URL]?) -> Void) {
        guard isCurrent(), let window = web.window, window.isVisible,
              !web.isOutOfSight, window.attachedSheet == nil,
              pending[id] == nil else { completion(nil); return }
        let request = Pending(window: window, isCurrent: { [weak web, weak window] in
            guard let web, let window else { return false }
            return isCurrent() && web.window === window && window.isVisible
                && !web.isOutOfSight
        }, completion: completion)
        let panel = request.panel
        panel.canChooseFiles = !parameters.allowsDirectories
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.treatsFilePackagesAsDirectories = parameters.allowsDirectories
        panel.canCreateDirectories = false
        if !parameters.allowsDirectories {
            func list(_ name: String) -> [String] {
                let selector = NSSelectorFromString(name)
                guard parameters.responds(to: selector) else { return [] }
                return parameters.perform(selector)?.takeUnretainedValue() as? [String] ?? []
            }
            // WebKit's own list adds HEIC where it converts to what the page takes.
            panel.allowedContentTypes = types(accepting: list("_acceptedMIMETypes"), extensions: list("_acceptedFileExtensions"),
                                              known: list("_allowedFileExtensions"))
        }
        pending[id] = request
        request.closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
                Task { @MainActor in
                    if pending[id] === request { cancel(tabID: id) }
                }
            }
        if parameters.allowsDirectories && directoryUploadsUnavailable() {
            let alert = StyledAlert()
            alert.symbol = "folder.badge.minus"
            alert.messageText = "Folder uploads unavailable"
            alert.informativeText = "This version of macOS WebKit can stop the page before a folder upload reaches the website. Vane has cancelled this folder selection. Use the website’s individual-file upload option, or try a different browser."
            alert.addButton(withTitle: "OK")
            request.explanation = alert
            alert.beginSheetModal(for: window) { _ in
                guard pending[id] === request else { return }
                pending.removeValue(forKey: id)
                request.stopObserving()
                completion(nil)
            }
            return
        }
        panel.beginSheetModal(for: window) { response in
            guard pending[id] === request else { return }
            pending.removeValue(forKey: id)
            request.stopObserving()
            completion(response == .OK && request.isCurrent() ? panel.urls : nil)
        }
    }

    /// The files the page's `accept` names; the panel greys out the rest, as in Safari. Empty is
    /// every file: also where the page names a kind macOS doesn't know, since the user may have one.
    nonisolated static func types(accepting mimeTypes: [String], extensions: [String], known: [String]) -> [UTType] {
        // Any text is every file: macOS doesn't know most kinds of source code for text.
        if mimeTypes.contains("text/plain") { return [] }
        let families: [String: UTType] = ["image/*": .image, "video/*": .movie, "audio/*": .audio]
        // Files it can't tell the kind of, by the name a page has for them.
        let unknown = ["image/*": ["jfif", "apng"], "image/jpeg": ["jfif"], "image/png": ["apng"],
                       "video/*": ["mkv", "vob"], "audio/*": ["mka", "weba"], "audio/webm": ["weba"]]
        var types = mimeTypes.flatMap { unknown[$0] ?? [] }.compactMap { UTType(filenameExtension: $0) }
        for name in mimeTypes {
            guard let type = families[name] ?? UTType(mimeType: name), !type.isDynamic else { return [] }
            types.append(type)
        }
        for name in extensions + known {
            guard !name.contains("*"), let type = UTType(filenameExtension: name.hasPrefix(".") ? String(name.dropFirst()) : name)
            else { return [] }
            types.append(type)
        }
        return types
    }

    /// Whether this tab's own upload panel is waiting for a person.
    package static func showing(tabID: UUID) -> Bool { pending[tabID] != nil }

    /// Resolve WebKit exactly once, including when AppKit's dismissal callback arrives
    /// after navigation, teardown, process termination, or a window-close notification.
    static func cancel(tabID: UUID) {
        AgentControlActivity.shared.dropChooser(tabID)
        guard let request = pending.removeValue(forKey: tabID) else { return }
        request.stopObserving()
        if let alert = request.explanation {
            request.window?.endSheet(alert.window, returnCode: .abort)
            alert.window.orderOut(nil)
        } else { request.panel.cancel(nil) }
        request.completion(nil)
    }
}

extension Tab {
    package func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        // A chooser an agent's action opens has no panel: the agent answers it (`vane browse upload`).
        if AgentControlActivity.shared.hold(parameters, tabID: id, answer: completionHandler) { return }
        FileUploads.choose(parameters: parameters, tab: self, web: webView, completion: completionHandler)
    }
}
