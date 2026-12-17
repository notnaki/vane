import WebKit
import ExtensionResourceBridge

/// Registry class methods need WebKit's main run loop initialized even when no window
/// has opened yet. A nonpersistent store does this without a page or a disk-backed store.
@MainActor package enum WebKitStartup {
    private static let browserOwner = VaneWebProcessPoolOwner()
    private static let extensionOwner = VaneWebProcessPoolOwner()

    /// Every release, not only macOS 26: a configuration left without a pool gets a
    /// WebProcessPool of its own, and a new pool lists every installed font on the main
    /// thread the first time it launches a page (`registerUserInstalledFonts`, about 20 ms)
    /// — once per new tab, inside the click that opened it.
    static func configureBrowser(_ configuration: WKWebViewConfiguration) {
        browserOwner.configure(configuration)
    }

    static func configureExtensionPages(_ configuration: WKWebViewConfiguration) {
        if #unavailable(macOS 27) { extensionOwner.configure(configuration) }
    }

    private static let initialized: Void = { _ = WKWebsiteDataStore.nonPersistent() }()

    package static func prepare() { _ = initialized }
}
