import AppKit
import vane

/// Read access to another browser's data folder, one browser at a time (GHSA-3q55-53j5-c8rx).
///
/// Vane.entitlements names no browser folder: a standing read-only exception would let Vane
/// read every browser's history and cookies on every launch. Instead the first import from a
/// browser opens the panel already pointed at that browser's folder, and the security-scoped
/// bookmark of the user's pick (`ScopedPaths`) lets later imports from it go ahead without
/// asking again. Outside the sandbox (tests, development runs) every folder is readable and
/// nothing is asked.
@MainActor enum ImportAccess {
    /// Every browser with a known data folder, in the order the importer lists them.
    nonisolated static var browsers: [String] {
        var seen = Set<String>()
        let names = BrowserImport.chromiumVendors.map(\.0) + BrowserImport.geckoVendors.map(\.0)
            + IndieImport.browsers.map(\.name) + ["Orion", "Safari"]
        return names.filter { seen.insert($0).inserted }
    }

    /// The folder, relative to the home folder, one grant has to cover for `browser`: all
    /// that discovery and every reader of that browser opens. Nil for a browser found only by
    /// shape; those come in through "Choose Profile Folder…".
    nonisolated static func folder(for browser: String) -> String? {
        let support = "Library/Application Support/"
        switch browser {
        case "Safari": return "Library/Safari"
        case "Orion": return support + "Orion"
        // Arc's Spaces (StorableSidebar.json) sit beside "User Data", so the grant is Arc's own.
        case "Arc": return support + "Arc"
        default: break
        }
        // An Arc replacement's library folder also holds its Chromium profile (Crest/Chromium).
        if let indie = IndieImport.browsers.first(where: { $0.name == browser }) { return support + indie.folder }
        if let gecko = BrowserImport.geckoVendors.first(where: { $0.0 == browser }) { return support + gecko.1 }
        return BrowserImport.chromiumVendors.first { $0.0 == browser }.map { support + $0.1 }
    }

    /// The pick has to be exactly the browser's folder (the panel opens on it). A folder inside
    /// would not reach all the data, and one above (~/Library, Application Support) would keep
    /// a standing grant to every other browser's data, which is what this replaces.
    nonisolated static func accepts(_ picked: URL, expected: URL, home: URL) -> Bool {
        func parts(_ url: URL) -> [String] { url.resolvingSymlinksInPath().standardizedFileURL.pathComponents }
        let pick = parts(picked), base = parts(home)
        return pick.count > base.count && Array(pick.prefix(base.count)) == base && pick == parts(expected)
    }

    nonisolated static func key(_ browser: String) -> String { "importAccess." + browser }

    /// The browsers whose folders are readable now: nil outside the sandbox, where all are.
    /// Resolving a saved grant starts its access, so call this when an import begins.
    static func allowed() -> Set<String>? {
        guard AppIcon.isSandboxed else { return nil }
        return Set(browsers.filter { ScopedPaths.availableURL(key($0)) != nil })
    }

    /// Installed browsers that still need a grant, found without opening their data: the
    /// app bundle in /Applications or ~/Applications, which the entitlements still cover,
    /// or Launch Services for the welcome screen's browsers.
    static func needingAccess(allowed: Set<String>?, home: URL = BrowserImport.sourceHome) -> [String] {
        guard let allowed else { return [] }
        let installed = installedBrowsers(home: home)
        return browsers.filter { installed.contains($0) && !allowed.contains($0) }
    }

    /// Every other browser without a grant: one whose app wasn't found (uninstalled, like an
    /// Arc whose data stayed behind, or in a Setapp subfolder) may still have data, and its
    /// folder can't be checked without a grant. Offered under "Allow Another Browser…".
    nonisolated static func otherBrowsers(allowed: Set<String>?, needing: [String]) -> [String] {
        guard let allowed else { return [] }
        return browsers.filter { !allowed.contains($0) && !needing.contains($0) }
    }

    /// App names that differ from the browser's name.
    private static let appNames: [String: [String]] = [
        "Chrome": ["Google Chrome"], "Edge": ["Microsoft Edge"], "Brave": ["Brave Browser"],
        "Zen": ["Zen", "Zen Browser"], "Circa": ["Circa", "Orbit"],
    ]

    static func installedBrowsers(home: URL = BrowserImport.sourceHome) -> Set<String> {
        let fm = FileManager.default
        let folders = [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
        var installed = WelcomeImportSource.installedNames
        for browser in browsers where !installed.contains(browser) {
            let apps = appNames[browser] ?? [browser]
            if apps.contains(where: { app in
                folders.contains { fm.fileExists(atPath: $0.appendingPathComponent(app + ".app").path) }
            }) { installed.insert(browser) }
        }
        return installed
    }

    /// True when `browser`'s folder is readable now, asking for it first when it isn't.
    static func ensure(_ browser: String, home: URL = BrowserImport.sourceHome) -> Bool {
        guard AppIcon.isSandboxed else { return true }
        return ScopedPaths.availableURL(key(browser)) != nil || request(browser, home: home)
    }

    /// Ask for `browser`'s folder in the open panel, already showing it, and keep the pick.
    /// False when the user cancels, picks another folder, or the grant can't be kept.
    @discardableResult
    static func request(_ browser: String, home: URL = BrowserImport.sourceHome) -> Bool {
        guard let relative = folder(for: browser) else { return false }
        let expected = home.appendingPathComponent(relative, isDirectory: true)
        let shown = "~/" + relative
        let panel = NSOpenPanel()
        panel.title = "Allow Access to \(browser)"
        panel.message = "Allow Vane to read \(browser)’s data to import it. Vane only reads this folder "
            + "and changes nothing in \(browser). It asks once; later imports from \(browser) use the same access."
        panel.prompt = "Allow"
        panel.directoryURL = expected
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let picked = panel.url else { return false }

        let refused = StyledAlert()
        refused.symbol = "folder.badge.questionmark"
        guard accepts(picked, expected: expected, home: home) else {
            refused.messageText = "That isn’t \(browser)’s data folder."
            refused.informativeText = "To import from \(browser), choose \(shown), the folder Vane opened. "
                + "Vane didn’t keep access to \(picked.lastPathComponent)."
            refused.runModal()
            return false
        }
        guard ScopedPaths.replace(picked, at: key(browser)) else {
            refused.messageText = "Vane couldn’t keep access to \(browser)’s data."
            refused.informativeText = "Try again, and choose \(shown)."
            refused.runModal()
            return false
        }
        return true
    }
}
