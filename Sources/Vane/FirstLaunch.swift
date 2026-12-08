import AppKit
import SwiftUI

/// Capture this before startup creates profiles, Spaces, or the history database. A
/// pending welcome survives an interrupted launch; an upgrade never becomes a new install.
@MainActor final class FirstLaunchState {
    private let defaults: UserDefaults
    private static let key = "firstLaunchWelcome"

    init(defaults: UserDefaults) { self.defaults = defaults }

    func prepare(directory: URL) -> Bool {
        if let saved = defaults.string(forKey: Self.key) { return saved == "pending" }
        let shouldShow = Self.isFresh(directory)
        defaults.set(shouldShow ? "pending" : "completed", forKey: Self.key)
        return shouldShow
    }

    func complete() { defaults.set("completed", forKey: Self.key) }

    /// Only a folder that can be read and holds a profile, a session or a database is a
    /// returning user. A folder that cannot be read says nothing either way, and guessing
    /// "returning" would be for good: this launch goes on to write the very files the next
    /// launch would take as proof. The welcome can be skipped; a missed one never comes back.
    private static func isFresh(_ directory: URL) -> Bool {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return true }
        return !names.contains { name in
            name == "profiles.json" || name.hasSuffix(".db")
                || name.hasSuffix("session.json") || name.hasSuffix("spaces.json")
        }
    }

    /// Offline checks over a scratch defaults suite and temporary folders.
    static func check() -> [(String, Bool)] {
        let suite = "vane.firstlaunch.check.\(ProcessInfo.processInfo.processIdentifier)"
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vane-firstlaunch-check-\(UUID().uuidString)", isDirectory: true)
        defer {
            UserDefaults.dropScratchSuite(suite)
            try? FileManager.default.removeItem(at: root)
        }
        func fresh(_ prepare: (FirstLaunchState) -> Bool) -> (shown: Bool, saved: String?) {
            guard let defaults = UserDefaults(suiteName: suite) else { return (false, "unavailable") }
            defaults.removePersistentDomain(forName: suite)
            let shown = prepare(FirstLaunchState(defaults: defaults))
            return (shown, defaults.string(forKey: key))
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let missing = fresh { $0.prepare(directory: root.appendingPathComponent("missing")) }
        let empty = root.appendingPathComponent("empty", isDirectory: true)
        try? fm.createDirectory(at: empty, withIntermediateDirectories: true)
        let emptyResult = fresh { $0.prepare(directory: empty) }
        let returning = root.appendingPathComponent("returning", isDirectory: true)
        try? fm.createDirectory(at: returning, withIntermediateDirectories: true)
        try? Data("{}".utf8).write(to: returning.appendingPathComponent("profiles.json"))
        let returningResult = fresh { $0.prepare(directory: returning) }
        // A regular file where the folder should be cannot be listed (ENOTDIR): a read
        // error that is not "no such file".
        let unreadable = root.appendingPathComponent("not-a-folder")
        try? Data().write(to: unreadable)
        let unreadableResult = fresh { $0.prepare(directory: unreadable) }
        let pendingAgain: Bool = {
            guard let defaults = UserDefaults(suiteName: suite) else { return false }
            return FirstLaunchState(defaults: defaults).prepare(directory: returning)
        }()
        return [
            ("a missing data folder shows the welcome", missing.shown && missing.saved == "pending"),
            ("an empty data folder shows the welcome", emptyResult.shown && emptyResult.saved == "pending"),
            ("a folder with a profile list is a returning user",
             !returningResult.shown && returningResult.saved == "completed"),
            ("a folder that cannot be read shows the welcome rather than skipping it for good",
             unreadableResult.shown && unreadableResult.saved == "pending"),
            ("a pending welcome survives the files its launch writes", pendingAgain),
        ]
    }
}

/// Keep incoming links in the real browser while setup fills its window.
@MainActor enum FirstLaunch {
    private static let state = FirstLaunchState(defaults: .vane)
    private(set) static var needed = false
    private static var presentation: FirstLaunchPresentation?
    static var isPresenting: Bool { presentation != nil }

    static func prepare() {
        needed = state.prepare(directory: Store.directory)
    }

    @discardableResult static func presentIfNeeded() -> Bool {
        guard needed, !isPresenting else { return false }
        let store = Windows.main ?? Windows.open()
        guard let host = store.window else { return false }
        let setup = FirstLaunchSetup(store: store, finish: { finish(store: store, host: host) })
        let welcome = FirstLaunchPresentation(host: host, content: AnyView(
            FirstLaunchView(setup: setup)
        ), onHostClose: { finish(store: store, host: host, showBrowser: false) })
        presentation = welcome
        welcome.show()
        return true
    }

    private static func finish(store: TabStore, host: NSWindow, showBrowser: Bool = true) {
        guard let welcome = presentation else { return }
        guard showBrowser else {
            welcome.close()
            presentation = nil
            return
        }
        state.complete()
        needed = false
        welcome.closeAndContinue {
            host.makeKeyAndOrderFront(nil)
            URLHandling.promptIfNotDefaultOnce()
            if store.current == nil, store.palette == nil { store.openPalette(.newTab) }
        }
        presentation = nil
    }
}

/// Bundled onboarding artwork: the app icon and the search engines' icons.
@MainActor enum WelcomeArtwork {
    static let icon = load("WelcomeIcon", extension: "png")

    static func engineIcon(_ engine: SearchEngine) -> NSImage {
        load("Search-" + engine.id, extension: "png")
    }

    private static func load(_ name: String, extension ext: String) -> NSImage {
        guard let url = AppResources.bundle.url(forResource: name, withExtension: ext, subdirectory: "WelcomeAssets"),
              let image = NSImage(contentsOf: url) else { return NSImage(size: .zero) }
        return image
    }
}
