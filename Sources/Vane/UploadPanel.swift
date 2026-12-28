import AppKit
import UniformTypeIdentifiers
import WebKit

/// What a page's Choose File panel offers. Also compiled into the site web app host
/// (make-app.sh), so it uses nothing else of Vane's.
@MainActor enum UploadPanel {
    // Confirmed on 27.0.1, kept for the 27.0 release family pending a verified
    // engine fix. WKUIDelegate grants selected roots, but WebKit's form policy
    // rejects enumerated children before our navigation delegate is called.
    nonisolated static func directoryUploadsUnavailable(on version: OperatingSystemVersion =
        ProcessInfo.processInfo.operatingSystemVersion) -> Bool {
        version.majorVersion == 27 && version.minorVersion == 0
    }

    static func configure(_ panel: NSOpenPanel, for parameters: WKOpenPanelParameters) {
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
}
