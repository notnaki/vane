import AppKit
import SwiftUI
import WebKit

/// External application launches are granted to an exact web origin in one profile.
/// The requesting frame supplies the origin; a child never borrows its parent's grant.
/// Private grants live only in memory for the lifetime of their tab.
@MainActor package enum ExternalApps {

    // MARK: - What counts as leaving

    /// The schemes WebKit loads itself. Everything else with a scheme at all belongs to
    /// some other app — which is the point: a browser cannot keep a list of the world's
    /// url schemes, and does not need one. `about:` and `data:` are in here because
    /// `about:blank` is how every popup starts and a `data:` url is a page, not an app;
    /// prompting for either would put a card up on ordinary browsing.
    ///
    /// `mailto:` and `tel:` are deliberately *not* here. They are exactly as much "leaving
    /// for another app" as `zoommtg:` is — Mail and FaceTime open, the page goes away — and
    /// Arc prompts for them too.
    /// `webkit-extension:` and `safari-web-extension:` are in here for the same reason
    /// `about:` is: they are WebKit's own, not another app's. An installed extension's
    /// pages, its redirects and the links out of its popup all carry one, and cancelling
    /// those put "No app can open webkit-extension links" over the page an extension was
    /// trying to show.
    package nonisolated static let webSchemes: Set<String> = [
        "http", "https", "file", "about", "data", "blob", "javascript", "ws", "wss",
        "webkit-extension", "safari-web-extension",
    ]

    /// Vane's own. A `vane:` url is never another app's and never WebKit's: the only one
    /// that exists is the GitHub sign-in's redirect, which `decidePolicyFor` cancels and
    /// hands to `LiveFolders` before either of them is asked — see `GitHubOAuth.redirect`.
    ///
    /// Deliberately *not* in `webSchemes`, which is the list of schemes WebKit has a loader
    /// for: allowing one would fail the navigation with "unsupported URL" and render
    /// nothing. And deliberately not declared in the bundle's Info.plist either, so it stays
    /// a url this browser recognises inside its own page rather than a system-wide handler
    /// any process could aim a url at. `URLHandling.normalize` refuses it for that reason.
    package nonisolated static let ownScheme = "vane"

    /// Whether a url is one Vane answers itself. `decidePolicyFor` cancels every one of
    /// these, ours or not: a page that redirects to `vane://anything` gets nothing at all.
    package nonisolated static func isOwn(_ scheme: String?) -> Bool {
        scheme?.lowercased() == ownScheme
    }

    /// Whether a url is one for another app. A url with no scheme is not: WebKit resolves
    /// it against the page and it never reaches here as a bare string anyway. Neither is one
    /// of ours — nothing is handed to macOS for a scheme this app answers itself, and that
    /// includes the https-only interstitial's "continue" link, which `HTTPSOnly.decide` reads.
    package nonisolated static func isExternal(_ scheme: String?) -> Bool {
        guard let scheme = scheme?.lowercased(), !scheme.isEmpty else { return false }
        return !isOwn(scheme) && !webSchemes.contains(scheme) && scheme != HTTPSOnly.insecureScheme
    }

    /// What to do about one. Pure, so the table is proved without a window server, a
    /// LaunchServices lookup or a page.
    package enum Decision: Equatable, Sendable {
        /// Put the card up.
        case ask
        /// This site said "always" for this scheme: hand it over without asking.
        case open
        /// Nothing to hand over — WebKit's own scheme, or no scheme at all. Not a card, and
        /// not an `NSWorkspace.open` either: `javascript:` and `data:` handed to the system
        /// are exactly the two things a browser must never pass on.
        case refuse
    }

    /// The whole decision. `remembered` is the stored answer for the pair, which the caller
    /// has already looked up — so this function reads no defaults and can be checked.
    ///
    /// A page with no host (a `file://` page, an opaque origin) can still ask, because the
    /// link is still real; it simply cannot be *remembered*, since there is nothing to
    /// remember it against. That is why the emptiness is tested here rather than left to
    /// the key, which would otherwise happily store an answer under "".
    package nonisolated static func decision(remembered: Bool, host: String, scheme: String) -> Decision {
        guard isExternal(scheme) else { return .refuse }
        return remembered && !host.isEmpty ? .open : .ask
    }

    // MARK: - What is remembered

    package typealias Scope = SitePermissions.Scope
    package static var defaults: UserDefaults = .vane
    private static let prefix = "externalApp.v2."
    private static var privateAnswers: [UUID: [String: [String]]] = [:]

    private static func key(scope: Scope) -> String {
        prefix + scope.profileID.uuidString.lowercased() + "."
            + Data(scope.origin.utf8).base64EncodedString()
    }

    package static func remembered(scope: Scope?, scheme: String) -> Bool {
        schemes(scope: scope).contains(scheme.lowercased())
    }

    package static func schemes(scope: Scope?) -> [String] {
        guard let scope else { return [] }
        if let tab = scope.privateTabID { return privateAnswers[tab]?[key(scope: scope)] ?? [] }
        // Host-only legacy grants cannot establish scheme, port, or profile consent.
        return defaults.stringArray(forKey: key(scope: scope)) ?? []
    }

    package static func allow(scope: Scope?, scheme: String) {
        guard let scope, isExternal(scheme) else { return }
        let all = Array(Set(schemes(scope: scope) + [scheme.lowercased()])).sorted()
        save(all, scope: scope)
    }

    package static func forget(scope: Scope?, scheme: String) {
        guard let scope else { return }
        save(schemes(scope: scope).filter { $0 != scheme.lowercased() }, scope: scope)
    }

    private static func save(_ schemes: [String], scope: Scope) {
        let key = key(scope: scope)
        if let tab = scope.privateTabID {
            privateAnswers[tab, default: [:]][key] = schemes.isEmpty ? nil : schemes
        } else if schemes.isEmpty { defaults.removeObject(forKey: key) }
        else { defaults.set(schemes, forKey: key) }
    }

    static func forgetPrivate(tabID: UUID) { privateAnswers.removeValue(forKey: tabID) }

    /// Each tab's page that has used its one unclicked launch.
    // ponytail: one entry per tab that ever auto-launched, never pruned; a few bytes each.
    private static var unclicked: [UUID: UUID] = [:]
    /// An always-allowed site gets one launch without a click per page (a meeting page that
    /// opens its app on load), then needs a click each time, as Chrome does. Otherwise a
    /// timer could keep pulling the app to the front.
    static func takesLaunch(tab: UUID, document: UUID, userInitiated: Bool) -> Bool {
        if userInitiated { return true }
        guard unclicked[tab] != document else { return false }
        unclicked[tab] = document
        return true
    }

    package static func forgetAll(profileID: UUID? = nil) {
        let match = profileID.map { prefix + $0.uuidString.lowercased() + "." } ?? "externalApp."
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(match) {
            defaults.removeObject(forKey: key)
        }
        if profileID == nil { privateAnswers.removeAll() }
    }

    // MARK: - A site in place of the app

    /// Where a link opens when the user let a site have its scheme (`registerProtocolHandler`:
    /// Gmail for `mailto:`); nil leaves it to macOS. A private tab uses no site.
    static func siteHandler(for url: URL, tab: Tab) -> URL? {
        guard isExternal(url.scheme), !tab.isPrivate else { return nil }
        return DevicesHooks.linkAddress(url, tab.profileID)
    }

    /// The input behind the last link each tab sent to a site: one click opens one tab.
    // ponytail: one entry per tab that ever did, never pruned, like `unclicked`.
    private static var siteClicks: [UUID: ContinuousClock.Instant] = [:]

    // MARK: - The card

    /// One question on screen. `Equatable` and `Identifiable` so it can drive a sheet.
    package struct Prompt: Identifiable, Equatable, Sendable {
        let url: URL
        package let scope: Scope?
        let tabID: UUID
        let documentID: UUID
        package let id = UUID().uuidString
        var host: String { scope?.host ?? "" }
        package var originLabel: String { scope?.origin ?? asker ?? "" }
        package let scheme: String
        /// Where the handler lives, so the card can draw its icon. Nil when nothing on this
        /// Mac claims the scheme, which is a different card with one button.
        package let app: URL?
        /// Its display name — "Zoom", not "zoom.us.app".
        package let name: String?
        package var embeddedOn: String? = nil
        /// Who asked when no page origin did: Ask on Page, for a link in an answer.
        var asker: String? = nil
        /// When the card was raised; an Allow sooner than `armDelay` after it is ignored.
        var raisedAt = ContinuousClock.now
    }

    /// A page can raise the card under a double-click it asked for, so an Allow that
    /// lands sooner than the permission bubble's arm delay is dropped. Cancel never waits.
    nonisolated static func accepts(_ answer: Answer, raisedAt: ContinuousClock.Instant,
                                    now: ContinuousClock.Instant = .now) -> Bool {
        answer == .cancel || now - raisedAt >= SitePermissionPrompt.armDelay
    }

    /// What the buttons say, in the order they are read.
    package enum Answer: Equatable, Sendable { case cancel, once, always }

    /// An app name worth printing, or nil. One place, so the heading and the line under it
    /// cannot disagree about whether there is an app.
    nonisolated static func named(_ app: String?) -> String? {
        let name = (app ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// The card's heading. A missing app is not a failure to report as an error — the link
    /// is fine, this Mac simply has nothing installed that answers to it — so it is the
    /// same card saying so, with nothing to allow. Pure.
    package nonisolated static func title(app: String?, scheme: String) -> String {
        guard let name = named(app) else { return "No app can open \(scheme.lowercased()) links" }
        return "Open \u{201C}\(name)\u{201D}?"
    }

    /// The line under it: who is asking. With no app to open there is nothing to want, so
    /// the sentence says what happened instead of promising something that cannot follow.
    /// Pure.
    package nonisolated static func body(host: String, app: String?, embeddedOn: String? = nil) -> String {
        let who: String
        if let embeddedOn {
            who = "An embedded page on “\(embeddedOn)”" + (host.isEmpty ? "" : " (from “\(host)”)")
        } else {
            who = host.isEmpty ? "A page with an opaque origin" : "\u{201C}\(host)\u{201D}"
        }
        return named(app) == nil
            ? "\(who) linked to an app that isn\u{2019}t installed."
            : "\(who) wants to open this application."
    }

    /// The app macOS would hand this url to. Nil when nothing claims the scheme.
    static func handler(for url: URL) -> URL? {
        NSWorkspace.shared.urlForApplication(toOpen: url)
    }

    /// What to call it. The bundle's display name first, because that is the name on the
    /// Dock icon; `displayName(atPath:)` second, which is what Finder shows and already
    /// drops the `.app` when the user has extensions hidden — so the suffix is trimmed by
    /// hand for the users who do not.
    static func name(of app: URL?) -> String? {
        guard let app else { return nil }
        if let info = Bundle(url: app)?.infoDictionary,
           let display = (info["CFBundleDisplayName"] ?? info["CFBundleName"]) as? String,
           !display.isEmpty {
            return display
        }
        let shown = FileManager.default.displayName(atPath: app.path)
        return shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown
    }

    /// Only WebKit's security origin is authority. Frame request URLs can retain
    /// about:blank or name an opaque/sandboxed document's untrusted source URL.
    #if DEBUG
    /// Every offered request, so tests can prove a refused request was actually decided.
    static var offersForTesting: [(url: String, userInitiated: Bool)] = []
    #endif

    /// `activated`: WebKit's own user-activation answer when it can be read. A script's
    /// `a.click()` is `.linkActivated` too, so only this tells a real click for the
    /// unprompted launch limit.
    static func offer(_ url: URL, from frame: WKFrameInfo, tab: Tab, userInitiated: Bool, activated: Bool? = nil) {
        #if DEBUG
        offersForTesting.append((url.absoluteString, userInitiated))
        #endif
        guard let web = tab.existingWeb, frame.webView === web, !tab.suspended else { return }
        if AgentControlActivity.shared.drives(tab.id) {
            AgentControlActivity.shared.note(tab.id, "that is a \(url.scheme ?? "") link, for another app; if Vane asks whether to open it, only the person can answer")
        }
        // A website's sized popup belongs to no store; its card is a sheet on its own window.
        let holders = TabStore.all.filter { $0.active === tab && $0.profileVisible }
        let store = holders.first { $0.ownsPage(tab) } ?? holders.first   // the window with the live page
        let popup = store == nil ? WebsitePopupWindow.live.first { $0.tab === tab }?.window : nil
        guard store.map({ $0.externalApp == nil }) ?? (popup.map { $0.attachedSheet == nil } ?? false) else { return }
        let origin = frame.securityOrigin
        let scope = Scope(scheme: origin.protocol, host: origin.host, port: origin.port,
                          profileID: tab.profileID, privateTabID: tab.isPrivate ? tab.id : nil)
        let scheme = url.scheme?.lowercased() ?? ""
        // A site you gave these links to comes before the Mac's app. It opens a tab, so it takes a click.
        if let site = siteHandler(for: url, tab: tab) {
            // Once a click, and a press and its click are two stamps. No stamp, or one the page
            // spent on something else, opens none, except from a frame that runs no scripts, which
            // leaves none: there WebKit's word counts, once for each input the app saw. Only the
            // page itself may answer a click late; a frame in it may be anyone's.
            let main = frame.isMainFrame
            let stamped = tab.userInputAt.map { at in siteClicks[tab.id].map { $0.advanced(by: .seconds(1)) <= at } ?? true } ?? false
            let counted = !main && activated == true
                && Popup.firstForInput(true, input: AutoDownloads.lastInput, last: &tab.popupInput)
            if stamped && ((activated ?? userInitiated) || main && tab.hasRecentUserInput) || counted {
                siteClicks[tab.id] = tab.userInputAt
                tab.popupInput = AutoDownloads.lastInput    // nor one more from a frame in it
                tab.onOpenBeside?(site, true)
            }
            return
        }
        switch decision(remembered: remembered(scope: scope, scheme: scheme),
                        host: scope?.host ?? "", scheme: scheme) {
        case .refuse: return
        case .open:
            guard takesLaunch(tab: tab.id, document: tab.readingDocumentGeneration, userInitiated: activated ?? userInitiated) else { return }
            NSWorkspace.shared.open(url)
        case .ask:
            guard userInitiated, !hushed(tab.id, scheme: scheme, input: AutoDownloads.lastInput) else { return }
            let app = handler(for: url)
            let topOrigin = Scope(url: web.backForwardList.currentItem?.url ?? web.url,
                                  profileID: tab.profileID)?.origin ?? "an unknown origin"
            let prompt = Prompt(url: url, scope: scope, tabID: tab.id,
                                documentID: tab.readingDocumentGeneration,
                                scheme: scheme, app: app, name: name(of: app),
                                embeddedOn: frame.isMainFrame ? nil : topOrigin)
            if let store { store.externalApp = prompt } else if let popup { ask(prompt, on: popup, tab: tab) }
        }
    }

    /// A link in an Ask on Page answer goes where the same link clicked on a page would: a web
    /// link opens in a tab beside the page, another app's link puts the card up, and any other
    /// scheme goes nowhere. Nothing is remembered: there is no origin to hold an Always against.
    package static func openFromAnswer(_ url: URL, tab: Tab, in store: TabStore) {
        let url = siteHandler(for: url, tab: tab) ?? url
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" {
            if store.isLittle { LittleArc.open(url, isPrivate: store.isPrivate, profileID: store.profileID) }
            else { store.openBeside(url, focus: true) }
            return
        }
        guard isExternal(scheme), tab.existingWeb != nil, !tab.suspended,
              store.active === tab, store.externalApp == nil else { return }
        let app = handler(for: url)
        store.externalApp = Prompt(url: url, scope: nil, tabID: tab.id,
                                   documentID: tab.readingDocumentGeneration,
                                   scheme: scheme, app: app, name: name(of: app),
                                   asker: "Ask on Page")
    }

    /// A Cancel holds for that scheme in that tab until your next click or key press: a
    /// script's `a.click()` counts as a link activation, and on a timer it would bring the
    /// card straight back.
    private static var cancelled: [Tab.ID: (scheme: String, input: TimeInterval)] = [:]
    static func hushed(_ tab: Tab.ID, scheme: String, input: TimeInterval) -> Bool {
        guard let last = cancelled[tab] else { return false }
        if last.input != input { cancelled[tab] = nil; return false }
        return last.scheme == scheme
    }
    #if DEBUG
    static func cancelForTesting(_ tab: Tab.ID, scheme: String, input: TimeInterval) { cancelled[tab] = (scheme, input) }
    #endif

    static func answer(_ prompt: Prompt, _ answer: Answer, in store: TabStore) {
        // An old SwiftUI button action must not approve a new document or prompt.
        guard store.externalApp?.id == prompt.id, accepts(answer, raisedAt: SitePermissionPrompt.waits(from: prompt.raisedAt)) else { return }
        store.externalApp = nil
        guard let tab = store.active else { return }
        finish(prompt, answer, tab: tab)
    }

    /// The card on a website popup, told apart from any other sheet there.
    private final class PopupCard: NSWindow {}

    private static func ask(_ prompt: Prompt, on window: NSWindow, tab: Tab) {
        let sheet = PopupCard(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        sheet.contentViewController = NSHostingController(rootView: LinksHooks.externalAppCard(prompt) {
            [weak window, weak sheet, weak tab] answer in
            guard let window, let sheet, let tab, window.attachedSheet === sheet,
                  accepts(answer, raisedAt: SitePermissionPrompt.waits(from: prompt.raisedAt)) else { return }
            window.endSheet(sheet)
            finish(prompt, answer, tab: tab)
        })
        window.beginSheet(sheet)
    }

    private static func finish(_ prompt: Prompt, _ answer: Answer, tab: Tab) {
        guard tab.id == prompt.tabID, tab.existingWeb != nil, !tab.suspended,
              tab.readingDocumentGeneration == prompt.documentID else { return }
        switch answer {
        case .cancel:
            cancelled[tab.id] = (prompt.scheme, AutoDownloads.lastInput)
            axAnnounce("Didn’t open the link.")
        case .always:
            allow(scope: prompt.scope, scheme: prompt.scheme)
            SiteChanges.shared.bump()
            open(prompt)
        case .once: open(prompt)
        }
    }

    private static func open(_ prompt: Prompt) {
        guard prompt.app != nil else { return }
        NSWorkspace.shared.open(prompt.url)
        axAnnounce("Opened the link in \(prompt.name ?? "another app").")
    }

    /// An address for another app, typed in the bar: no page asked, so there is nobody to ask
    /// about. A tab can only cancel it. False for one that a tab does open: any page, and the
    /// site that was given these links.
    static func openTyped(_ url: URL, profileID: UUID, isPrivate: Bool) -> Bool {
        guard isExternal(url.scheme), isPrivate || DevicesHooks.linkAddress(url, profileID) == nil else { return false }
        if let app = handler(for: url) {
            NSWorkspace.shared.open(url)
            axAnnounce("Opened the link in \(name(of: app) ?? "another app").")
        } else {
            Toasts.show(title(app: nil, scheme: url.scheme ?? ""), kind: .error)
        }
        return true
    }

    static func dismiss(for tab: Tab) {
        for store in TabStore.all where store.externalApp?.tabID == tab.id {
            store.externalApp = nil
        }
        if let popup = WebsitePopupWindow.live.first(where: { $0.tab === tab })?.window,
           let card = popup.attachedSheet as? PopupCard { popup.endSheet(card) }
    }
}

// MARK: - The card

extension View {
    /// The card, on this window. Applied by all three kinds of window that hold a page — a
    /// browser window, a Little Vane and a Peek — so a link out of any of them asks the
    /// same question in the same place.
    func externalAppPrompt(_ store: TabStore) -> some View {
        modifier(ExternalAppPrompt(store: store))
    }
}

private struct ExternalAppPrompt: ViewModifier {
    @ChromeObserved var store: TabStore

    func body(content: Content) -> some View {
        content.sheet(item: $store.externalApp.presented(when: store.profileVisible)) { prompt in
            // The card itself is VaneLinks' (`ExternalAppCard`): built only while it is up.
            LinksHooks.externalAppCard(prompt) { ExternalApps.answer(prompt, $0, in: store) }
        }
    }
}
