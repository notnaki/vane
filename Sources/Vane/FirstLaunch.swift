import AppKit
import SwiftUI

/// Capture this before startup creates profiles, Spaces, or the history database. A
/// pending welcome survives an interrupted launch; an upgrade never becomes a new install.
@MainActor final class FirstLaunchState {
    private let defaults: UserDefaults
    private static let key = "firstLaunchWelcome"

    init(defaults: UserDefaults) { self.defaults = defaults }

    package func prepare(directory: URL) -> Bool {
        if let saved = defaults.string(forKey: Self.key) { return saved == "pending" }
        guard let shouldShow = Self.isFresh(directory) else { return false }
        defaults.set(shouldShow ? "pending" : "completed", forKey: Self.key)
        return shouldShow
    }

    func complete() { defaults.set("completed", forKey: Self.key) }

    private static func isFresh(_ directory: URL) -> Bool? {
        do {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            return !names.contains { name in
                name == "profiles.json" || name.hasSuffix(".db")
                    || name.hasSuffix("session.json") || name.hasSuffix("spaces.json")
            }
        } catch let error as NSError {
            return error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError ? true : nil
        }
    }
}

/// Keep incoming links in the real browser while setup fills its window. The welcome
/// itself (its window content, steps and artwork) is VaneWindows' `FirstLaunchFlow`,
/// reached through `WindowsHooks.presentWelcome`; vane keeps whether it is needed and
/// whether it is up, which menus, window events and incoming links read.
@MainActor package enum FirstLaunch {
    private static let state = FirstLaunchState(defaults: .vane)
    package private(set) static var needed = false
    /// Set by VaneWindows while the welcome fills the browser window.
    package static var isPresenting = false

    package static func prepare() {
        needed = state.prepare(directory: Store.directory)
    }

    @discardableResult package static func presentIfNeeded() -> Bool {
        guard needed, !isPresenting else { return false }
        return WindowsHooks.presentWelcome()
    }

    /// Setup finished: the welcome is not shown again.
    package static func complete() {
        state.complete()
        needed = false
    }
}
