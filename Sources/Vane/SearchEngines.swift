import Foundation
import VaneCore

/// A search engine. `queryTemplate` holds one `%s`, replaced by the percent-encoded query.
/// ponytail: `%s` rather than a URLComponents dance — every browser's custom-engine field
/// already works this way, so a user pasting one from Chrome gets what they expect.
package struct SearchEngine: Identifiable, Codable, Hashable, Sendable {
    package let id: String
    package var name: String
    package var queryTemplate: String

    package init(id: String, name: String, queryTemplate: String) {
        self.id = id
        self.name = name
        self.queryTemplate = queryTemplate
    }

    /// Validated origin of the template, also used when a bang has no search words.
    package var home: URL? {
        guard Search.validTemplate(queryTemplate),
              let url = Search.webURL(queryTemplate.replacingOccurrences(of: "%s", with: "vane")),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var origin = URLComponents()
        origin.scheme = parts.scheme
        origin.host = parts.host
        origin.port = parts.port
        return origin.url
    }

}

/// Everything the address bar does with what was typed into it.
///
/// This replaces `Tab.go`'s two-line heuristic ("has a space or no dot → search"), which
/// sent `localhost:3000` and `192.168.1.1` to a search engine and turned any dotted phrase
/// into a navigation. The decision order below is the whole feature.
@MainActor package enum Search {

    // MARK: - Engines

    /// Google first, because it is the default and the picker should open on it.
    package static let builtIn: [SearchEngine] = [
        .init(id: "google",     name: "Google",     queryTemplate: "https://www.google.com/search?q=%s"),
        .init(id: "duckduckgo", name: "DuckDuckGo", queryTemplate: "https://duckduckgo.com/?q=%s"),
        .init(id: "bing",       name: "Bing",       queryTemplate: "https://www.bing.com/search?q=%s"),
        .init(id: "brave",      name: "Brave",      queryTemplate: "https://search.brave.com/search?q=%s"),
        .init(id: "kagi",       name: "Kagi",       queryTemplate: "https://kagi.com/search?q=%s"),
        .init(id: "ecosia",     name: "Ecosia",     queryTemplate: "https://www.ecosia.org/search?q=%s"),
    ]

    /// The engine a user who has never opened Settings gets.
    ///
    /// Named rather than spelled `builtIn[0]`, so that reordering the list above is a
    /// cosmetic change to the picker and nothing else. Everything that used to mean "the
    /// default" by writing `builtIn[0]` should say this instead — index 0 answering both
    /// questions is how "reorder the array" turns into "silently changed the default".
    package static let defaultEngine: SearchEngine = builtIn.first { $0.id == "google" } ?? builtIn[0]

    /// Swapped out by `check()` so the assertions never touch the user's real preferences.
    package static var defaults = UserDefaults.vane

    /// The search bar reads the custom lists several times per keystroke. Each stored value
    /// is decoded once; the cache is keyed by its bytes, so any write decodes afresh.
    private static var decoded: [String: (data: Data, engines: [SearchEngine])] = [:]

    static func stored(_ key: String) -> [SearchEngine] {
        guard let data = defaults.data(forKey: key) else { return [] }
        if let hit = decoded[key], hit.data == data { return hit.engines }
        let engines = (try? JSONDecoder().decode([SearchEngine].self, from: data)) ?? []
        decoded[key] = (data, engines)
        return engines
    }

    package static var custom: [SearchEngine] {
        get { stored("customSearchEngines") }
        set { defaults.set(try? JSONEncoder().encode(newValue), forKey: "customSearchEngines") }
    }

    package static var all: [SearchEngine] { builtIn + custom }

    /// Falls back to `defaultEngine` when nothing is stored, or when the stored id names an
    /// engine that was removed. Reading the stored id first is what guarantees that
    /// changing the default never moves a user who already chose one.
    package static var current: SearchEngine {
        get {
            let id = defaults.string(forKey: "searchEngine")
            // A custom engine saved before validation existed falls back rather than
            // leaving Return dead with no explanation.
            return all.first { $0.id == id && validTemplate($0.queryTemplate) } ?? defaultEngine
        }
        set { defaults.set(newValue.id, forKey: "searchEngine") }
    }

    // MARK: - The address bar decision

    /// A URL or search destination; empty input and executable JavaScript URLs are refused.
    package static func url(for input: String) -> URL? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !isJavaScriptURL(s) else { return nil }
        // A leading ? is the user overriding the guess: search this, verbatim. It is tested
        // before bangs on purpose — "?!g swift" means search for the string "!g swift".
        if s.hasPrefix("?") { return search(String(s.dropFirst())) }
        // `!gh swift` and `swift !gh` both route. An unknown bang returns nil here and
        // falls through to the plain search below — see `Bangs.unknown` for why.
        if let u = Bangs.resolve(s) { return u }
        if let u = explicitScheme(s) { return u }
        if let u = filePath(s) { return u }
        if AddressText.looksLikeHost(s), let url = URL(page: scheme(for: s) + unwrapped(s)) {
            return url
        }
        return search(s)
    }

    /// `url(for:)` for text that is given as an address: never a search, a bang or a file.
    package nonisolated static func address(_ input: String) -> URL? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !isJavaScriptURL(s) else { return nil }
        return explicitScheme(s) ?? URL(page: scheme(for: s) + unwrapped(s))
    }

    /// Bangs live in `Bangs.swift`. That file used to be a comment here reading "no bang
    /// table of our own, ever", and that decision was correct exactly as long as the
    /// default engine was DuckDuckGo, which resolves thousands of bangs itself. Google does
    /// not, so leaning on the engine stopped working the day the default changed.
    package static func search(_ query: String, using engine: SearchEngine? = nil) -> URL? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        let template = (engine ?? current).queryTemplate
        guard validTemplate(template) else { return nil }
        return webURL(template.replacingOccurrences(of: "%s", with: encode(q)))
    }

    /// Shared by Settings, add, and use-time validation of already persisted engines.
    package nonisolated static func validTemplate(_ template: String) -> Bool {
        // Engines have always filled every %s; only the scheme and authority are new rules.
        template.contains("%s")
            && webURL(template.replacingOccurrences(of: "%s", with: "vane")) != nil
    }

    nonisolated static func webURL(_ string: String) -> URL? {
        guard let url = URL(string: string, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        return url
    }

    /// Browsers can discard tabs and line breaks inside a pasted scheme. Refuse those
    /// spellings too, before either URL parsing or the current page can interpret them.
    nonisolated static func isJavaScriptURL(_ input: String) -> Bool {
        let text = input.filter { $0 != "\t" && !$0.isNewline }
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return text.lowercased().hasPrefix("javascript:")
    }

    /// Uses the address bar's own rules, without consulting the chosen search engine.
    nonisolated static func isExplicitNavigation(_ input: String) -> Bool {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.hasPrefix("?") else { return false }
        return explicitScheme(text) != nil || filePath(text) != nil || AddressText.looksLikeHost(text)
    }

    /// RFC 3986 unreserved set: everything else escapes, so a query holding &, =, # or +
    /// cannot rewrite the engine's own url.
    private static func encode(_ s: String) -> String {
        s.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))) ?? s
    }

    // MARK: - The individual tests

    nonisolated private static let schemesWithoutSlashes: Set<String> =
        ["mailto", "about", "data", "tel", "sms", "view-source", "file"]

    /// A URL wrapped over two lines (pasted from a mail or a terminal) is one address: the
    /// URL Standard drops every tab and line break before parsing, as Chrome and Safari do.
    /// Escaping them instead loaded the path with "%0A" in it.
    nonisolated private static func unwrapped(_ input: String) -> String {
        input.filter { $0 != "\t" && !$0.isNewline }
    }

    /// `//` after the colon settles it. Without it the scheme has to be one we know, or
    /// `localhost:3000` and `swift:generics` would both parse as a scheme.
    nonisolated private static func explicitScheme(_ input: String) -> URL? {
        let s = unwrapped(input)
        guard let colon = s.firstIndex(of: ":") else { return nil }
        let scheme = s[..<colon].lowercased()
        guard let first = scheme.first, first.isLetter,
              scheme.allSatisfy({ $0.isLetter || $0.isNumber || "+-.".contains($0) })
        else { return nil }
        // "about: me" and "file: not found" are words, as "sms: what is it" is on iPhone.
        let rest = s[s.index(after: colon)...], word = rest.drop { $0.isWhitespace }
        // "tel: +90 555" and "mailto: ada@example.com", as pages write them, are not.
        let contact = ["mailto", "tel", "sms"].contains(scheme) && (word.contains("@") || word.first.map { $0 == "+" || $0.isNumber } == true)
        guard rest.hasPrefix("//")
                || (schemesWithoutSlashes.contains(scheme) && (word.count == rest.count || contact)) else { return nil }
        // `page:` is what saves "https://x.com/a b" — the strict RFC 3986 parser rejects the
        // raw space outright.
        return URL(page: s)
    }

    /// ponytail: a leading / or ~/ is only a file if the file is actually there. Otherwise
    /// "/r/swift" would open a file url that cannot load instead of searching for it.
    nonisolated private static func filePath(_ s: String) -> URL? {
        guard s.hasPrefix("/") || s.hasPrefix("~/") else { return nil }
        let path = (s as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// http for loopback, LAN devices and dev servers; https for everything else. A bare IP,
    /// `localhost` or an mDNS name (`printer.local`) typed into an address bar is nearly
    /// always something with no certificate, and https there fails in a way the user cannot
    /// act on. The locality test is HTTPS-Only's own, so the scheme chosen here is never one
    /// that HTTPS-Only would then overrule.
    /// ponytail: ceiling is that a public IP typed bare also gets http.
    nonisolated private static func scheme(for s: String) -> String {
        let authority = AddressText.authority(s)
        let host = authority.split(separator: ":").first.map(String.init) ?? ""
        let local = AddressText.isIPv4(host) || s.hasPrefix("[") || HTTPSOnly.isLocal(host)
        // Port 80 never answers https. HTTPS-Only drops the port when it upgrades the address.
        return local || authority.hasSuffix(":80") ? "http://" : "https://"
    }
}
