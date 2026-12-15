import AppKit
import VaneCore
import WebKit

/// Site web apps, Vane's half: File ▸ Add to Dock… (Safari's name for it), and sending links
/// into an installed app. The app itself is `Sources/VaneWebApp`; the unsandboxed
/// WebAppInstaller service builds it (see WebAppInstalling.swift).
/// Design: docs/superpowers/specs/2026-12-15-site-web-apps-design.md.
///
/// Cold path only: a menu command, and one array scan per link from another app or per
/// cross-site link click.
@MainActor package enum WebApps {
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
    static var applicationsFolder: URL {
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

    package static func app(for url: URL) -> Installed? {
        let all = installed
        guard !all.isEmpty, let id = WebAppRules.route(url, apps: all.map { ($0.scope, $0.id) }) else { return nil }
        return all.first { $0.id == id }
    }

    /// Opens `url` in its installed web app. False if none claims it. If the app has gone
    /// (trashed since the last scan) the url comes back to Vane's own routing.
    package static func open(_ url: URL) -> Bool {
        guard let app = app(for: url) else { return false }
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
    package static func shouldRoute(_ action: WKNavigationAction, from source: URL?) -> Bool {
        guard action.navigationType == .linkActivated, action.targetFrame?.isMainFrame == true,
              action.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty,
              let url = action.request.url, let app = app(for: url) else { return false }
        return source.map { !WebAppRules.inScope($0, scope: app.scope) } ?? true
    }

    // MARK: - Add to Dock

    package static func canAdd(_ tab: Tab?) -> Bool {
        guard let tab, !tab.isPrivate, tab.existingWeb != nil,
              let scheme = tab.currentURL?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    package static func addToDock(_ tab: Tab?) {
        guard let tab, canAdd(tab), let web = tab.existingWeb, let pageURL = tab.currentURL else { return }
        let window = web.window ?? NSApp.keyWindow
        Task { @MainActor in
            let page = await PageInfo.read(web, pageURL: pageURL, fallbackTitle: tab.title)
            let image = await page.icon() ?? tab.favicon
            let tile = Tile.render(image, letter: page.name)
            let profile = tab.profileID
            let bundleID = WebAppRules.bundleID(scope: page.scope, profile: profile.uuidString)
            var name = page.name
            if installed.contains(where: { $0.name == name && $0.id != bundleID }),
               let profileName = ProfileManager.shared.profiles.first(where: { $0.id == profile })?.name {
                name += " (\(profileName))"
            }
            guard let chosen = await ask(name: name, host: page.scope.host ?? "", tile: tile, in: window) else { return }
            guard let pixels = AppIconPersistence.pixels(from: tile) else { return fail("The icon could not be drawn.", in: window) }
            let request = ["name": chosen, "bundleID": bundleID,
                           "startURL": page.start.absoluteString, "scope": page.scope.absoluteString]
            let result = await install(request, icon: pixels)
            guard let path = result.path else { return fail(result.error ?? "The installer did not answer.", in: window) }
            reindex()

            let domains = WebAppRules.cookieDomains(scopeHost: page.scope.host ?? "")
            let cookies = await ProfileManager.dataStore(for: profile).httpCookieStore.allCookies()
                .filter { WebAppRules.cookieMatches($0.domain, domains: domains) }
            let config = NSWorkspace.OpenConfiguration()
            if let json = WebAppRules.encodeCookies(cookies) { config.environment = [WebAppRules.cookiesEnv: json] }
            // Already running from an earlier install: it keeps its own login, and this
            // launch only brings it forward.
            _ = try? await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config)
        }
    }

    private static func ask(name: String, host: String, tile: NSImage, in window: NSWindow?) async -> String? {
        let alert = NSAlert()
        alert.messageText = "Add to Dock"
        alert.informativeText = "Adds an app for \(host) to your Applications folder. It opens in its own window, signed in as you are here."
        alert.icon = tile
        let field = NSTextField(string: name)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        field.placeholderString = "Name"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        let response: NSApplication.ModalResponse
        if let window {
            response = await withCheckedContinuation { done in alert.beginSheetModal(for: window) { done.resume(returning: $0) } }
        } else {
            response = alert.runModal()
        }
        guard response == .alertFirstButtonReturn else { return nil }
        return WebAppRules.fileName(field.stringValue)
    }

    private static func fail(_ message: String, in window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = "Couldn’t add this site to the Dock"
        alert.informativeText = message
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    private static func install(_ request: [String: String], icon: Data) async -> (path: String?, error: String?) {
        await Task.detached(priority: .userInitiated) { () -> (String?, String?) in
            let service = Bundle.main.bundleURL.appendingPathComponent("Contents/XPCServices/\(WebAppBundle.serviceName).xpc")
            guard let requirement = AppIconPersistence.signingRequirement(for: service) else {
                return (nil, "The installer is missing from this copy of Vane.")
            }
            let connection = NSXPCConnection(serviceName: WebAppBundle.serviceName)
            connection.remoteObjectInterface = NSXPCInterface(with: VaneWebAppInstalling.self)
            connection.setCodeSigningRequirement(requirement)
            connection.resume()
            defer { connection.invalidate() }
            return await withCheckedContinuation { done in
                let once = Once(done)
                let proxy = connection.remoteObjectProxyWithErrorHandler { once.finish((nil, $0.localizedDescription)) }
                guard let installer = proxy as? VaneWebAppInstalling else { once.finish((nil, "No installer.")); return }
                installer.install(request, icon: icon) { path, error in once.finish((path, error)) }
            }
        }.value
    }

    /// XPC may call the error handler and the reply both; resume once.
    private final class Once: @unchecked Sendable {
        private var continuation: CheckedContinuation<(String?, String?), Never>?
        private let lock = NSLock()
        init(_ c: CheckedContinuation<(String?, String?), Never>) { continuation = c }
        func finish(_ value: (String?, String?)) {
            lock.lock(); let c = continuation; continuation = nil; lock.unlock()
            c?.resume(returning: value)
        }
    }
}

// MARK: - Reading the site

/// What the page says about itself: its web app manifest, touch icon and title.
@MainActor struct PageInfo {
    var name: String
    var start: URL
    var scope: URL
    var iconCandidates: [URL]

    static func read(_ web: WKWebView, pageURL: URL, fallbackTitle: String) async -> PageInfo {
        let script = """
        (() => {
          const href = s => { const e = document.querySelector(s); return e ? e.href : null; };
          const size = e => Math.max(0, ...(e.getAttribute('sizes') || '').split(/\\s+/).map(s => parseInt(s, 10) || 0));
          const links = [...document.querySelectorAll('link[rel~="icon"], link[rel~="apple-touch-icon"], link[rel~="apple-touch-icon-precomposed"]')]
            .map(e => ({ href: e.href, size: size(e) + (/apple-touch/.test(e.rel) ? 180 : 0) }))
            .sort((a, b) => b.size - a.size).map(e => e.href);
          const meta = document.querySelector('meta[name="application-name"]');
          return { title: document.title, manifest: href('link[rel="manifest"]'), app: meta ? meta.content : null, icons: links };
        })()
        """
        let found = (try? await web.evaluateJavaScript(script, contentWorld: .defaultClient)) as? [String: Any] ?? [:]
        var info = PageInfo(name: (found["app"] as? String) ?? (found["title"] as? String) ?? fallbackTitle,
                            start: pageURL, scope: WebAppRules.scope(start: pageURL, manifestScope: nil),
                            iconCandidates: (found["icons"] as? [String] ?? []).compactMap(URL.init(string:)))
        if let manifestString = found["manifest"] as? String, let manifestURL = URL(string: manifestString),
           let manifest = await fetchJSON(manifestURL) {
            if let n = (manifest["short_name"] as? String) ?? (manifest["name"] as? String), !n.isEmpty { info.name = n }
            if let s = manifest["start_url"] as? String, let start = URL(string: s, relativeTo: manifestURL)?.absoluteURL,
               start.host == pageURL.host, ["http", "https"].contains(start.scheme ?? "") { info.start = start }
            info.scope = WebAppRules.scope(start: info.start, manifestScope: manifest["scope"] as? String)
            let icons = (manifest["icons"] as? [[String: Any]] ?? [])
                .filter { !(($0["purpose"] as? String) ?? "any").split(separator: " ").allSatisfy { $0 == "monochrome" } }
                .sorted { size($0) > size($1) }
                .compactMap { ($0["src"] as? String).flatMap { URL(string: $0, relativeTo: manifestURL)?.absoluteURL } }
            info.iconCandidates = icons + info.iconCandidates
        }
        // A start url outside its own scope would open the browser on launch.
        if !WebAppRules.inScope(info.start, scope: info.scope) { info.scope = WebAppRules.scope(start: info.start, manifestScope: nil) }
        let trimmed = info.name.trimmingCharacters(in: .whitespacesAndNewlines)
        info.name = trimmed.isEmpty ? (pageURL.host ?? "Web App") : trimmed
        return info
    }

    private static func size(_ icon: [String: Any]) -> Int {
        ((icon["sizes"] as? String) ?? "").split(separator: " ")
            .compactMap { Int($0.split(separator: "x").first ?? "") }.max() ?? 0
    }

    private static func fetchJSON(_ url: URL) async -> [String: Any]? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let (data, _) = try? await URLSession.shared.data(from: url), data.count < 1_000_000 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The first candidate that loads as an image, biggest first.
    func icon() async -> NSImage? {
        for url in iconCandidates.prefix(6) where ["http", "https", "data"].contains(url.scheme?.lowercased() ?? "") {
            if let (data, _) = try? await URLSession.shared.data(from: url), data.count < 5_000_000,
               let image = NSImage(data: data), image.size.width >= 16 { return image }
        }
        return nil
    }
}

/// The Dock icon: the site's icon on a macOS-shaped tile, so a 32-pixel favicon doesn't
/// float alone in the Dock. Big square icons fill the tile; small ones sit on white.
@MainActor enum Tile {
    static func render(_ icon: NSImage?, letter: String) -> NSImage {
        let side: CGFloat = 1024, inset: CGFloat = 100, radius: CGFloat = 185
        let plate = NSRect(x: inset, y: inset, width: side - inset * 2, height: side - inset * 2)
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            let shape = NSBezierPath(roundedRect: plate, xRadius: radius, yRadius: radius)
            NSGraphicsContext.current?.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            shadow.shadowBlurRadius = 20; shadow.shadowOffset = NSSize(width: 0, height: -10)
            shadow.set()
            NSColor.white.setFill(); shape.fill()
            NSGraphicsContext.current?.restoreGraphicsState()
            shape.addClip()
            if let icon, let rep = icon.bestRepresentation(for: plate, context: nil, hints: nil),
               max(rep.pixelsWide, Int(icon.size.width)) >= 144 {
                icon.draw(in: plate)
            } else if let icon {
                let s = plate.width * 0.55
                icon.draw(in: NSRect(x: plate.midX - s / 2, y: plate.midY - s / 2, width: s, height: s))
            } else {
                NSColor.systemGray.setFill(); shape.fill()
                let initial = String(letter.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
                let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 480, weight: .semibold),
                                                                 .foregroundColor: NSColor.white]
                let text = NSAttributedString(string: initial, attributes: attributes)
                let size = text.size()
                text.draw(at: NSPoint(x: plate.midX - size.width / 2, y: plate.midY - size.height / 2))
            }
            return true
        }
    }
}
