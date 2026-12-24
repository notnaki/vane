import AppKit
import VaneCore
import WebKit
import vane

/// `navigator.registerProtocolHandler` and `unregisterProtocolHandler`, which system WebKit
/// lacks: a site such as Gmail or Fastmail offers to open one kind of link, `mailto:` above
/// all, and once the user allows it those links open there instead of in the Mac's app.
/// `ExternalApps.siteHandler` asks here before a link goes to macOS.
///
/// The page script throws what the HTML standard says to throw and is trusted with nothing:
/// every message is checked again on this side. Only the page itself in a secure context may
/// ask, only for its own origin, and in a private window nothing happens, as in Chrome. A
/// request with no click behind it is not put to the user: it waits in Site Controls for as
/// long as the page is open, where Chrome shows an icon in the address bar.
@MainActor enum ProtocolHandlers {
    typealias Scope = SitePermissions.Scope
    static let messageName = "vaneProtocolHandlers"

    /// Chrome's list: the standard's and ten of its own. Any other scheme is `web+` and letters.
    nonisolated static let schemes: Set<String> = [
        "bitcoin", "cabal", "dat", "did", "doi", "dweb", "ethereum", "ftp", "ftps", "geo", "hyper", "im", "ipfs",
        "ipns", "irc", "ircs", "magnet", "mailto", "matrix", "mms", "news", "nntp", "openpgp4fpr", "sftp", "sip",
        "sms", "smsto", "ssb", "ssh", "tel", "urn", "webcal", "wtai", "xmpp",
    ]
    nonisolated static func allows(_ scheme: String) -> Bool {
        schemes.contains(scheme) || (scheme.hasPrefix("web+") && (5...64).contains(scheme.utf8.count)
            && scheme.utf8.dropFirst(4).allSatisfy { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) })
    }

    /// Definitions only: nothing runs or posts until the page uses the API. Neither call says
    /// what came of it, as the standard has it.
    static let script = #"""
    (() => {
      const handler = window.webkit && webkit.messageHandlers && webkit.messageHandlers.\#(messageName);
      if (!isSecureContext || !handler || 'registerProtocolHandler' in Navigator.prototype) return;
      const post = handler.postMessage.bind(handler), origin = self.origin;
      const schemes = /^(?:\#(schemes.sorted().joined(separator: "|"))|web\+[a-z]+)$/i;
      const call = (op, target, args) => {
        const failed = `Failed to execute '${op}' on 'Navigator': `;
        if (!(target instanceof Navigator)) throw new TypeError('Illegal invocation');
        if (args.length < 2) throw new TypeError(`${failed}2 arguments required, but only ${args.length} present.`);
        const scheme = `${args[0]}`, url = `${args[1]}`.toWellFormed();
        if (!schemes.test(scheme)) {
          throw new DOMException(`${failed}The scheme '${scheme}' doesn't belong to the scheme allowlist. Please prefix non-allowlisted schemes with the string 'web+'.`, 'SecurityError');
        }
        let full = null;
        try { full = new URL(url, document.baseURI); } catch {}
        if (!full) throw new DOMException(`${failed}The custom handler URL created by removing '%s' and prepending '${document.baseURI}' is invalid.`, 'SyntaxError');
        if (!url.includes('%s')) throw new DOMException(`${failed}The url provided ('${url}') does not contain '%s'.`, 'SyntaxError');
        if (!/^https?:$/.test(full.protocol)) throw new DOMException(`${failed}The scheme of the url provided must be HTTP(S).`, 'SecurityError');
        if (full.origin !== origin) throw new DOMException(`${failed}Can only register custom handler in the document's origin.`, 'SecurityError');
        post({ op, scheme: scheme.toLowerCase(), url: full.href });
      };
      const methods = {
        registerProtocolHandler(scheme, url) { call('registerProtocolHandler', this, arguments); },
        unregisterProtocolHandler(scheme, url) { call('unregisterProtocolHandler', this, arguments); },
      };
      for (const name in methods) {
        Object.defineProperty(Navigator.prototype, name, { value: methods[name], writable: true, enumerable: true, configurable: true });
      }
    })();
    """#

    /// Main frame only, like the device APIs: a frame inside a page can't be named in the question.
    static func install(on controller: WKUserContentController) {
        controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: .page))
    }

    static func attach(_ tab: Tab, to web: WKWebView) {
        web.configuration.userContentController.add(WeakHandler(tab), contentWorld: .page, name: messageName)
    }

    static func detach(from web: WKWebView) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: messageName, contentWorld: .page)
    }

    // MARK: - What is remembered

    /// A site's answer for one scheme. `url` is its page, with `%s` where the link goes.
    struct Handler: Codable, Equatable, Sendable {
        let scheme: String
        var url: String
        var allowed: Bool
    }

    private static let store = DeviceGrants<Handler>(prefix: "linkHandler.v1.")

    /// The last site allowed for a scheme has it to itself; taking that back leaves the Mac's app.
    private static func save(_ handler: Handler, scope: Scope) {
        if handler.allowed {
            for entry in store.all(profileID: scope.profileID)
            where entry.scope != scope && entry.grant.allowed && entry.grant.scheme == handler.scheme {
                forget(handler.scheme, scope: entry.scope)
            }
        }
        store.save(store.grants(scope: scope).filter { $0.scheme != handler.scheme } + [handler], scope: scope)
    }

    static func forget(_ scheme: String, scope: Scope) {
        store.save(store.grants(scope: scope).filter { $0.scheme != scheme }, scope: scope)
    }

    static func forgetAll(profileID: UUID?) { store.forgetAll(profileID: profileID) }

    private static func allowed(_ scheme: String, profileID: UUID) -> (scope: Scope, grant: Handler)? {
        store.all(profileID: profileID).first { $0.grant.allowed && $0.grant.scheme == scheme }
    }

    // MARK: - Opening a link

    /// Where `url` opens in this profile: the allowed site's page with the link in it, or nil.
    static func address(for url: URL, profileID: UUID) -> URL? {
        guard let scheme = url.scheme?.lowercased(), allows(scheme),
              let entry = allowed(scheme, profileID: profileID) else { return nil }
        var link = url.absoluteString
        // The site gets no name and password out of an ssh: or ftp: link.
        if url.user != nil || url.password != nil {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
            parts.user = nil
            parts.password = nil
            guard let clean = parts.string else { return nil }
            link = clean
        }
        return address(entry.grant.url, for: scheme + link.dropFirst(scheme.count), scope: entry.scope)
    }

    /// The URL Standard's component percent-encode set leaves only these alone.
    nonisolated private static let plain =
        CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")

    /// `template` with `link` for its first `%s`; nil when that is not a page of the site itself.
    static func address(_ template: String, for link: String, scope: Scope) -> URL? {
        guard let hole = template.range(of: "%s"), let text = link.addingPercentEncoding(withAllowedCharacters: plain),
              let url = URL(page: template.replacingCharacters(in: hole, with: text)),
              url.user == nil, url.password == nil, Scope(url: url, profileID: scope.profileID) == scope else { return nil }
        return url
    }

    // MARK: - Asking

    /// What one document asked for and has no answer to.
    @MainActor private final class Page {
        let scope: Scope
        var waiting: [String: Handler] = [:]
        /// It moved an address it was allowed before: once is all a page needs, and each is a save.
        var moved = false
        /// The input its last question followed: one question a click.
        var asked: ContinuousClock.Instant?
        var prompt: SitePermissionPrompt?
        weak var window: NSWindow?
        init(scope: Scope) { self.scope = scope }
    }
    private static var pages: [UUID: Page] = [:]

    private static func page(_ tab: Tab, _ scope: Scope) -> Page {
        if let page = pages[tab.id], page.scope == scope { return page }
        endDocument(tabID: tab.id, navigationStarted: false)
        let page = Page(scope: scope)
        pages[tab.id] = page
        return page
    }

    static func endDocument(tabID: UUID, navigationStarted: Bool) {
        pages[tabID]?.prompt?.finish(.abort)
        if !navigationStarted { pages[tabID] = nil }
    }

    static func prompt(in window: NSWindow) -> SitePermissionPrompt? {
        pages.values.first { $0.prompt != nil && $0.window === window }?.prompt
    }

    #if DEBUG
    /// Fixtures answer the bubble themselves: nothing is shown.
    static var answerForTesting: ((Handler) -> NSApplication.ModalResponse)?
    #endif

    static func receive(_ message: WKScriptMessage, tab: Tab) {
        guard !tab.isPrivate, let web = tab.existingWeb, let scope = DeviceAccess.scope(of: message, tab: tab),
              let body = message.body as? [String: Any], let scheme = body["scheme"] as? String,
              let url = body["url"] as? String, allows(scheme), url.utf8.count <= 2048,
              address(url, for: scheme + ":", scope: scope) != nil else { return }
        let saved = store.grants(scope: scope).first { $0.scheme == scheme }
        switch body["op"] as? String {
        case "registerProtocolHandler":
            if var saved {
                // Answered already. The site may move its own page without asking again, as in Chrome.
                let page = page(tab, scope)
                if saved.allowed, saved.url != url, !page.moved {
                    page.moved = true
                    saved.url = url
                    save(saved, scope: scope)
                }
                return
            }
            let page = page(tab, scope)
            // A page can make up any number of `web+` schemes.
            guard page.waiting[scheme] != nil || page.waiting.count < 8 else { return }
            let handler = Handler(scheme: scheme, url: url, allowed: false)
            page.waiting[scheme] = handler
            // Only the user's own click or key counts.
            guard tab.hasRecentUserInput, page.asked != tab.userInputAt else { return }
            page.asked = tab.userInputAt
            Task { await ask(handler, page: page, tab: tab, web: web) }
        case "unregisterProtocolHandler":
            if pages[tab.id]?.waiting[scheme]?.url == url { pages[tab.id]?.waiting[scheme] = nil }
            // Your own Don't Allow is not the site's to clear.
            if let saved, saved.allowed, saved.url == url { forget(scheme, scope: scope) }
        default: break
        }
    }

    private static func ask(_ handler: Handler, page: Page, tab: Tab, web: WKWebView) async {
        #if DEBUG
        if let answerForTesting { return answer(handler, answerForTesting(handler), page: page) }
        #endif
        let scope = page.scope, links = (names[handler.scheme] ?? handler.scheme) + " links"
        let other = allowed(handler.scheme, profileID: scope.profileID).map { " instead of \(site($0.scope))" } ?? ""
        var response = NSApplication.ModalResponse.abort
        let answered = await DeviceAccess.choose(
            tab: tab, web: web, scope: scope, busy: page.prompt != nil, width: 236,
            hold: { page.prompt = $0; page.window = $1 }) { site, respond in
                PermissionsHooks.promptContent(
                    "Allow \(site) to open \(links)\(other)?",
                    "\(scope.origin) — In this profile, \(links) you click open on this site and not in an app. Turn it off in Site Controls.",
                    "Always Allow", "link", false) {
                        response = $0
                        respond($0 != .abort)
                    }
            }
        if answered { answer(handler, response, page: page) }
    }

    /// Not Now leaves the request waiting in Site Controls.
    private static func answer(_ handler: Handler, _ response: NSApplication.ModalResponse, page: Page) {
        guard response != .abort else { return }
        page.waiting[handler.scheme] = nil
        save(Handler(scheme: handler.scheme, url: handler.url, allowed: response != .alertThirdButtonReturn), scope: page.scope)
        SiteChanges.shared.bump()
    }

    // MARK: - Site Controls and Settings

    /// What people call these links. Any other scheme goes by its own name.
    private static let names = ["mailto": "email", "tel": "phone", "webcal": "calendar"]
    private static func label(_ scheme: String) -> String { names[scheme]?.capitalized ?? scheme }

    private static func site(_ scope: Scope) -> String {
        scope.scheme == "https" ? String(scope.origin.dropFirst("https://".count)) : scope.origin
    }

    static func rows(on tab: Tab) -> [SiteControlModel.LinkHandler] {
        guard !tab.isPrivate, let scope = SitePermissions.scope(for: tab) else { return [] }
        func row(_ scheme: String, _ allowed: Bool?) -> SiteControlModel.LinkHandler {
            .init(scheme: scheme, name: label(scheme) + " Links", allowed: allowed)
        }
        let saved = store.grants(scope: scope)
        var rows = saved.map { row($0.scheme, $0.allowed) }
        if let page = pages[tab.id], page.scope == scope {
            for scheme in page.waiting.keys where !saved.contains(where: { $0.scheme == scheme }) { rows.append(row(scheme, nil)) }
        }
        return rows.sorted { $0.scheme < $1.scheme }
    }

    /// Turning it on is the user's own Allow. Turning it off takes that back, and leaves the row to turn on again.
    static func toggle(_ scheme: String, on tab: Tab) {
        guard !tab.isPrivate, let scope = SitePermissions.scope(for: tab) else { return }
        let page = page(tab, scope)
        guard var handler = store.grants(scope: scope).first(where: { $0.scheme == scheme }) ?? page.waiting[scheme] else { return }
        handler.allowed.toggle()
        page.waiting[scheme] = handler.allowed ? nil : handler
        if handler.allowed { save(handler, scope: scope) } else { forget(scheme, scope: scope) }
    }

    /// Settings → Site Permissions, one row each.
    static func listed(profileID: UUID) -> [DevicesHooks.Listed] {
        store.all(profileID: profileID).map { entry in
            let scheme = entry.grant.scheme
            return DevicesHooks.Listed(id: "link.\(scheme).\(entry.scope.origin)", origin: entry.scope.origin,
                                       text: "\(label(scheme)) links: \(entry.grant.allowed ? "Allowed" : "Blocked")",
                                       name: "\(names[scheme] ?? scheme) links") {
                forget(scheme, scope: entry.scope)
                SiteChanges.shared.bump()
            }
        }
    }
}
