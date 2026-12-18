import AppKit
import VaneCore
import WebKit

/// Site web apps: which installed app (File ▸ Add to Dock…, in VaneMenu/AddToDock.swift)
/// claims a link. Here because the tab's navigation policy asks. The app itself is
/// `Sources/VaneWebApp`. Design: docs/superpowers/specs/2026-12-15-site-web-apps-design.md.
///
/// One array scan per link from another app or per cross-site link click; never per frame.
@MainActor package enum WebApps {
    package static var installPage: (Tab) -> Void = { _ in }

    package struct Installed: Equatable {
        package let scope: URL
        package let id: String
        package let url: URL
        package let name: String
    }

    private static var cache: [Installed]?
    package static var installed: [Installed] {
        if let cache { return cache }
        let found = scan()
        cache = found
        return found
    }

    /// ~/Applications in the real home (Vane's sandbox reads it through the home-relative
    /// /Applications/ exception it already has).
    package static var applicationsFolder: URL {
        let home = getpwuid(getuid()).flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home).appendingPathComponent("Applications", isDirectory: true)
    }

    static func scan() -> [Installed] {
        let apps = (try? FileManager.default.contentsOfDirectory(at: applicationsFolder, includingPropertiesForKeys: nil)) ?? []
        return apps.compactMap { app in
            guard app.pathExtension == "app",
                  let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
                  let id = info["CFBundleIdentifier"] as? String, id.hasPrefix(WebAppRules.bundlePrefix),
                  let scope = (info[WebAppRules.scopeKey] as? String).flatMap(URL.init(string:))
            else { return nil }
            return Installed(scope: scope, id: id, url: app,
                             name: info["CFBundleDisplayName"] as? String ?? app.deletingPathExtension().lastPathComponent)
        }
    }

    package static func reindex() { cache = nil }

    /// `profile`: the same site added from two profiles makes two apps; a click in a tab
    /// prefers the app made from that tab's profile.
    package static func app(for url: URL, profile: UUID? = nil) -> Installed? {
        let all = installed
        guard !all.isEmpty else { return nil }
        guard let id = WebAppRules.route(url, apps: all.map { ($0.scope, $0.id) }, profile: profile?.uuidString)
        else { return nil }
        return all.first { $0.id == id }
    }

    /// Opens `url` in its installed web app. False if none claims it, or if the app that
    /// would is `sender` itself (its "Open in Vane"). If the app has gone (trashed since
    /// the last scan) the url comes back to Vane's own routing.
    package static func open(_ url: URL, from sender: String? = nil, profile: UUID? = nil) -> Bool {
        // A web app sending one of its own pages ("Open in Vane") wants Vane, not itself and
        // not the same site's app from another profile.
        if let sender, installed.contains(where: { $0.id == sender && WebAppRules.inScope(url, scope: $0.scope) }) {
            return false
        }
        guard let app = app(for: url, profile: profile) else { return false }
        NSWorkspace.shared.open([url], withApplicationAt: app.url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard error != nil else { return }
            Task { @MainActor in
                reindex()
                LinksHooks.openURLs([url])
            }
        }
        return true
    }

    /// A user's plain link click in a tab, from a page outside the app's scope into it.
    /// Typed urls, redirects, scripts, modified clicks and clicks within the site stay in Vane.
    package static func shouldRoute(_ action: WKNavigationAction, from source: URL?, profile: UUID) -> Bool {
        guard action.navigationType == .linkActivated, action.targetFrame?.isMainFrame == true,
              action.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty,
              let url = action.request.url, let app = app(for: url, profile: profile) else { return false }
        return source.map { !WebAppRules.inScope($0, scope: app.scope) } ?? true
    }
}
