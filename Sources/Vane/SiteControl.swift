import AppKit
import SwiftUI
import WebKit

// MARK: - The model

/// Arc's Site Control Center: everything this browser can be told about *one site*, in one
/// popover hanging off the address pill's trailing controls button. Before it, the glyph opened the whole
/// Settings window and the per-site answers (camera, zoom, the inspector) were spread across
/// four menus and a preferences pane.
///
/// The model is the interesting half and it is pure. Turning "this page, this profile" into
/// "these rows, in this order, live or inert" is where a site panel goes quietly wrong — a
/// Reader row on a page with no article, a camera toggle reading "off" when the honest
/// answer is "nobody has been asked yet".
///
/// ponytail: a value built fresh on every render out of the statics that already own each
/// setting (`SitePermissions`, `Zoom`, `Blocker`, `Reader`, `ExtensionHost`), not a store of
/// its own. There is nothing here to persist that those files do not already persist better.
package struct SiteControlModel: Equatable, Sendable {
    /// One extension, as this site sees it.
    struct Ext: Equatable, Sendable {
        let name: String
        let allowed: Bool
        /// What `browser.action.setBadgeText` put on the button for this tab, truncated to
        /// what a 16pt glyph holds. Nil is no badge.
        var badge: String?
        /// `browser.action.disable()`. The button greys out; the access switch beside it
        /// does not, because "may this extension see this site" is still a live question.
        var enabled = true
        /// Its action is also a glyph in the address pill.
        var pinned = false
        /// It asked for access to this site (`permissions.addHostAccessRequest`); the switch grants it.
        var requested = false
    }

    /// One app this site may open without being asked again — a remembered "Always Allow".
    struct App: Equatable, Sendable {
        /// The url scheme the answer was given for: "zoommtg", "msteams", "mailto".
        let scheme: String
        /// The handler's display name, or the scheme itself when nothing on this Mac claims
        /// it any more — the answer is still standing and still has to be removable.
        let name: String
    }

    /// Empty for anything with no site to control: nothing loaded, a file, about:blank.
    var host = ""
    var scheme: String?
    var secureContent = true
    var certificateTrusted = true
    var navigationFailed = false
    /// nil is not "off": it means this site has never been answered, so it will be asked.
    var camera: Bool?
    var microphone: Bool?
    var location: Bool?
    /// Ask here means blocked with a toast offering to open it, not a prompt.
    var popups: Bool?
    var notifications: Bool?
    var notificationsOnce = false
    var locationOnce = false
    var cameraOnce = false
    var microphoneOnce = false
    var pictureInPicture = false
    var zoom = 1.0
    var blocking = true
    var profileBlocking = true
    var reader = false
    var readerAvailable = false
    var translated = false
    /// nil in a private window, which offers nothing and so has nothing to switch.
    var offersTranslation: Bool?
    var extensions: [Ext] = []
    /// The apps this site is allowed to open without asking. See ExternalApps.swift.
    var apps: [App] = []
    /// The serial ports this site may connect to, by the name the chooser showed. See WebSerial.swift.
    var serialPorts: [String] = []
    /// The HID devices this site may connect to, by the name the chooser showed. See WebHID.swift.
    var hidDevices: [String] = []
    /// The USB devices this site may connect to. See WebUSB.swift.
    var usbDevices: [String] = []
    /// The Bluetooth devices this site may connect to. See WebBluetooth.swift.
    var bluetoothDevices: [String] = []
    var boosted = false
    var developer = false
    var actAsChrome = false
    /// Develop → User Agent is set to something other than the default, and wins here.
    var userAgentOverridden = false
}

extension SiteControlModel {

    /// Which row, so the view can act on one without matching on its title.
    package enum RowID: Hashable, Sendable {
        case camera, microphone, location, popups, notifications, pictureInPicture, zoom, blocker, blockerSettings, reader, translate, translateOffers, actAsChrome, capture, boost, clearData, developer
        /// The index into `extensions`, which is also the index into the host's contexts.
        case ext(Int)
        /// The index into `apps`: one remembered "Always Allow" for another app.
        case app(Int)
        /// The index into `serialPorts`: one device picked in the serial port chooser.
        case serial(Int)
        /// The index into `hidDevices`: one device picked in the HID device chooser.
        case hid(Int)
        /// The index into `usbDevices`.
        case usb(Int)
        /// The index into `bluetoothDevices`.
        case bluetooth(Int)
    }

    /// What sits at the trailing edge of a row.
    package enum Control: Equatable, Sendable {
        case toggle(Bool)
        /// Allow / Block / Ask. A permission has three answers, and collapsing the third
        /// into "off" is the lie this case exists to avoid.
        case permission(Bool?)
        /// The zoom stepper's current label ("100%", "125%").
        case zoom(String)
        /// The row is the button: Clear Site Data.
        case action
    }

    package struct Row: Identifiable, Equatable, Sendable {
        package let id: RowID
        package let title: String
        package let glyph: String
        package let control: Control
        /// A second line under the title, for when a row does less than its name promises.
        package var note: String?
        /// Greyed and unclickable. `note` says why.
        package var inert = false
        /// A mark on the row's icon: an extension action's badge.
        package var badge: String?
        /// The icon is drawn dim and the row's tap does nothing, but the row is not inert —
        /// its switch still works. A disabled extension action, and only that.
        package var dim = false
    }

    /// No host is no site: a `file://` page, `about:blank`, or no tab at all. The popover
    /// says so rather than offering eleven controls that would each write nothing.
    package var siteless: Bool { host.isEmpty }

    /// The host as the pill shows it — Arc drops `www.`, and so must the title over a panel
    /// that claims to be about the same site.
    package var title: String {
        host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    package var insecure: Bool {
        PillState.insecure(scheme: scheme, onlySecureContent: secureContent,
                           trusted: certificateTrusted)
    }

    /// The pill's leading glyph, which is also the button that opens this popover. Always
    /// something: a button that comes and goes as pages load makes the pill jump, and the
    /// sidebar's chrome does not move.
    package var glyph: String {
        if siteless || navigationFailed { return "globe" }
        if insecure { return PillState.glyph(scheme: scheme) }
        // Only https has earned a closed lock. A host on some other scheme — a custom one,
        // a `vane:` page — is not encrypted and is not "not secure" either; it gets the
        // neutral globe rather than a padlock promising something nobody checked.
        return scheme?.lowercased() == "https" ? "lock" : "globe"
    }

    /// The header's second line. Says *which* kind of not-secure, because "you clicked
    /// through a certificate warning here" and "this page is plain http" are different
    /// problems with different fixes.
    package var connection: String {
        guard !siteless else { return "No page loaded" }
        if navigationFailed { return "This page did not load" }
        switch scheme?.lowercased() {
        case "https":
            if !certificateTrusted { return "Not secure — a certificate problem was accepted here" }
            if !secureContent { return "Not fully secure — part of this page loaded over http" }
            return "Connection is secure"
        case "http": return "Not secure — this page is not encrypted"
        default:     return "Not a web page"
        }
    }

    /// The tiny mark on the pill's glyph. Only a *grant* badges: a remembered "no" is not
    /// something the user has to be told about at a glance, and badging both would make the
    /// mark mean nothing. Nil is no badge.
    var badge: String? {
        switch (camera == true, microphone == true) {
        case (true, true):  "Camera and microphone allowed"
        case (true, false): "Camera allowed"
        case (false, true): "Microphone allowed"
        default:            nil
        }
    }

    /// The rows, in Arc's order: what the page may do, then how it is shown, then what can
    /// be taken away from it, and the developer switch last.
    package var rows: [Row] {
        guard !siteless else { return [] }
        var out: [Row] = [
            Row(id: .camera, title: "Camera", glyph: "camera", control: .permission(camera),
                note: cameraOnce ? "Allowed once, until this tab navigates or closes." : nil),
            Row(id: .microphone, title: "Microphone", glyph: "mic",
                control: .permission(microphone),
                note: microphoneOnce ? "Allowed once, until this tab navigates or closes." : nil),
            Row(id: .popups, title: "Pop-ups", glyph: "macwindow.on.rectangle",
                control: .permission(popups),
                note: "Pop-ups you click open either way. Ask blocks the rest and offers to open them."),
            Row(id: .notifications, title: "Notifications", glyph: "bell",
                control: .permission(notifications),
                note: notificationsOnce ? "Allowed once, until this tab navigates or closes." : nil),
            // ponytail: the switch is offered whatever the page holds, because whether
            // there is a detachable video is a question only the page can answer and only
            // asynchronously — `window.__vanePiP()` returns 'unsupported' and the switch
            // springs back. Upgrade path: publish that answer onto `Tab` from the same
            // script that already reports the mode, and this row gets `inert` like Reader's.
            Row(id: .pictureInPicture, title: "Picture in Picture", glyph: "pip",
                control: .toggle(pictureInPicture)),
            Row(id: .zoom, title: "Zoom", glyph: "textformat.size",
                control: .zoom(PillState.zoomLabel(zoom) ?? "100%")),
            Row(id: .blocker, title: "Block Ads", glyph: "shield",
                control: .toggle(blocking),
                note: profileBlocking ? "This exact host in this profile. Changing it reloads the page." : "Blocking is off for this profile. Enable it in Privacy settings.",
                inert: !profileBlocking),
            Row(id: .blockerSettings, title: "Filter Lists and Diagnostics", glyph: "list.bullet.rectangle",
                control: .action),
            Row(id: .reader, title: "Reader Mode", glyph: "doc.plaintext",
                control: .toggle(reader),
                note: reader || readerAvailable ? nil : "This page has no article to read.",
                inert: !(reader || readerAvailable)),
            Row(id: .translate, title: "Translate Page", glyph: "translate",
                control: .toggle(translated)),
        ]
        if let offersTranslation {
            out.append(Row(id: .translateOffers, title: "Offer to Translate", glyph: "character.bubble",
                           control: .toggle(offersTranslation),
                           note: offersTranslation ? nil : "Never translate this site is on."))
        }
        for (i, ext) in extensions.enumerated() {
            out.append(Row(id: .ext(i), title: ext.name,
                           // The fallback only: the view draws the action's own icon when
                           // WebKit can load one, which is nearly always.
                           glyph: "puzzlepiece.extension",
                           control: .toggle(ext.allowed),
                           note: ext.requested && !ext.allowed ? "Asks for access to this site."
                               : ext.enabled ? nil : "Not available on this page.",
                           badge: ext.badge, dim: !ext.enabled))
        }
        // What this site may open outside the browser. Only ever the answers that exist: a
        // site that has never been allowed an app has no row here, the same way a site with
        // no extensions has none for those.
        for (i, app) in apps.enumerated() {
            out.append(Row(id: .app(i), title: "Can Open " + app.name,
                           glyph: "arrow.up.forward.app",
                           control: .toggle(true),
                           note: "Always opens " + app.scheme + ": links from this site."))
        }
        for (i, port) in serialPorts.enumerated() {
            out.append(Row(id: .serial(i), title: "Serial Port: " + port, glyph: "cable.connector",
                           control: .toggle(true),
                           note: "This site can connect to this serial port. Turn off to forget it."))
        }
        for (i, device) in hidDevices.enumerated() {
            out.append(Row(id: .hid(i), title: "HID Device: " + device, glyph: "gamecontroller",
                           control: .toggle(true),
                           note: "This site can connect to this device. Turn off to forget it."))
        }
        for (i, device) in usbDevices.enumerated() {
            out.append(Row(id: .usb(i), title: "USB Device: " + device, glyph: "cable.connector.horizontal",
                           control: .toggle(true),
                           note: "This site can connect to this device. Turn off to forget it."))
        }
        for (i, device) in bluetoothDevices.enumerated() {
            out.append(Row(id: .bluetooth(i), title: "Bluetooth Device: " + device, glyph: "antenna.radiowaves.left.and.right",
                           control: .toggle(true),
                           note: "This site can connect to this device. Turn off to forget it."))
        }
        if scheme?.lowercased() == "http" || scheme?.lowercased() == "https" {
            out.append(Row(id: .boost, title: boosted ? "Edit Boost" : "Boost This Site", glyph: "paintbrush.pointed", control: .action))
            out.append(Row(id: .actAsChrome, title: "Act as Chrome", glyph: "theatermasks",
                           control: .toggle(actAsChrome && !userAgentOverridden),
                           note: userAgentOverridden ? "Develop → User Agent is set and applies to every site."
                            : "For sites that turn away other browsers. Streaming video may stop working with it on. Changing it reloads the page.",
                           inert: userAgentOverridden))
        }
        if SitePermissions.supportsLocation {
            out.insert(Row(id: .location, title: "Location", glyph: "location", control: .permission(location),
                           note: (locationOnce ? "Allowed once, until this tab navigates or closes. " : "")
                            + "Revoking location reloads this page. Existing access ends when reload completes."), at: 2)
        }
        out.append(Row(id: .capture, title: "Capture a Portion of This Page",
                       glyph: "camera.viewfinder", control: .action))
        out.append(Row(id: .clearData, title: "Clear Site Data…", glyph: "trash",
                       control: .action))
        out.append(Row(id: .developer, title: "Developer Mode", glyph: "hammer",
                       control: .toggle(developer),
                       note: "The dev bar and Web Inspector for this site. On by itself for localhost."))
        return out
    }

    /// Arc's Settings section: not every setting, only the ones this site has something to
    /// say about. Developer Mode always; a permission once it has an answer; zoom once it is
    /// off 100%; ad blocking once it is off here; an app once it may be opened. Everything
    /// else waits in Site Settings, one click further in.
    package struct Setting: Identifiable, Equatable, Sendable {
        package let id: RowID
        package let title: String
        package let value: String
        package let glyph: String
        /// Drawn on a light disc rather than a dark one: allowed, or on.
        package let on: Bool
    }

    package var settings: [Setting] {
        guard !siteless else { return [] }
        var out = [Setting(id: .developer, title: "Developer Mode", value: developer ? "On" : "Off",
                           glyph: "hammer.fill", on: developer)]
        let permissions: [(RowID, String, String, Bool?, Bool)] = [
            (.camera, "Camera", "camera.fill", camera, cameraOnce),
            (.microphone, "Microphone", "mic.fill", microphone, microphoneOnce),
            (.location, "Location", "location.fill", location, locationOnce),
            (.popups, "Pop-ups", "macwindow.on.rectangle", popups, false),
            (.notifications, "Notifications", "bell.fill", notifications, notificationsOnce),
        ]
        for (id, title, glyph, answer, once) in permissions {
            guard let answer else { continue }
            out.append(Setting(id: id, title: title,
                               value: answer ? (once ? "Allowed Once" : "Allowed") : "Blocked",
                               glyph: glyph, on: answer))
        }
        if pictureInPicture {
            out.append(Setting(id: .pictureInPicture, title: "Picture in Picture", value: "On", glyph: "pip.fill", on: true))
        }
        if let label = PillState.zoomLabel(zoom) {
            out.append(Setting(id: .zoom, title: "Zoom", value: label, glyph: "textformat.size", on: true))
        }
        if profileBlocking && !blocking {
            out.append(Setting(id: .blocker, title: "Block Ads", value: "Off", glyph: "shield.slash", on: false))
        }
        if actAsChrome && !userAgentOverridden {
            out.append(Setting(id: .actAsChrome, title: "Act as Chrome", value: "On", glyph: "theatermasks.fill", on: true))
        }
        if translated {
            out.append(Setting(id: .translate, title: "Translation", value: "On", glyph: "translate", on: true))
        }
        for (i, app) in apps.enumerated() {
            out.append(Setting(id: .app(i), title: "Open " + app.name, value: "Allowed",
                               glyph: "arrow.up.forward.app.fill", on: true))
        }
        for (i, port) in serialPorts.enumerated() {
            out.append(Setting(id: .serial(i), title: "Serial Port: " + port, value: "Allowed",
                               glyph: "cable.connector", on: true))
        }
        for (i, device) in hidDevices.enumerated() {
            out.append(Setting(id: .hid(i), title: "HID Device: " + device, value: "Allowed",
                               glyph: "gamecontroller.fill", on: true))
        }
        for (i, device) in usbDevices.enumerated() {
            out.append(Setting(id: .usb(i), title: "USB Device: " + device, value: "Allowed",
                               glyph: "cable.connector.horizontal", on: true))
        }
        for (i, device) in bluetoothDevices.enumerated() {
            out.append(Setting(id: .bluetooth(i), title: "Bluetooth Device: " + device, value: "Allowed",
                               glyph: "antenna.radiowaves.left.and.right", on: true))
        }
        return out
    }

    /// A `WKWebsiteDataRecord` is named for its registrable domain, so the record covering
    /// `news.example.com` is called `example.com`. Clearing one site's data has to match
    /// that — and must never be a bare suffix test, which would take `notexample.com` down
    /// with `example.com`.
    package nonisolated static func covers(record: String, host: String) -> Bool {
        let r = record.lowercased(), h = host.lowercased()
        guard !r.isEmpty, !h.isEmpty else { return false }
        return h == r || h.hasSuffix("." + r)
    }
}

// MARK: - Reading and writing the page's state

@MainActor extension SiteControlModel {
    /// Everything the popover shows, read out of the files that own it. Cheap enough to do
    /// on every render — six UserDefaults lookups and a walk of the loaded extensions —
    /// which is what keeps this a derived value rather than another thing to keep in sync.
    package init(_ tab: Tab?) {
        self.init()
        guard let tab, let url = tab.currentURL, let h = url.host(), !h.isEmpty else { return }
        host = h
        scheme = url.scheme
        secureContent = tab.secureContent
        certificateTrusted = tab.certificateTrusted
        navigationFailed = tab.displayingNavigationError
        if let permissionScope = SitePermissions.scope(for: tab) {
            camera = SitePermissions.effective(scope: permissionScope, type: .camera, tabID: tab.id)
            microphone = SitePermissions.effective(scope: permissionScope, type: .microphone, tabID: tab.id)
            cameraOnce = SitePermissions.isAllowedOnce(scope: permissionScope, type: .camera, tabID: tab.id)
            location = SitePermissions.effective(scope: permissionScope, type: .location, tabID: tab.id)
            locationOnce = SitePermissions.isAllowedOnce(scope: permissionScope, type: .location, tabID: tab.id)
            microphoneOnce = SitePermissions.isAllowedOnce(scope: permissionScope, type: .microphone, tabID: tab.id)
            popups = SitePermissions.effective(scope: permissionScope, type: .popups)
            notifications = SitePermissions.effective(scope: permissionScope, type: .notifications, tabID: tab.id)
            notificationsOnce = SitePermissions.isAllowedOnce(scope: permissionScope, type: .notifications, tabID: tab.id)
        }
        pictureInPicture = tab.pictureInPicture
        zoom = tab.zoom
        profileBlocking = Blocker.enabled(for: tab.profileID)
        blocking = Blocker.enabled(for: tab.profileID, url: url)
        reader = Reader.isOn(tab)
        readerAvailable = tab.readerAvailable
        translated = PageTranslation.isOn(tab)
        offersTranslation = tab.isPrivate ? nil
            : !PageTranslation.neverListed(h, in: PageTranslation.neverTranslated(profileID: tab.profileID))
        let host = tab.extensions
        extensions = host.visible(in: tab).map { context in
            let action = host.action(context, for: tab)
            return Ext(name: context.webExtension.displayName ?? "Extension",
                       allowed: context.hasAccess(to: url),
                       badge: action.flatMap { ExtensionPins.badge($0.badgeText) },
                       enabled: action?.isEnabled ?? true,
                       pinned: host.isPinned(context),
                       requested: host.extras.requestsAccess(context, tab: tab))
        }
        // The name is looked up per scheme rather than stored: the answer is a (site,
        // scheme) pair, and which app answers to a scheme is macOS's to change.
        apps = ExternalApps.schemes(scope: SitePermissions.scope(for: tab)).map { scheme in
            let handler = URL(string: scheme + "://open").flatMap(ExternalApps.handler(for:))
            return App(scheme: scheme, name: ExternalApps.name(of: handler) ?? scheme)
        }
        serialPorts = DevicesHooks.grantNames(.serial, SitePermissions.scope(for: tab))
        hidDevices = DevicesHooks.grantNames(.hid, SitePermissions.scope(for: tab))
        usbDevices = DevicesHooks.grantNames(.usb, SitePermissions.scope(for: tab))
        bluetoothDevices = DevicesHooks.grantNames(.bluetooth, SitePermissions.scope(for: tab))
        if let origin = SiteBoosts.origin(url) { boosted = SiteBoosts.value(origin: origin, tab: tab) != SiteBoost() }
        developer = tab.developer
        actAsChrome = ActAsChrome.isOn(url, profileID: tab.profileID, isPrivate: tab.isPrivate)
        userAgentOverridden = ActAsChrome.overridden
    }
}

/// What makes the pill and the popover redraw when a *setting* changes rather than the tab.
///
/// One bump off `UserDefaults.didChangeNotification` catches persistent settings. Private
/// media answers live in memory, so their modal prompt calls `bump()` explicitly. The
/// popover's own actions also bump directly so their feedback is immediate.
@MainActor package final class SiteChanges: ObservableObject {
    package static let shared = SiteChanges()
    @Published package private(set) var revision = 0
    private var bumping = false

    private init() {
        // `assumeIsolated` would trap if this ever arrived off the main queue; a hop costs
        // nothing here. Weak self rather than `SiteChanges.shared`, which is still being
        // assigned while this init runs.
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.coalescedBump() } }
    }

    /// Every defaults write in the app posts the notification, dozens of them in a Space
    /// switch: one bump for the lot, after them, rather than an update each.
    private func coalescedBump() {
        guard !bumping else { return }
        bumping = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            bumping = false
            revision &+= 1
        }
    }

    package func bump() { revision &+= 1 }
}

/// The side that writes. Split from the view so a row's action is one named call.
@MainActor package enum SiteControl {

    /// The host the popover is about, as the model keys everything on.
    package static func host(of tab: Tab) -> String { tab.currentURL?.host() ?? "" }

    /// The site each open popover was opened on. A menu held open across a navigation to
    /// another site must not write that site's settings: the user chose for the one drawn.
    package static var shown: [Tab.ID: SitePermissions.Scope] = [:]
    package static func stillShows(_ tab: Tab, url: URL? = nil) -> Bool {
        let now = SitePermissions.scope(for: tab)
        if let url, SitePermissions.Scope(url: url, profileID: tab.profileID,
                                          privateTabID: tab.isPrivate ? tab.id : nil) != now { return false }
        return shown[tab.id].map { $0 == now } ?? true
    }

    /// Per-site extension access, flipped from what this extension can see right now.
    /// WebKit turns the url into a match pattern for us, so "allow this extension here" is
    /// one call and does not need a pattern built by hand.
    ///
    /// Takes the context, not a row index: the row was drawn from a snapshot of
    /// `contexts(on:)` and an extension can finish loading between the draw and the click,
    /// which would slide every index along by one and flip the wrong extension.
    package static func toggleAccess(_ context: WKWebExtensionContext, on tab: Tab, shown: URL? = nil) {
        guard stillShows(tab, url: shown), let url = tab.currentURL else { return }
        let allowed = !context.hasAccess(to: url)
        context.setPermissionStatus(allowed ? .grantedExplicitly : .deniedExplicitly, for: url)
    }

    /// Inspect the exact tab's store before choosing which website data to clear.
    package static func clearSiteData(host: String, tab: Tab) {
        guard !host.isEmpty else { return }
        SettingsHooks.showWebsiteData(host, tab)
    }
}

/// Arc's right-click menu for an extension, in the popover and on the address bar alike.
/// `leave` runs before anything that opens a window — the popover passes its dismiss.
package struct ExtensionMenu: View {
    let host: ExtensionHost
    let context: WKWebExtensionContext
    let tab: Tab?
    var leave: () -> Void = {}

    /// The memberwise initializer, spelled out for the Site Controls popover (VaneSpaceTools).
    package init(host: ExtensionHost, context: WKWebExtensionContext, tab: Tab?, leave: @escaping () -> Void = {}) {
        self.host = host; self.context = context; self.tab = tab; self.leave = leave
    }

    package var body: some View {
        Text(name)
        Divider()
        if let access {
            let drawn = tab?.currentURL
            Toggle("Can Read and Change This Site", isOn: Binding(get: { access }, set: { _ in toggleAccess(drawn) }))
            Divider()
        }
        actions
    }

    /// The menu as VoiceOver actions: buttons only, since a Toggle or a Text in
    /// `accessibilityActions` is dropped rather than published.
    @ViewBuilder package var accessibility: some View {
        if let access {
            let drawn = tab?.currentURL
            Button(access ? "Deny Access to This Site" : "Allow Access to This Site") { toggleAccess(drawn) }
        }
        actions
    }

    @ViewBuilder private var actions: some View {
        if context.optionsPageURL != nil {
            Button("Options") {
                leave()
                let host = host, context = context
                Trace.note("options chosen")
                ExtensionMenu.afterMenu {
                    Task { @MainActor in
                        do { try await host.webExtensionController(host.controller, openOptionsPageFor: context) }
                        catch { NSLog("[vane] extension options did not open: %@", error.localizedDescription) }
                    }
                }
            }
        }
        let pinned = host.isPinned(context)
        let full = !pinned && !host.canPin
        Button(full ? "Address Bar Is Full — \(ExtensionPins.cap) Pinned"
                    : pinned ? "Unpin from Address Bar" : "Pin to Address Bar") {
            host.togglePin(context)
        }
        .disabled(full)
        if host.profileID != Profile.incognito.id {
            Button("Remove from Vane…") {
                leave()
                let host = host, context = context, name = name
                ExtensionMenu.afterMenu { ExtensionMenu.confirmRemoval(name: name) { if let path = host.path(of: context) { host.remove(path: path) } } }
            }
        }
        Divider()
        Button("Manage Extension…") {
            leave()
            let host = host, path = host.path(of: context), store = tab.flatMap(VanePages.store(of:))
            ExtensionMenu.afterMenu { ExtensionHooks.openManagement(host, path, store) }
        }
    }

    /// What an item opens waits for the menu to be gone. A `Task` is not enough: Dispatch's
    /// main queue also runs inside AppKit's menu tracking loop, where building a window and
    /// its web view held the menu on screen, highlighted, until that work was done. Default
    /// mode resumes only once tracking has ended.
    package static func afterMenu(_ work: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { work() } }
        // perform does not wake a sleeping run loop by itself.
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private var name: String { context.webExtension.displayName ?? "Extension" }

    /// Whether it may see this tab's site; nil when there is no site to ask about.
    private var access: Bool? {
        guard let url = tab?.currentURL, url.host() != nil else { return nil }
        return context.hasAccess(to: url)
    }

    private func toggleAccess(_ drawn: URL?) {
        guard let tab else { return }
        SiteControl.toggleAccess(context, on: tab, shown: drawn)
        SiteChanges.shared.bump()
    }

    /// The same question the Extensions window asks before removing one.
    package static func confirmRemoval(name: String, remove: () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Remove “\(name)” from this profile?"
        alert.informativeText = "This removes the installation, its approval, and toolbar pin. Your original source folder is kept. Reinstalling creates a new extension identity and cannot restore its old settings."
        alert.addButton(withTitle: "Remove Extension").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        remove()
    }
}
