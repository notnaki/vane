import AppKit

extension URL {
    /// An address as WebKit reads it. `URL(string:)` escapes an address with an odd character
    /// in it whole, so "%20" beside a "[" became "%2520"; this escapes the odd ones only.
    package init?(page string: String) {
        if let url = URL(string: string, encodingInvalidCharacters: false) { self = url; return }
        // From the path on: a host keeps its own brackets and international letters.
        let start = string.range(of: "://").map { slashes in
            string[slashes.upperBound...].firstIndex { "/?#".contains($0) } ?? string.endIndex
        } ?? string.startIndex
        let plain = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~:/?@!$&'()*+,;=".utf8)
        let tail = Array(string[start...].utf8)
        func isHex(_ i: Int) -> Bool { i < tail.count && Character(UnicodeScalar(tail[i])).isHexDigit }
        var out = String(string[..<start]), inFragment = false
        for (i, byte) in tail.enumerated() {
            if byte == UInt8(ascii: "#"), !inFragment { inFragment = true; out += "#" }
            else if plain.contains(byte) || (byte == UInt8(ascii: "%") && isHex(i + 1) && isHex(i + 2)) {
                out.append(Character(UnicodeScalar(byte)))
            } else { out += String(format: "%%%02X", byte) }
        }
        self.init(string: out)
    }
}

/// One decision for the navigation delegate and the modifier hint. Page scripts can
/// override a click themselves; this describes the browser's handling of an ordinary link.
package enum LinkInteraction {
    nonisolated static func allows(_ destination: URL, from source: URL?) -> Bool {
        !destination.isFileURL || source?.isFileURL == true
    }
    package enum Target: String, Equatable, Sendable { case main, newWindow, subframe }
    package enum Action: Equatable, Sendable {
        case navigate, tab(focus: Bool), split, little, peek
        /// WebKit must construct this page with its opener-linked configuration.
        case popup(floating: Bool)

        var hint: String? {
            switch self {
            case .navigate: nil
            case .popup(let floating): floating ? " in Little Vane" : " in a new tab and focus it"
            case .tab(let focus): focus ? " in a new tab and focus it" : " in a new tab"
            case .split: " in Split View"
            case .little: " in Little Vane"
            case .peek: " in Peek"
            }
        }
    }

    struct Context {
        package var kind: TabKind
        var source: URL
        var target: Target = .main
        var canPeek = true
        var canSplit = true
        var floating = false
    }

    package struct Preferences {
        var littleLinks = true
        var shiftPeek = true
        var automaticPeek = true

        package static let littleKey = "optionCommandClickLittleVane"
        package static let shiftKey = "shiftClickPeek"

        @MainActor static var current: Self {
            .init(littleLinks: UserDefaults.vane.object(forKey: littleKey) as? Bool ?? true,
                  shiftPeek: UserDefaults.vane.object(forKey: shiftKey) as? Bool ?? true,
                  automaticPeek: Prefs.peekLinks)
        }
    }

    nonisolated static func route(to url: URL, context: Context,
                                  modifiers: NSEvent.ModifierFlags, button: Int = 1,
                                  preferences: Preferences = .init()) -> Action {
        // Control-left-click belongs to the context menu. Custom and script schemes are
        // handled before this table by the navigation delegate, never in a browser tab.
        guard (!modifiers.contains(.control) || button == TabActions.middleButton),
              allows(url, from: context.source),
              let scheme = url.scheme?.lowercased(),
              ["http", "https", "file"].contains(scheme) else { return .navigate }
        let web = scheme == "http" || scheme == "https"
        if button == TabActions.middleButton {
            return context.floating ? .little : .tab(focus: false)
        }
        guard button == 0 || button == 1 else { return .navigate }
        if modifiers.contains(.command) {
            if modifiers.contains(.option), preferences.littleLinks,
               context.target != .subframe { return .little }
            return context.floating ? .little : .tab(focus: modifiers.contains(.shift))
        }
        if web, modifiers.contains(.option), context.canSplit,
           context.target != .subframe { return .split }
        if web, context.target != .subframe, context.canPeek,
           modifiers.contains(.shift), preferences.shiftPeek { return .peek }
        let fallback: Action = context.target == .newWindow
            ? .popup(floating: context.floating) : .navigate
        guard web, context.target != .subframe, context.canPeek else { return fallback }
        // Shift has already been handled, or explicitly disabled. The automatic pinned
        // link rule still applies independently of that preference, including target=_blank.
        // Links that do not Peek keep WebKit's popup configuration and opener semantics.
        switch Peek.route(sourceKind: context.kind, from: context.source, to: url,
                          modifiers: [], enabled: preferences.automaticPeek) {
        case .navigate: return fallback
        case .peek: return .peek
        case .newTab(let focus): return context.target == .newWindow ? fallback : .tab(focus: focus)
        }
    }

    /// A script's click opens no tabs, splits, Peeks or Little Vane windows (by modifier or
    /// by routing rule) without the user behind it, and takes no focus. Where the click
    /// would have opened a Peek or tab beside the page — a pinned tab's other-site link —
    /// it loads in the tab instead, as the page could do itself by setting its location;
    /// a link that turns out to be a download stays a download. A `target=_blank` link
    /// goes WebKit's own pop-up path, which asks the site's Pop-ups answer.
    nonisolated static func scripted(_ action: Action, canPeek: Bool, target: Target = .main) -> Action {
        switch action {
        case .tab where !canPeek: .navigate
        case .tab, .peek: target == .newWindow ? .popup(floating: false) : .navigate
        case .split, .little: .navigate
        default: action
        }
    }

    nonisolated static func hint(to url: URL, context: Context,
                                 modifiers: NSEvent.ModifierFlags,
                                 preferences: Preferences = .init()) -> String? {
        guard !modifiers.intersection([.command, .option, .shift]).isEmpty else { return nil }
        return route(to: url, context: context, modifiers: modifiers,
                     preferences: preferences).hint
    }
}

extension Tab {
    func linkContext(target: LinkInteraction.Target = .main, source: URL? = nil) -> LinkInteraction.Context {
        .init(kind: kind, source: source ?? web.url ?? currentURL ?? URL(string: "about:blank")!,
              target: target, canPeek: onPeek != nil, canSplit: onOpenInSplit != nil,
              floating: linkOpensInFloatingWindow)
    }
}
