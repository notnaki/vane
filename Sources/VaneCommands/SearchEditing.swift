import vane
import Foundation

/// Custom search engine management, moved out of SearchEngines.swift. The lookup the
/// address bar does per keystroke stays in `vane`.
extension Search {
    /// Same id replaces rather than duplicates, so editing a custom engine is add-again.
    package static func add(_ engine: SearchEngine) {
        guard validTemplate(engine.queryTemplate),
              !builtIn.contains(where: { $0.id == engine.id }) else { return }
        var list = custom
        list.removeAll { $0.id == engine.id }
        list.append(engine)
        custom = list
    }

    package static func remove(_ engine: SearchEngine) {
        custom = custom.filter { $0.id != engine.id }
        if defaults.string(forKey: "searchEngine") == engine.id {
            defaults.removeObject(forKey: "searchEngine")
        }
    }
}

/// Bang list editing, moved out of Bangs.swift. Resolving a typed bang stays in `vane`.
extension Bangs {
    /// What `add` decided. `.accepted` still carries what happened, because "I replaced the
    /// one you already had" and "this now overrides a built-in" are both things a settings
    /// screen should be able to say out loud instead of silently doing.
    package enum AddResult: Equatable {
        case accepted(replaced: Bool, shadows: Bool)
        case rejected(String)
    }

    /// Validates, normalises and stores. The keyword may be typed with or without its `!`
    /// and is stored without one, lowercased — otherwise `!GH` and `!gh` would be two rows
    /// and only one of them would ever fire.
    ///
    /// Rejection returns the reason as a sentence rather than a bool, because the caller is
    /// a text field and the user needs to know which of four things was wrong.
    @discardableResult
    package static func add(_ bang: Bang) -> AddResult {
        let keyword = normalise(bang.keyword)
        guard !keyword.isEmpty else { return .rejected("A bang needs a keyword.") }
        guard !keyword.contains(where: \.isWhitespace) else {
            return .rejected("A bang keyword cannot contain spaces.")
        }
        let template = bang.queryTemplate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard template.components(separatedBy: "%s").count == 2 else {
            return .rejected("The address needs exactly one %s where the search words go.")
        }
        // Substituting a probe is the only honest parse test: the raw template contains %s,
        // which is not a legal percent-escape, so URL(string:) rejects it before it is filled.
        guard let probe = URL(string: template.replacingOccurrences(of: "%s", with: "vane")),
              let scheme = probe.scheme?.lowercased(), probe.host != nil else {
            return .rejected("That address does not parse once the search words are filled in.")
        }
        // http/https only. A bang is a keystroke away from an address bar; a javascript: or
        // file: template with a %s in it is a hole, not a feature.
        guard scheme == "http" || scheme == "https" else {
            return .rejected("A bang address has to be http or https.")
        }
        guard Search.validTemplate(template) else {
            return .rejected("A bang address cannot include a username or password.")
        }
        let name = bang.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var list = custom
        let replaced = list.contains { $0.keyword == keyword }
        list.removeAll { $0.keyword == keyword }
        list.append(.init(bang: keyword, name.isEmpty ? "!" + keyword : name, template))
        custom = list
        return .accepted(replaced: replaced, shadows: builtIn.contains { $0.keyword == keyword })
    }

    /// Accepts `gh` or `!gh`, same as `add`.
    package static func remove(_ keyword: String) {
        let k = normalise(keyword)
        custom = custom.filter { $0.keyword != k }
    }

    /// Back to the shipped table only. Deliberately not "restore defaults" — it never
    /// touches search engines, only the user's own bangs.
    package static func reset() { defaults.removeObject(forKey: "customBangs") }
}
