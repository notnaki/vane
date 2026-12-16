import Foundation
import WebKit

/// Identity for extension pages and newly created workers, including after a Develop change.
@MainActor package final class ExtensionUserAgent {
    private let views = NSHashTable<WKWebView>.weakObjects()
    package private(set) var effective = Settings.userAgent

    func configure(_ configuration: WKWebViewConfiguration) {
        // WebKit reuses navigation preferences for iframe loads and rejects a custom
        // user agent there. Set the full identity on each view, not its preferences.
        configuration.applicationNameForUserAgent = safariUA.components(separatedBy: "(KHTML, like Gecko) ").last
    }

    func apply() {
        effective = Settings.userAgent
        for view in views.allObjects { view.customUserAgent = effective }
    }

    package func track(_ view: WKWebView) {
        views.add(view)
        view.customUserAgent = effective
    }
}
