import AppKit
import SwiftUI
import vane
import VaneLinks

/// Puts the welcome in the browser's window and takes it down again. Keep incoming links
/// in the real browser while setup fills its window.
@MainActor enum FirstLaunchFlow {
    /// `FirstLaunch.isPresenting` (vane) follows this.
    private static var presentation: FirstLaunchPresentation? {
        didSet { FirstLaunch.isPresenting = presentation != nil }
    }

    /// `FirstLaunch.presentIfNeeded` has checked that the welcome is needed and not up.
    static func present() -> Bool {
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
        FirstLaunch.complete()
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
