import AppKit
import VaneCore
import VaneMedia
import vane
import WebKit

/// File ▸ Add to Dock… (Safari's name): turns the current site into its own app in
/// ~/Applications. Reads the page's manifest and icon, asks for a name, has the unsandboxed
/// WebAppInstaller service build and sign the app (WebAppInstalling.swift), then opens it
/// with the site's login. Routing links into installed apps is `WebApps` in vane.
/// Design: docs/superpowers/specs/2026-12-15-site-web-apps-design.md.
@MainActor package enum AddToDock {

    static func canAdd(_ tab: Tab?) -> Bool {
        guard let tab, !tab.isPrivate, tab.existingWeb != nil,
              let scheme = tab.currentURL?.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// Tabs whose name and icon are still being fetched, or whose sheet is up.
    private static var adding = Set<Tab.ID>()

    static func addToDock(_ tab: Tab?) {
        guard let tab, canAdd(tab), let web = tab.existingWeb, let pageURL = tab.currentURL else { return }
        let window = web.window ?? NSApp.keyWindow
        // The app has no "visit anyway": it would only ever say the site couldn't be opened.
        guard tab.certificateTrusted else {
            return fail("This Mac doesn’t trust the site’s certificate, so an app for it couldn’t open the site. Vane opens it because you chose to visit it anyway.", in: window)
        }
        guard adding.insert(tab.id).inserted else { return }
        Task { @MainActor in
            defer { adding.remove(tab.id) }
            let page = await PageInfo.read(web, pageURL: pageURL, fallbackTitle: tab.title, profileID: tab.profileID)
            let image = await page.icon() ?? tab.favicon
            let tile = Tile.render(image, letter: page.name)
            let profile = tab.profileID
            // The copies this replaces are the ones recorded for the same site and profile,
            // plus the id such a copy had before ids were per install.
            let replaces = WebApps.recordedIDs(scope: page.scope, profile: profile)
                + [WebAppRules.legacyBundleID(scope: page.scope, profile: profile.uuidString)]
            var name = page.name
            if WebApps.installed.contains(where: { $0.name == name && !replaces.contains($0.id) }),
               let profileName = ProfileManager.shared.profiles.first(where: { $0.id == profile })?.name {
                name += " (\(profileName))"
            }
            // From before per-install ids: these take no links any more.
            let outdated = oldApps().filter { WebAppBundle.isWebAppID($0.id, hexDigits: 12) }
            guard let chosen = await ask(name: name, host: page.scope.host ?? "", tile: tile,
                                         outdated: outdated.map(\.name), in: window) else { return }
            if let error = await make(chosen, start: page.start, scope: page.scope, profile: profile,
                                      replaces: replaces, icon: tile) { return fail(error, in: window) }
            if let old = outdated.first(where: { replaces.contains($0.id) }) { explainLeftovers(of: [old.id], in: window) }
        }
    }

    /// Installs, records and opens one app, signed in as `profile`. What went wrong, or nil.
    static func make(_ name: String, start: URL, scope: URL, profile: UUID, replaces: [String], icon: NSImage) async -> String? {
        guard let pixels = AppIconPersistence.pixels(from: icon) else { return "The icon could not be drawn." }
        // A new id each time: see `WebAppRules.newBundleID`.
        let bundleID = WebAppRules.newBundleID()
        let request = ["name": name, "bundleID": bundleID, "replaces": replaces.joined(separator: " "),
                       "startURL": start.absoluteString, "scope": scope.absoluteString]
        let result = await install(request, icon: pixels)
        guard let path = result.path, let signature = result.signature else {
            return result.error ?? "The installer did not answer."
        }
        // Recorded under the signature the installer replied with, which links and the
        // sign-in hand-off go by.
        let app = URL(fileURLWithPath: path)
        guard WebApps.record(id: bundleID, app: app, signature: signature, scope: scope, profile: profile, name: name) else {
            return "The new app could not be verified."
        }
        let domains = WebAppRules.cookieDomains(scopeHost: scope.host ?? "")
        let cookies = await ProfileManager.dataStore(for: profile).httpCookieStore.allCookies()
            .filter { WebAppRules.cookieMatches($0.domain, domains: domains) }
        // Checked again after the wait above.
        guard WebApps.isRecorded(bundleID, at: app) else { return "The new app changed before it could be opened." }
        open(app, handingOver: cookies)
        return nil
    }

    /// The installer replaced these copies. macOS keeps Vane out of their containers, so only
    /// the user can delete them.
    static func explainLeftovers(of ids: [String], in window: NSWindow?) {
        let alert = NSAlert(), one = ids.count == 1
        alert.messageText = one ? "The old app was replaced" : "The old apps were replaced"
        alert.informativeText = """
            \(one ? "Its" : "Their") saved data, including \(one ? "its login" : "their logins"), is still on this Mac. To remove it, \
            quit the old \(one ? "app if it is" : "apps if they are") open, choose Go ▸ Go to Folder in Finder, enter \
            \(one ? "the path below, and move that folder" : "each path below, and move those folders") to the Trash.

            \(ids.map { "~/Library/Containers/" + $0 }.joined(separator: "\n"))
            """
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// Launches the app with the login. The cookies go in a 0600 file in Vane's own
    /// temporary folder, inside its App Data–protected container, and the app is opened
    /// *with that file*: Launch Services lends the sandboxed app read access to it, and
    /// nothing shows up in `ps` the way an environment variable or argument would. Vane
    /// deletes the file once the app has had time to read it; leftovers from a quit go at
    /// the next Add to Dock.
    private static func open(_ app: URL, handingOver cookies: [HTTPCookie]) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("WebAppLogins", isDirectory: true)
        // Leftovers only: a file younger than a minute may still be on its way to an app.
        for old in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        where ((try? old.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast) < Date(timeIntervalSinceNow: -60) {
            try? FileManager.default.removeItem(at: old)
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension(WebAppRules.cookiesExtension)
        // The copy this one replaced may still be open, at the same path: without this, macOS
        // would bring that one forward and give it the login.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        guard let json = WebAppRules.encodeCookies(cookies),
              FileManager.default.createFile(atPath: file.path, contents: Data(json.utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            NSWorkspace.shared.openApplication(at: app, configuration: configuration); return
        }
        NSWorkspace.shared.open([file], withApplicationAt: app, configuration: configuration) { _, _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { try? FileManager.default.removeItem(at: file) }
        }
    }

    private static func ask(name: String, host: String, tile: NSImage, outdated: [String],
                            in window: NSWindow?) async -> String? {
        let alert = NSAlert()
        alert.messageText = "Add to Dock"
        alert.informativeText = "Adds an app for \(host) to your Applications folder. It opens in its own window, signed in as you are here."
        if !outdated.isEmpty {
            alert.informativeText += "\n\nAdded by an earlier version of Vane, and no longer opening links: "
                + "\(outdated.formatted(.list(type: .and))). To replace them, choose File ▸ Update Dock Apps…"
        }
        alert.icon = tile
        let field = NSTextField(string: name)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        field.placeholderString = "Name"
        field.setAccessibilityLabel("Name")
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard await run(alert, in: window) == .alertFirstButtonReturn else { return nil }
        return WebAppRules.fileName(field.stringValue)
    }

    static func run(_ alert: NSAlert, in window: NSWindow?) async -> NSApplication.ModalResponse {
        guard let window else { return alert.runModal() }
        return await withCheckedContinuation { done in alert.beginSheetModal(for: window) { done.resume(returning: $0) } }
    }

    static func fail(_ message: String, title: String = "Couldn’t add this site to the Dock", in window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    private static func install(_ request: [String: String], icon: Data) async
        -> (path: String?, signature: String?, error: String?) {
        await askInstaller { installer, answer in installer.install(request, icon: icon) { answer(($0, $1, $2)) } }
    }

    /// Settings' Install button for the `vane` command and the agents' skill: the same service
    /// does it, as the sandbox keeps Vane itself out of those folders.
    static func agentTools(install: Set<ControlHooks.AgentTools.Agent>?) async -> (tools: ControlHooks.AgentTools?, error: String?) {
        // Run from where it was downloaded to, Vane is at a path that is gone tomorrow.
        guard !Bundle.main.bundlePath.contains("/AppTranslocation/") else { return (nil, "move Vane to the Applications folder and open it from there.") }
        let (line, _, error) = await askInstaller { installer, answer in
            installer.agentTools(install: install != nil, claudeCode: install?.contains(.claudeCode) == true,
                                 others: install?.contains(.others) == true) { answer(($0, nil, $1)) }
        }
        return (line.flatMap { ControlHooks.AgentTools($0) }, error)
    }

    private typealias Answer = (String?, String?, String?)
    private static func askInstaller(_ ask: @escaping @Sendable (VaneWebAppInstalling, @escaping @Sendable (Answer) -> Void) -> Void) async -> Answer {
        await Task.detached(priority: .userInitiated) { () -> Answer in
            let service = Bundle.main.bundleURL.appendingPathComponent("Contents/XPCServices/\(WebAppBundle.serviceName).xpc")
            guard let requirement = AppIconPersistence.signingRequirement(for: service) else {
                return (nil, nil, "The installer is missing from this copy of Vane.")
            }
            let connection = NSXPCConnection(serviceName: WebAppBundle.serviceName)
            connection.remoteObjectInterface = NSXPCInterface(with: VaneWebAppInstalling.self)
            connection.setCodeSigningRequirement(requirement)
            connection.resume()
            defer { connection.invalidate() }
            return await withCheckedContinuation { done in
                let once = Once(done)
                let proxy = connection.remoteObjectProxyWithErrorHandler { once.finish((nil, nil, $0.localizedDescription)) }
                guard let installer = proxy as? VaneWebAppInstalling else { once.finish((nil, nil, "No installer.")); return }
                ask(installer) { once.finish($0) }
            }
        }.value
    }

    /// XPC may call the error handler and the reply both; resume once.
    private final class Once: @unchecked Sendable {
        private var continuation: CheckedContinuation<(String?, String?, String?), Never>?
        private let lock = NSLock()
        init(_ c: CheckedContinuation<(String?, String?, String?), Never>) { continuation = c }
        func finish(_ value: (String?, String?, String?)) {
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
    var profileID: UUID

    static func read(_ web: WKWebView, pageURL: URL, fallbackTitle: String, profileID: UUID) async -> PageInfo {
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
                            iconCandidates: (found["icons"] as? [String] ?? []).compactMap(URL.init(string:)),
                            profileID: profileID)
        if let manifestString = found["manifest"] as? String, let manifestURL = URL(string: manifestString),
           !HTTPSOnly.reachesLocal(manifestURL, from: pageURL.host()),
           let manifest = await fetchJSON(manifestURL, profileID: profileID) {
            if let n = (manifest["short_name"] as? String) ?? (manifest["name"] as? String), !n.isEmpty { info.name = n }
            if let s = manifest["start_url"] as? String, let start = URL(string: s, relativeTo: manifestURL)?.absoluteURL,
               start.host == pageURL.host, ["http", "https"].contains(start.scheme ?? "") { info.start = start }
            info.scope = WebAppRules.scope(start: info.start, manifestScope: manifest["scope"] as? String, manifestURL: manifestURL)
            let icons = (manifest["icons"] as? [[String: Any]] ?? [])
                .filter { !(($0["purpose"] as? String) ?? "any").split(separator: " ").allSatisfy { $0 == "monochrome" } }
                .sorted { size($0) > size($1) }
                .compactMap { ($0["src"] as? String).flatMap { URL(string: $0, relativeTo: manifestURL)?.absoluteURL } }
            info.iconCandidates = icons + info.iconCandidates
        }
        info.iconCandidates.removeAll { HTTPSOnly.reachesLocal($0, from: pageURL.host()) }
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

    private static let sessions = ProfileSessions(delegate: FaviconRequestPolicy()) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return configuration
    }

    /// The sheet waits for these: a server that does not answer costs seconds, not a minute.
    private static func request(_ url: URL) -> URLRequest { URLRequest(url: url, timeoutInterval: 5) }

    private static func fetchJSON(_ url: URL, profileID: UUID) async -> [String: Any]? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let (data, _) = try? await sessions.session(for: profileID).data(for: Self.request(url)), data.count < 1_000_000 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The first candidate that loads as an image, biggest first.
    func icon() async -> NSImage? {
        for url in iconCandidates.prefix(6) where ["http", "https", "data"].contains(url.scheme?.lowercased() ?? "") {
            if let (data, _) = try? await Self.sessions.session(for: profileID).data(for: Self.request(url)), data.count < 5_000_000,
               let image = FaviconWork.appIcon(from: data), image.size.width >= 16 { return image }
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
            if let icon, icon.size.width >= 144 {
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
