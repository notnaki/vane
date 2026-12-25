import AppKit
import VaneCore

/// Being the system's browser: taking urls from other apps, and asking (once) to be the
/// default. macOS routes `open -a Vane <url>` and every link click in Mail/Slack/Terminal
/// through a GetURL Apple Event, so without this handler Vane launches and shows a blank
/// window instead of the link.
///
/// ponytail: an Apple Event handler for GetURL only. There is no delegate method for it that
/// does not also swallow `odoc`, and files are better served by the real one —
/// `AppLifecycle.application(_:open:)`, which is where Finder ▸ Open With lands.
///
/// Info.plist keys make-app.sh must emit for any of this to take effect — LaunchServices
/// only offers an app as a browser if the bundle *declares* the schemes, and only lists it
/// in Open With if the bundle declares the document types. `Files.types` is the same list.
@MainActor package enum URLHandling {

    // MARK: - Incoming urls

    /// Call once at launch, before `app.run()`.
    package static func registerAppleEventHandler() {
        let manager = NSAppleEventManager.shared()
        manager.setEventHandler(handler, andSelector: #selector(Handler.getURL(_:withReply:)),
                                forEventClass: AEEventClass(kInternetEventClass),
                                andEventID: AEEventID(kAEGetURL))
        // Files — "Open With → Vane" on a PDF or an .html — are `odoc`, and AppKit's own
        // handler for that calls `application(_:open:)` on the delegate. See AppLifecycle.
    }

    /// NSAppleEventManager does not retain its handlers.
    private static let handler = Handler()

    /// Where a link from another app lands: whatever an Air Traffic Control rule says, else
    /// a Little Arc window (Arc's default, and Vane's), else a tab in the frontmost ordinary
    /// window. `AirTraffic.route` and `LittleArc.route` are both decisions on their own, so
    /// both can be proved without a window server.
    ///
    /// The rules are asked per url rather than for the batch: three links arriving together
    /// can perfectly well belong in three different places, which is the point of having them.
    /// `sender`: the bundle id of the app that sent the urls, so a site web app's "Open in
    /// Vane" is not routed straight back to it. `search`: asked for in Vane, so no web app gets it.
    package static func open(_ urls: [URL], sender: String? = nil, search: Bool = false, onReady: (@MainActor ([URL]) -> Void)? = nil) {
        AppLifecycle.shared.afterBootstrap {
            if let onReady { onReady(urls) }
            else {
                // A link to a site installed with Add to Dock opens that app, before Air
                // Traffic or Little Vane get a say.
                let rest = search ? urls : urls.filter { !WebApps.open($0, from: sender) }
                if !rest.isEmpty { LinksHooks.openURLs(rest) }
            }
        }
    }

    /// What we are willing to load from another app. A GetURL event is attacker-reachable
    /// (any process can send one), so nothing but real page loads gets through — a
    /// `javascript:` or `data:` url handed straight to the front tab would run in whatever
    /// origin happened to be there.
    package static func normalize(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(page: trimmed), let scheme = url.scheme?.lowercased(),
              ["http", "https", "file"].contains(scheme)
        else { return nil }
        return url
    }

    /// `normalize`, with a site web app's search made into this browser's own.
    package static func incoming(_ raw: String) -> (url: URL, search: Bool)? {
        guard let url = normalize(raw) else { return nil }
        guard let text = WebAppRules.searchText(url) else { return (url, false) }
        return Search.search(text).map { ($0, true) }
    }

    private final class Handler: NSObject {
        // The descriptor is unwrapped out here, in the nonisolated event-manager callback,
        // so only Sendable values (a String, an array of URLs) cross onto the main actor.
        @objc func getURL(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
            let raw = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue
            let pid = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value
            MainActor.assumeIsolated {
                guard let raw, let (url, search) = URLHandling.incoming(raw) else { return }
                let sender = pid.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
                URLHandling.open([url], sender: sender, search: search)
            }
        }
    }
}
