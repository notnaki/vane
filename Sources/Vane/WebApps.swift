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
        /// The profile it was added from, as recorded at install.
        package let profile: String?
    }

    static var cache: [Installed]?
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

    /// The apps Vane installed, by bundle id: the scope, profile and name it asked for and the
    /// code signature the installer gave the app. Only these claim links, and only while the
    /// bundle still has that signature. Kept in Vane's own defaults and never backed up, since
    /// they describe the apps on this Mac.
    nonisolated package static let recordsKey = "WebAppsInstalled"
    private static var records: [String: [String: String]] {
        UserDefaults.vaneState.dictionary(forKey: recordsKey) as? [String: [String: String]] ?? [:]
    }

    /// Records the app just installed at `app`, with the signature the installer replied it
    /// gave the app. False if that is not an ad-hoc cdhash requirement, or if the bundle at
    /// `app` does not carry it under `id`. Records of apps no longer in ~/Applications (the
    /// copies this install replaced, or ones the user trashed) are dropped.
    package static func record(id: String, app: URL, signature: String, scope: URL, profile: UUID, name: String) -> Bool {
        let hash = signature.dropFirst("cdhash H\"".count).dropLast()
        guard id.hasPrefix(WebAppRules.bundlePrefix), !id.contains("\""),
              signature.hasPrefix("cdhash H\""), signature.hasSuffix("\""), !hash.isEmpty, hash.allSatisfy(\.isHexDigit)
        else { return false }
        let requirement = "identifier \"\(id)\" and \(signature)"
        guard verified(app, requirement: requirement) else { return false }
        var all = records
        all[id] = ["scope": scope.absoluteString, "profile": profile.uuidString, "name": name, "requirement": requirement]
        if let apps = try? FileManager.default.contentsOfDirectory(at: applicationsFolder, includingPropertiesForKeys: nil) {
            let present = Set(apps.compactMap { bundleID(of: $0) })
            all = all.filter { present.contains($0.key) }
        }
        UserDefaults.vaneState.set(all, forKey: recordsKey)
        reindex()
        return true
    }

    /// The ids recorded for this site and profile: the copies a new install of it replaces.
    package static func recordedIDs(scope: URL, profile: UUID) -> [String] {
        records.filter { $0.value["scope"] == scope.absoluteString && $0.value["profile"] == profile.uuidString }
            .map(\.key).sorted()
    }

    /// The bundle at `app` is the one recorded under `id`, signature and all.
    package static func isRecorded(_ id: String, at app: URL) -> Bool {
        guard let requirement = records[id]?["requirement"] else { return false }
        return verified(app, requirement: requirement)
    }

    private static func bundleID(of app: URL) -> String? {
        guard app.pathExtension == "app" else { return nil }
        return NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleIdentifier"] as? String
    }

    /// Bundles found under a recorded bundle id, with the recorded scope and name (never the
    /// bundle's own plist). Found by id rather than by path so a rename in Finder still
    /// routes; `open` checks the signature before it uses one.
    static func scan() -> [Installed] {
        let known = records
        guard !known.isEmpty else { return [] }
        let apps = (try? FileManager.default.contentsOfDirectory(at: applicationsFolder, includingPropertiesForKeys: nil)) ?? []
        return apps.compactMap { app in
            guard let id = bundleID(of: app), let record = known[id],
                  let scope = record["scope"].flatMap(URL.init(string:))
            else { return nil }
            return Installed(scope: scope, id: id, url: app,
                             name: record["name"] ?? app.deletingPathExtension().lastPathComponent,
                             profile: record["profile"])
        }
    }

    /// The bundle still carries the signature recorded at install, whatever Finder put on it since.
    static func verified(_ app: URL, requirement: String) -> Bool {
        AppIconPersistence.verified(app, requirement: requirement, strict: false)
    }

    package static func reindex() { cache = nil }

    /// `profile`: the tab's, whose links only go to an app made from it. While an
    /// extension's proxy is on, its profile's links stay in Vane.
    package static func app(for url: URL, profile: UUID? = nil) -> Installed? {
        let all = installed.filter { app in
            app.profile.flatMap(UUID.init(uuidString:)).map { ProfileProxies.proxies(for: $0).isEmpty } ?? true
        }
        guard !all.isEmpty else { return nil }
        guard let id = WebAppRules.route(url, apps: all.map { ($0.scope, $0.id, $0.profile) }, profile: profile?.uuidString)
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
        // Checked here, right before the hand-over, rather than at scan: one bundle's hash
        // per routed link.
        func find() -> Installed? {
            guard let id = app(for: url, profile: profile)?.id else { return nil }
            return installed.first { $0.id == id && isRecorded(id, at: $0.url) }
        }
        var target = find()
        if target == nil, app(for: url, profile: profile) != nil {
            reindex()   // renamed in Finder since the last scan
            target = find()
        }
        guard let app = target else { return false }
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
