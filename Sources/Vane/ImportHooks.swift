// Hooks the VaneImport module fills at launch (docs/agents/modules.md).
import Combine
import Foundation
import SwiftUI

/// The welcome's "Bring your browser" step.
@MainActor package protocol WelcomeImport: AnyObject {
    var objectWillChange: ObservableObjectPublisher { get }
    var isIdle: Bool { get }
    var isImporting: Bool { get }
    var isComplete: Bool { get }
    var canConfirm: Bool { get }
    func scan() async
    func cancelScan()
    func confirm() async
    func view(palette: WelcomePalette) -> AnyView
}

@MainActor package enum ImportHooks {
    /// Import Passwords… for a profile.
    package static var choosePasswords: (UUID) -> Void = { _ in }
    /// Import Bookmarks… for a profile.
    package static var chooseBookmarks: (UUID) -> Void = { _ in }
    /// Import History and Bookmarks…
    package static var chooseBrowser: () -> Void = {}
    /// Import from Arc…
    package static var chooseArc: () -> Void = {}
    /// Import Arc Export File…
    package static var chooseArcExport: () -> Void = {}
    /// The welcome's importer for a window's store, reading browsers under a home folder.
    package static var welcome: (TabStore, URL) -> (any WelcomeImport)? = { _, _ in nil }
    /// `vane selfcheck`'s import checks.
    package static var selfCheck: () -> [(String, Bool)] = { [] }
    /// `vane browsercheck`: an HttpOnly, SameSite=Strict cookie (host, name, value) built the
    /// way Arc import builds one.
    package static var arcCookie: (String, String, String) -> HTTPCookie? = { _, _, _ in nil }
}
