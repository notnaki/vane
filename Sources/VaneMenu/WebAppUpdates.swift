import AppKit
import VaneCore
import vane

/// File ▸ Update Dock Apps…: an app made with Add to Dock keeps the host it was built with,
/// because its data belongs to that exact build. Updating one makes it again, as adding its
/// site again would, so it is offered and never done on its own.
@MainActor extension AddToDock {
    struct OldApp: Equatable {
        let id: String, url: URL, start: URL, scope: URL, profile: UUID
        /// What it is called now, which may be the user's own name for it.
        var name: String { url.deletingPathExtension().lastPathComponent }
    }

    /// The host this copy of Vane makes apps with. 0 when it has none (a `swift run` build).
    private static let shippedHost = number(plist(WebAppBundle.template(in: Bundle.main.bundleURL))["CFBundleVersion"])

    static func oldApps() -> [OldApp] {
        oldApps(before: shippedHost, installed: WebApps.installed, in: WebApps.applicationsFolder,
                profiles: ProfileManager.shared.profiles.map(\.id))
    }

    /// The apps made with a host before `host`. One whose profile is gone has no login to
    /// start with, and is left as it is.
    static func oldApps(before host: Int, installed: [WebApps.Installed], in folder: URL, profiles: [UUID]) -> [OldApp] {
        guard host > 0 else { return [] }
        func app(_ id: String, _ url: URL, _ plist: [String: Any], scope: URL, profile: UUID) -> OldApp {
            let start = (plist[WebAppRules.startKey] as? String).flatMap(URL.init(string:))
            return OldApp(id: id, url: url, start: start.flatMap { WebAppRules.inScope($0, scope: scope) ? $0 : nil } ?? scope,
                          scope: scope, profile: profile)
        }
        let recorded = installed.compactMap { made -> OldApp? in
            let info = plist(made.url)
            guard let version = info[WebAppRules.versionKey], number(version) < host,
                  let profile = profiles.first(where: { $0.uuidString == made.profile }) else { return nil }
            return app(made.id, made.url, info, scope: made.scope, profile: profile)
        }
        // From before Vane recorded them: the id says which profile, given the scope.
        let unrecorded = WebAppBundle.outdated(in: folder).compactMap { made -> OldApp? in
            let info = plist(made.url)
            guard let scope = (info[WebAppRules.scopeKey] as? String).flatMap(URL.init(string:)),
                  let profile = profiles.first(where: { WebAppRules.legacyBundleID(scope: scope, profile: $0.uuidString) == made.id })
            else { return nil }
            return app(made.id, made.url, info, scope: scope, profile: profile)
        }
        // One row for a copy made in Finder too: the installer replaces every app with the id.
        var seen = Set<String>()
        return (recorded + unrecorded).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .filter { seen.insert($0.id).inserted }
    }

    private static func plist(_ app: URL) -> [String: Any] {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
    }
    private static func number(_ version: Any?) -> Int { (version as? String).flatMap { Int($0) } ?? 0 }

    private static var updating = false

    static func updateApps() {
        guard !updating else { return }
        updating = true
        let window = NSApp.keyWindow
        Task { @MainActor in
            defer { updating = false }
            let chosen = await choose(oldApps(), in: window)
            var replaced: [String] = [], failed: [String] = []
            for app in chosen {
                if let error = await update(app) { failed.append("\(app.name): \(error)") } else { replaced.append(app.id) }
            }
            if !failed.isEmpty { fail(failed.joined(separator: "\n"), title: "Couldn’t update every app", in: window) }
            if !replaced.isEmpty { explainLeftovers(of: replaced, in: window) }
        }
    }

    private static func update(_ app: OldApp) async -> String? {
        // A recorded app's icon and start page are only its own while its signature holds.
        guard WebAppBundle.isWebAppID(app.id, hexDigits: 12) || WebApps.isRecorded(app.id, at: app.url) else {
            return "It changed since Vane made it. Add its site again instead."
        }
        guard let icon = NSImage(contentsOf: app.url.appendingPathComponent("Contents/Resources/AppIcon.icns")) else {
            return "Its icon could not be read."
        }
        return await make(WebAppRules.fileName(app.name), start: app.start, scope: app.scope, profile: app.profile,
                          replaces: [app.id], icon: icon)
    }

    private static func choose(_ apps: [OldApp], in window: NSWindow?) async -> [OldApp] {
        guard !apps.isEmpty else { return [] }
        let (alert, boxes) = chooser(apps)
        guard await run(alert, in: window) == .alertFirstButtonReturn else { return [] }
        return zip(apps, boxes).filter { $1.state == .on }.map(\.0)
    }

    static func chooser(_ apps: [OldApp]) -> (alert: NSAlert, boxes: [NSButton]) {
        let alert = NSAlert()
        alert.messageText = "Update Dock Apps"
        alert.informativeText = """
            These were made by an earlier version of Vane. Updating replaces an app with a new copy, which opens signed in \
            as you are in Vane.

            Anything else the app saved isn’t carried over, such as site settings, drafts, and camera or microphone answers. \
            A site that keeps its sign-in elsewhere than in cookies, such as WhatsApp Web, asks you to sign in again.
            """
        let profiles = ProfileManager.shared.profiles
        let boxes = apps.map { app in
            var from = WebAppRules.hostLabel(app.scope)
            if profiles.count > 1, let profile = profiles.first(where: { $0.id == app.profile }) { from += ", " + profile.name }
            let box = NSButton(checkboxWithTitle: "\(app.name) (\(from))", target: nil, action: nil)
            box.state = .on
            box.lineBreakMode = .byTruncatingTail
            box.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
            return box
        }
        let list = NSStackView(views: boxes)
        list.orientation = .vertical
        list.alignment = .leading
        list.frame = NSRect(x: 0, y: 0, width: 320, height: list.fittingSize.height)
        alert.accessoryView = list
        alert.addButton(withTitle: "Update")
        alert.addButton(withTitle: "Cancel")
        return (alert, boxes)
    }

    /// Says once per host that there is something to update, a while after launch.
    package static func mentionUpdates() async {
        let key = "webAppHostMentioned", defaults = UserDefaults.vaneState
        guard defaults.integer(forKey: key) < shippedHost else { return }
        try? await Task.sleep(for: .seconds(20))
        let count = oldApps().count
        // With another toast up it is said at the next launch instead.
        guard count == 0 || Toasts.show(count == 1 ? "A Dock app can be updated" : "\(count) Dock apps can be updated",
                    icon: .symbol("dock.rectangle"), action: ("Update…", { updateApps() }), replacingCurrent: false) else { return }
        defaults.set(shippedHost, forKey: key)
    }
}
