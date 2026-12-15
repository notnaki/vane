import AppKit
import SwiftUI

/// An AI assistant's website. `template` holds one `%s`, replaced by the percent-encoded
/// question — deliberately the same shape as `SearchEngine.queryTemplate`, so the two
/// tables read alike and a future settings row can be copy-pasted between them.
package struct AIAssistant: Identifiable, Codable, Hashable {
    package let id: String
    package var name: String
    var template: String
}

/// Arc's "ChatGPT in the Command Bar": type a question, and instead of searching for it,
/// open the assistant's own site with the question already in the box.
///
/// ponytail: this never calls an AI API. No key, no account, no HTTP client, no streaming
/// — it builds a url and hands it to the same `web.load` every other navigation uses. The
/// assistant's own site does the work, with the user's own session and their own plan.
///
/// The deep links below were verified by loading each one in a WKWebView wearing `safariUA`
/// and reading the DOM afterwards. What each one actually does, logged out:
///
///   ChatGPT     `https://chatgpt.com/?q=…`            auto-submits. Redirects to
///                                                     `/uc/<id>` and streams an answer
///                                                     with no login at all.
///   Perplexity  `https://www.perplexity.ai/search?q=…` auto-submits. Redirects to
///                                                     `/search/<uuid>` with the answer.
///   Grok        `https://grok.com/?q=…`               auto-submits: the question renders
///                                                     as a real `data-testid=user-message`
///                                                     bubble. The *answer* is behind a
///                                                     "sign up to continue" wall.
///   Claude      `https://claude.ai/new?q=…`           login wall when logged out, but the
///                                                     bounce is
///                                                     `/login?returnTo=/new%3Fq%3D…`, so
///                                                     the question survives signing in.
///                                                     `q` is the param claude.ai's own
///                                                     client uses; its seeding code only
///                                                     calls setPrompt, so it pre-fills the
///                                                     composer and the user presses Return.
///
/// ponytail: Gemini is deliberately absent. `https://gemini.google.com/app?q=…` loads, then
/// drops the question on the floor — no login wall, no pre-fill, nothing in the DOM. There
/// is no url to ship, so there is no row. Same for Copilot, which redirects to a bare
/// `copilot.microsoft.com` and loses it. Ceiling: recheck if either ever publishes one.
@MainActor package enum AIChat {

    package typealias Assistant = AIAssistant

    /// ponytail: a `var` for the same reason `PaletteCommand.all` is one — later code can
    /// append without this file learning about it. There is no custom-assistant editor and
    /// no need for one: an assistant that took a `%s` template would just be a search engine.
    package static var all: [Assistant] = [
        .init(id: "chatgpt",    name: "ChatGPT",    template: "https://chatgpt.com/?q=%s"),
        .init(id: "claude",     name: "Claude",     template: "https://claude.ai/new?q=%s"),
        .init(id: "perplexity", name: "Perplexity", template: "https://www.perplexity.ai/search?q=%s"),
        .init(id: "grok",       name: "Grok",       template: "https://grok.com/?q=%s"),
    ]

    /// Extra words that route to an assistant, beyond its id and its name. Only the ones a
    /// person would actually type — this is not a synonym table.
    private static let shortcuts: [String: String] = ["gpt": "chatgpt", "pplx": "perplexity"]

    /// Same seam as `Search.defaults`.
    static var defaults = UserDefaults.vane

    /// Max's "Ask from the Address Bar" switch. Off: no Ask row, so "claude …" searches.
    package static let enabledKey = "addressBarAsk"
    static var isEnabled: Bool { defaults.object(forKey: enabledKey) as? Bool ?? true }

    /// Falls back to the first entry when the stored id names an assistant that was removed.
    static var preferred: Assistant {
        get {
            let id = defaults.string(forKey: "aiAssistant")
            return all.first { $0.id == id } ?? all[0]
        }
        set { defaults.set(newValue.id, forKey: "aiAssistant") }
    }

    /// nil for a question with nothing in it, so an empty address bar cannot open a chat.
    static func url(for question: String, using assistant: Assistant? = nil) -> URL? {
        let q = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        let template = (assistant ?? preferred).template
        return URL(string: template.replacingOccurrences(of: "%s", with: encode(q)))
    }

    /// "claude how do actors work" → (Claude, "how do actors work").
    ///
    /// Only the *leading* word counts, and only when something follows it. That is what
    /// keeps "what did claude say" a search: the head word is "what", so this returns nil
    /// and the address bar's normal path takes over.
    ///
    /// Deliberately stricter than `Search.keywordSearch`, which prefix-matches its bangs.
    /// A bang is opt-in — you typed `!` — so a loose match there is harmless. Here the
    /// trigger is an ordinary English word at the start of an ordinary sentence, and a
    /// prefix match would turn "cl" or "gro" into a hijack. Exact alias or nothing.
    package static func match(_ input: String) -> (Assistant, String)? {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let head = String(s.prefix { !$0.isWhitespace }).lowercased()
        let rest = String(s.drop { !$0.isWhitespace }).trimmingCharacters(in: .whitespaces)
        guard !head.isEmpty, !rest.isEmpty else { return nil }
        let id = shortcuts[head] ?? head
        guard let a = all.first(where: {
            $0.id == id || $0.name.lowercased() == id
        }) else { return nil }
        return (a, rest)
    }

    /// The assistant's own mark and colour, for its "Ask …" row: the selected row fills with
    /// the brand colour and the mark goes white, the way Arc's ChatGPT row does. Nil for an
    /// assistant without a bundled mark, which keeps the plain sparkles row.
    package static func brand(_ assistant: Assistant) -> (logo: NSImage, tint: Color)? {
        brands[assistant.id]
    }

    /// Loaded once: the row is rebuilt on every keystroke.
    private static let brands: [String: (logo: NSImage, tint: Color)] = {
        let tints: [String: Color] = [
            "chatgpt": Color(red: 0x74 / 255, green: 0xAA / 255, blue: 0x9C / 255),
            "claude": Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255),
            "perplexity": Color(red: 0x20 / 255, green: 0x80 / 255, blue: 0x8D / 255),
            "grok": .black,
        ]
        return Dictionary(uniqueKeysWithValues: tints.compactMap { id, tint in
            guard let url = AppResources.bundle.url(forResource: id, withExtension: "svg",
                                                    subdirectory: "AIAssets"),
                  let logo = NSImage(contentsOf: url) else { return nil }
            logo.isTemplate = true
            return (id, (logo, tint))
        })
    }()

    /// RFC 3986 unreserved set — the same encoder `Search` uses privately, spelled again
    /// rather than shared because reaching into it would mean opening it up. Everything
    /// else escapes, so a question holding &, #, = or a quote cannot rewrite the site's
    /// own url, and non-ASCII goes out as percent-encoded UTF-8.
    private static func encode(_ s: String) -> String {
        s.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics.union(.init(charactersIn: "-._~"))) ?? s
    }
}
