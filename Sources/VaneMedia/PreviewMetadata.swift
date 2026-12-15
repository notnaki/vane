import Foundation
import vane

/// Link-preview metadata parsing (`Previews.meta(from:)`): plain Swift over a markup
/// fragment, which is what makes it assertable offline against a real page's real head. The
/// web's og tags are written by hand, by templates, and by plugins, so the parser assumes
/// nothing: any quoting, any attribute order, any casing.
enum PreviewMetadata {
    typealias Meta = Previews.Meta

    nonisolated static func meta(from html: String) -> Meta {
        guard Previews.acceptsMetadata(html), !Task.isCancelled else { return Meta() }
        let s = Array(html)
        var docTitle = ""
        var og = Meta(), twitter = Meta()
        var nameDescription = ""
        var i = 0
        while i < s.count {
            guard s[i] == "<" else { i += 1; continue }
            var j = i + 1
            if j < s.count, s[j] == "/" { j += 1 }
            var name = ""
            while j < s.count, s[j].isLetter || s[j].isNumber { name.append(s[j]); j += 1 }
            let tag = name.lowercased()

            if tag == "script" || tag == "style" {
                // A page's inline scripts are full of strings that look exactly like meta
                // tags — GitHub's head ships 5KB of them. Skip the element's contents whole,
                // and land *past* the closing tag: landing on it would re-enter this branch
                // and swallow the rest of the head.
                let (_, end) = attributes(s, from: j)
                let close = find("</" + tag, in: s, from: end)
                (_, i) = attributes(s, from: min(close + tag.count + 2, s.count))
                continue
            }
            if tag == "title" {
                let (_, end) = attributes(s, from: j)
                var k = end, text = ""
                while k < s.count, s[k] != "<" { text.append(s[k]); k += 1 }
                if docTitle.isEmpty { docTitle = clean(text) }
                i = k
                continue
            }
            if tag == "meta" {
                let (a, end) = attributes(s, from: j)
                let key = (a["property"] ?? a["name"] ?? "")
                    .trimmingCharacters(in: .whitespaces).lowercased()
                let content = clean(a["content"] ?? "")
                if !content.isEmpty {
                    // Exact keys only: `og:image:alt` is a description of the picture, not a
                    // picture, and matching it by prefix is how a card ends up showing the
                    // word "Screenshot of the app" where the art should be.
                    switch key {
                    case "og:title":            if og.title.isEmpty { og.title = content }
                    case "og:description":      if og.description.isEmpty { og.description = content }
                    case "og:image", "og:image:url", "og:image:secure_url":
                                                if og.image.isEmpty { og.image = content }
                    case "twitter:title":       if twitter.title.isEmpty { twitter.title = content }
                    case "twitter:description": if twitter.description.isEmpty { twitter.description = content }
                    case "twitter:image":       if twitter.image.isEmpty { twitter.image = content }
                    case "description":         if nameDescription.isEmpty { nameDescription = content }
                    default: break
                    }
                }
                i = end
                continue
            }
            i = max(j, i + 1)
        }
        // og first, always. It is the line the publisher wrote to be quoted elsewhere, which
        // is exactly what a preview card is; `<title>` is the line they wrote for a tab and
        // is usually carrying a site name it does not need here.
        func first(_ options: String...) -> String { options.first { !$0.isEmpty } ?? "" }
        return Meta(title: first(og.title, twitter.title, docTitle),
                    description: first(og.description, twitter.description, nameDescription),
                    image: first(og.image, twitter.image))
    }

    /// Reads `name=value` pairs from `i` up to the tag's unquoted `>`. Handles double
    /// quotes, single quotes and no quotes, tolerates a valueless attribute, and stops at
    /// the end of the input rather than running off it — a truncated head is a normal thing
    /// to be handed, not an error.
    ///
    /// Returns the attributes with lowercased names, and the index just past the `>`.
    nonisolated static func attributes(_ s: [Character], from i: Int) -> ([String: String], Int) {
        var attrs: [String: String] = [:]
        var j = i
        while j < s.count {
            while j < s.count, s[j].isWhitespace { j += 1 }
            guard j < s.count else { break }
            if s[j] == ">" { j += 1; break }
            if s[j] == "/" { j += 1; continue }

            var name = ""
            while j < s.count, !s[j].isWhitespace, s[j] != "=", s[j] != ">" {
                name.append(s[j]); j += 1
            }
            var after = j
            while after < s.count, s[after].isWhitespace { after += 1 }
            guard after < s.count, s[after] == "=" else {
                if !name.isEmpty { attrs[name.lowercased()] = "" }   // a bare attribute
                continue
            }
            j = after + 1
            while j < s.count, s[j].isWhitespace { j += 1 }
            var value = ""
            if j < s.count, s[j] == "\"" || s[j] == "'" {
                let quote = s[j]
                j += 1
                while j < s.count, s[j] != quote { value.append(s[j]); j += 1 }
                if j < s.count { j += 1 }
            } else {
                while j < s.count, !s[j].isWhitespace, s[j] != ">" { value.append(s[j]); j += 1 }
            }
            if !name.isEmpty { attrs[name.lowercased()] = value }
        }
        return (attrs, j)
    }

    /// Index of `needle` (case-insensitively) at or after `from`, or the end of the input.
    private nonisolated static func find(_ needle: String, in s: [Character], from: Int) -> Int {
        let n = Array(needle.lowercased())
        guard !n.isEmpty, s.count >= n.count else { return s.count }
        var i = max(0, from)
        // Compare as Strings, not Characters: `Character.lowercased()` can return more than
        // one character (İ), and `Character(_: String)` traps when handed those.
        let lowered = n.map(String.init)
        while i + n.count <= s.count {
            var k = 0
            while k < n.count, s[i + k].lowercased() == lowered[k] { k += 1 }
            if k == n.count { return i }
            i += 1
        }
        return s.count
    }

    /// Attribute values arrive escaped and often wrapped across source lines. A card wants
    /// one tidy line of prose.
    nonisolated static func clean(_ s: String) -> String {
        var out = ""
        var space = false
        for ch in unescape(s) {
            if ch.isWhitespace { space = !out.isEmpty; continue }
            if space { out.append(" "); space = false }
            out.append(ch)
        }
        return out
    }

    /// ponytail: the five named entities that actually turn up in an og:description, plus
    /// numeric references. Not an entity table — `&hellip;` survives as `&hellip;`, which is
    /// a cosmetic wart on a hover card and not worth 250 lines of HTML5 named references.
    nonisolated static func unescape(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            // Look at at most ten characters, even when no semicolon exists. Searching
            // the entire suffix once per ampersand makes malformed input quadratic.
            let end = s.index(i, offsetBy: 11, limitedBy: s.endIndex) ?? s.endIndex
            guard s[i] == "&", let semi = s[i..<end].firstIndex(of: ";") else {
                out.append(s[i]); i = s.index(after: i); continue
            }
            let body = String(s[s.index(after: i)..<semi])
            let replacement: String?
            switch body.lowercased() {
            case "amp": replacement = "&"
            case "lt": replacement = "<"
            case "gt": replacement = ">"
            case "quot": replacement = "\""
            case "apos": replacement = "'"
            case "nbsp": replacement = " "
            default:
                if body.hasPrefix("#") {
                    let digits = body.dropFirst()
                    let value = digits.hasPrefix("x") || digits.hasPrefix("X")
                        ? UInt32(digits.dropFirst(), radix: 16)
                        : UInt32(digits)
                    replacement = value.flatMap { Unicode.Scalar($0).map { String(Character($0)) } }
                } else {
                    replacement = nil
                }
            }
            guard let replacement else {
                out.append(s[i]); i = s.index(after: i); continue
            }
            out += replacement
            i = s.index(after: semi)
        }
        return out
    }
}
