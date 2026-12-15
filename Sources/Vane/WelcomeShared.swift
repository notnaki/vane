import AppKit
import SwiftUI

// The onboarding (VaneWindows) shares these with the browser importer's onboarding view
// (VaneImport, through `ImportHooks.WelcomeImport`), so they stay in vane.

package enum WelcomeImportSource: String, CaseIterable, Identifiable {
    case arc = "Arc", chrome = "Chrome", safari = "Safari", firefox = "Firefox", brave = "Brave"
    case zen = "Zen", orion = "Orion", edge = "Edge", chromium = "Chromium", vivaldi = "Vivaldi", opera = "Opera"
    package var id: String { rawValue }
    var bundleID: String {
        switch self {
        case .arc: "company.thebrowser.Browser"
        case .chrome: "com.google.Chrome"
        case .safari: "com.apple.Safari"
        case .firefox: "org.mozilla.firefox"
        case .brave: "com.brave.Browser"
        case .zen: "app.zen-browser.zen"
        case .orion: "com.kagi.kagimacOS"
        case .edge: "com.microsoft.edgemac"
        case .chromium: "org.chromium.Chromium"
        case .vivaldi: "com.vivaldi.Vivaldi"
        case .opera: "com.operasoftware.Opera"
        }
    }
    @MainActor package var icon: NSImage? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
    }
    @MainActor package static var installedNames: Set<String> {
        Set(allCases.compactMap { source in
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: source.bundleID),
                  FileManager.default.fileExists(atPath: url.path),
                  Bundle(url: url)?.bundleIdentifier == source.bundleID else { return nil }
            return source.rawValue
        })
    }
}

package struct WelcomePalette {
    package let dark: Bool
    package init(dark: Bool) { self.dark = dark }
    package var ink: Color { dark ? Color(white: 0.94) : Color(red: 0.15, green: 0.17, blue: 0.15) }
    package var muted: Color { dark ? Color(red: 0.66, green: 0.69, blue: 0.67) : Color(red: 0.36, green: 0.40, blue: 0.37) }
    package var paper: Color { dark ? Color(white: 0.035) : Color(red: 0.96, green: 0.96, blue: 0.94) }
    package var surface: Color { dark ? Color(white: 0.09) : Color(red: 0.91, green: 0.93, blue: 0.90) }
    package var line: Color { ink.opacity(dark ? 0.15 : 0.18) }
}
