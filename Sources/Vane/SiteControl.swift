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
    package struct Ext: Equatable, Sendable {
        package let name: String
        package let allowed: Bool
        /// What `browser.action.setBadgeText` put on the button for this tab, truncated to
        /// what a 16pt glyph holds. Nil is no badge.
        package var badge: String?
        /// `browser.action.disable()`. The button greys out; the access switch beside it
        /// does not, because "may this extension see this site" is still a live question.
        package var enabled = true
        /// Its action is also a glyph in the address pill.
        package var pinned = false
        /// It asked for access to this site (`permissions.addHostAccessRequest`); the switch grants it.
        package var requested = false
    }

    /// One app this site may open without being asked again — a remembered "Always Allow".
    package struct App: Equatable, Sendable {
        /// The url scheme the answer was given for: "zoommtg", "msteams", "mailto".
        package let scheme: String
        /// The handler's display name, or the scheme itself when nothing on this Mac claims
        /// it any more — the answer is still standing and still has to be removable.
        package let name: String
    }

    /// One kind of link this site opens in place of the Mac's app, or asks to.
    package struct LinkHandler: Equatable, Sendable {
        /// "mailto", "web+tea".
        package let scheme: String
        /// "Email Links".
        package let name: String
        /// Nil is asked for and not answered.
        package let allowed: Bool?
        package init(scheme: String, name: String, allowed: Bool?) { self.scheme = scheme; self.name = name; self.allowed = allowed }
    }

    /// Empty for anything with no site to control: nothing loaded, a file, about:blank.
    package var host = ""
    package var scheme: String?
    package var secureContent = true
    package var certificateTrusted = true
    package var navigationFailed = false
    /// nil is not "off": it means this site has never been answered, so it will be asked.
    package var camera: Bool?
    package var microphone: Bool?
    package var location: Bool?
    /// Ask here means blocked with a toast offering to open it, not a prompt.
    package var popups: Bool?
    package var notifications: Bool?
    package var notificationsOnce = false
    package var localFonts: Bool?
    package var localFontsOnce = false
    package var windowManagement: Bool?
    package var windowManagementOnce = false
    /// Every MIDI port, and the same with system exclusive messages. See WebMIDI.swift.
    package var midi: Bool?
    package var midiSysex: Bool?
    package var midiOnce = false
    package var midiSysexOnce = false
    package var locationOnce = false
    package var cameraOnce = false
    package var microphoneOnce = false
    package var pictureInPicture = false
    package var zoom = 1.0
    package var blocking = true
    /// Ads are allowed in this tab until it leaves the site. `blocking` is false meanwhile.
    package var adsAllowedOnce = false
    package var profileBlocking = true
    package var reader = false
    package var readerAvailable = false
    package var translated = false
    /// nil in a private window, which offers nothing and so has nothing to switch.
    package var offersTranslation: Bool?
    package var extensions: [Ext] = []
    /// The apps this site is allowed to open without asking. See ExternalApps.swift.
    package var apps: [App] = []
    /// The links this site opens, or asks to. See ProtocolHandlers.swift.
    package var linkHandlers: [LinkHandler] = []
    /// The serial ports this site may connect to, by the name the chooser showed. See WebSerial.swift.
    package var serialPorts: [String] = []
    /// The HID devices this site may connect to, by the name the chooser showed. See WebHID.swift.
    package var hidDevices: [String] = []
    /// The USB devices this site may connect to. See WebUSB.swift.
    package var usbDevices: [String] = []
    /// The Bluetooth devices this site may connect to. See WebBluetooth.swift.
    package var bluetoothDevices: [String] = []
    package var boosted = false
    package var developer = false
    package var actAsChrome = false
    /// Develop → User Agent is set to something other than the default, and wins here.
    package var userAgentOverridden = false
}

extension SiteControlModel {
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
            localFonts = SitePermissions.effective(scope: permissionScope, type: .localFonts, tabID: tab.id)
            localFontsOnce = SitePermissions.isAllowedOnce(scope: permissionScope, type: .localFonts, tabID: tab.id)
            windowManagement = SitePermissions.effective(scope: permissionScope, type: .windowManagement, tabID: tab.id)
            windowManagementOnce = SitePermissions.isAllowedOnce(scope: permissionScope, type: .windowManagement, tabID: tab.id)
            midi = SitePermissions.effective(scope: permissionScope, type: .midi, tabID: tab.id)
            midiOnce = SitePermissions.isAllowedOnce(scope: permissionScope, type: .midi, tabID: tab.id)
            midiSysex = SitePermissions.effective(scope: permissionScope, type: .midiSysex, tabID: tab.id)
            midiSysexOnce = SitePermissions.isAllowedOnce(scope: permissionScope, type: .midiSysex, tabID: tab.id)
        }
        pictureInPicture = tab.pictureInPicture
        zoom = tab.zoom
        profileBlocking = Blocker.enabled(for: tab.profileID)
        adsAllowedOnce = tab.adsAllowedOnceHost == h.lowercased()
        blocking = !adsAllowedOnce && Blocker.enabled(for: tab.profileID, url: url)
        reader = Reader.isOn(tab)
        readerAvailable = tab.readerAvailable
        translated = PageTranslation.isOn(tab)
        offersTranslation = tab.isPrivate ? nil
            : !PageTranslation.neverListed(h, in: PageTranslation.neverTranslated(profileID: tab.profileID))
        let host = tab.extensions
        let contexts = host.visible(in: tab)
        let pins: [String] = contexts.isEmpty ? [] : host.livePins
        extensions = contexts.map { context in
            let action = host.action(context, for: tab)
            return Ext(name: context.webExtension.displayName ?? "Extension",
                       allowed: context.hasAccess(to: url),
                       badge: action.flatMap { ExtensionPins.badge($0.badgeText) },
                       enabled: action?.isEnabled ?? true,
                       pinned: host.path(of: context).map { pins.contains($0) } ?? false,
                       requested: host.extras.requestsAccess(context, tab: tab))
        }
        // The name is looked up per scheme rather than stored: the answer is a (site,
        // scheme) pair, and which app answers to a scheme is macOS's to change.
        apps = ExternalApps.schemes(scope: SitePermissions.scope(for: tab)).map { scheme in
            let handler = URL(string: scheme + "://open").flatMap(ExternalApps.handler(for:))
            return App(scheme: scheme, name: ExternalApps.name(of: handler) ?? scheme)
        }
        linkHandlers = DevicesHooks.linkHandlers(tab)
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
        ) { [weak self] note in
            // Not for `vaneState`, which a tab opening, a folder folding or a Space switch
            // writes: it holds no site's settings.
            let state = UserDefaults.vaneState
            guard state === UserDefaults.vane || (note.object as AnyObject?) !== state else { return }
            Task { @MainActor in self?.coalescedBump() }
        }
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
        setAccess(!context.hasAccess(to: url), of: context, to: url)
    }
    package static func setAccess(_ allowed: Bool, of context: WKWebExtensionContext, to url: URL) {
        // Turned off on google.com, it is off on mail.google.com too, whatever is allowed there:
        // allowing it on either ends that.
        if allowed {
            for pattern in context.deniedPermissionMatchPatterns.keys where pattern.matches(url) {
                context.setPermissionStatus(.unknown, for: pattern)
            }
        }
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
                        do { try await ExtensionHooks.openOptions(host, context) }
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

    package static let removalText = "Its settings, approval and toolbar pin go with it. A folder or app it came from is kept. If you install it again, it starts from scratch."

    /// The same question the Extensions window asks before removing one.
    package static func confirmRemoval(name: String, remove: () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Remove “\(name)” from this profile?"
        alert.informativeText = removalText
        alert.addButton(withTitle: "Remove Extension").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        remove()
    }
}
