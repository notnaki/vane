import Foundation
import vane
import VaneCore

/// `vane browse read`: Reader's extraction (`Reader.Node`, only `ReaderExtraction.allowed`
/// tags) as compact Markdown for an agent: headings, paragraphs, lists, quotes, code,
/// tables, and links as `[text](short url)` (whole with `fullURLs`). Images are dropped.
/// Page text is escaped where it would otherwise read as Markdown structure: a line that
/// starts like a heading, list item, quote, emphasis or rule, a `|` in a table cell, a `]`
/// in link text, parentheses in a link's url, and backticks in code, so a page can't forge structure an agent trusts. Pure, so tests reach it.
/// All of it scalar by scalar (`.literal`), as Markdown reads it.
struct ControlMarkdown {
    let page: URL?
    let fullURLs: Bool

    static func render(title: String, nodes: [Reader.Node], page: URL?, fullURLs: Bool = false) -> String {
        let blocks = (title.isEmpty ? [] : [heading(title)]) + ControlMarkdown(page: page, fullURLs: fullURLs).blocks(nodes)
        return blocks.joined(separator: "\n\n").replacingOccurrences(of: emphasis, with: "*", options: .literal)
    }

    /// Stands for the `*` of emphasis this writes, until the end, so `escapeLines` escapes
    /// only the page's own `*`. Page text never carries it.
    static let emphasis = "\u{E000}"

    /// Page text in a line, with `[` and `\` escaped so it stays text.
    static func plainText(_ text: String) -> String {
        text.replacingOccurrences(of: emphasis, with: "", options: .literal)
            .replacingOccurrences(of: "\\", with: "\\\\", options: .literal)
            .replacingOccurrences(of: "[", with: "\\[", options: .literal)
    }

    /// The page's title, on one line whatever it holds.
    static func heading(_ title: String) -> String {
        "# " + plainText(title.replacing(/\s+/, with: " ")).trimmingCharacters(in: .whitespaces)
    }

    /// Code between fences one backtick longer than any run of backticks inside it.
    static func fence(_ code: String, inline: Bool) -> String {
        var longest = 0, run = 0
        for c in code.unicodeScalars { run = c == "`" ? run + 1 : 0; longest = max(longest, run) }
        let ticks = String(repeating: "`", count: inline ? longest + 1 : max(3, longest + 1))
        if !inline { return ticks + "\n" + code + "\n" + ticks }
        let pad = code.unicodeScalars.first == "`" || code.unicodeScalars.last == "`" ? " " : ""
        return ticks + pad + code + pad + ticks
    }

    /// A backslash before what would start a heading, list item, quote, numbered item, fence,
    /// emphasis or thematic break (`---`, `***`, `___`), or underline the line above (`===`).
    static func escapeLines(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
            let indent = line.prefix { $0 == " " }, body = line.dropFirst(indent.count), scalars = body.unicodeScalars
            if let first = scalars.first, "#->+*_=".unicodeScalars.contains(first)
                || scalars.starts(with: "```".unicodeScalars) || scalars.starts(with: "~~~".unicodeScalars) {
                return indent + "\\" + body
            }
            let digits = body.prefix { $0.isASCII && $0.isNumber }
            if !digits.isEmpty, let mark = body.dropFirst(digits.count).first, mark == "." || mark == ")" {
                return indent + digits + "\\" + body.dropFirst(digits.count)
            }
            return String(line)
        }.joined(separator: "\n")
    }

    private static let blockTags: Set<String> = [
        "p", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "blockquote", "pre", "hr", "table",
        "figure", "figcaption", "caption", "dl", "dt", "dd",
    ]

    private static func tag(_ node: Reader.Node) -> String { node.e?.lowercased() ?? "" }

    private static func hasBlock(_ nodes: [Reader.Node]) -> Bool {
        nodes.contains { blockTags.contains(tag($0)) || hasBlock($0.c ?? []) }
    }

    private func blocks(_ nodes: [Reader.Node]) -> [String] {
        var out: [String] = [], pending = ""
        func add(_ text: String) {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { out.append(Self.escapeLines(text)) }
        }
        func flush() { add(pending); pending = "" }
        for node in nodes {
            let kids = node.c ?? []
            switch Self.tag(node) {
            case let h where h.count == 2 && h.hasPrefix("h") && h.last!.isNumber:
                flush()
                // One line, whatever `<br>`s or newlines the page put in it.
                let text = inline(kids).replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespaces)
                if !text.isEmpty { out.append(String(repeating: "#", count: Int(String(h.last!)) ?? 2) + " " + text) }
            case "p", "figcaption", "caption", "dt", "dd": flush(); add(inline(kids))
            case "ul", "ol": flush(); out += [list(node, depth: 0).joined(separator: "\n")].filter { !$0.isEmpty }
            case "blockquote":
                flush()
                let quoted = blocks(kids).joined(separator: "\n\n")
                if !quoted.isEmpty {
                    out.append(quoted.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { "> " + $0 }.joined(separator: "\n"))
                }
            case "pre": flush(); out.append(Self.fence(plain(kids).trimmingCharacters(in: .newlines), inline: false))
            case "hr": flush(); out.append("---")
            case "table": flush(); out += [table(kids)].filter { !$0.isEmpty }
            default:
                if node.x == nil, Self.hasBlock(kids) { flush(); out += blocks(kids) } else { pending += inline([node]) }
            }
        }
        flush()
        return out
    }

    private func inline(_ nodes: [Reader.Node]) -> String {
        var out = ""
        for node in nodes {
            if let text = node.x { out += Self.plainText(text.replacing(/\s+/, with: " ")); continue }
            let kids = node.c ?? []
            let tag = Self.tag(node)
            let text = (tag == "code" ? plain(kids).replacing(/\s+/, with: " ") : inline(kids))
                .trimmingCharacters(in: .whitespaces)
            switch tag {
            case "a":
                if let href = link(node.a?["href"]), !text.isEmpty {
                    let label = text.replacingOccurrences(of: "]", with: "\\]", options: .literal)
                    // Parentheses would end or nest the destination early.
                    let destination = (fullURLs ? href : ControlSnapshot.shortURL(href, page: page))
                        .replacingOccurrences(of: "(", with: "%28", options: .literal).replacingOccurrences(of: ")", with: "%29", options: .literal)
                    out += "[\(label)](\(destination))"
                } else { out += text }
            case "em", "i": out += text.isEmpty ? "" : Self.emphasis + text + Self.emphasis
            case "strong", "b": out += text.isEmpty ? "" : Self.emphasis + Self.emphasis + text + Self.emphasis + Self.emphasis
            case "code": out += text.isEmpty ? "" : Self.fence(text, inline: true)
            case "br": out += "\n"
            case "img": break
            case let t where Self.blockTags.contains(t) || t == "li": out += " " + text + " "
            default: out += inline(kids)
            }
        }
        return out
    }

    /// Code keeps its own spacing.
    private func plain(_ nodes: [Reader.Node]) -> String {
        nodes.map { $0.x?.replacingOccurrences(of: Self.emphasis, with: "", options: .literal) ?? (Self.tag($0) == "br" ? "\n" : plain($0.c ?? [])) }.joined()
    }

    private func list(_ node: Reader.Node, depth: Int) -> [String] {
        var lines: [String] = [], number = 1
        let ordered = Self.tag(node) == "ol", indent = String(repeating: "  ", count: depth)
        for item in node.c ?? [] where Self.tag(item) == "li" {
            let kids = item.c ?? []
            let nested = kids.filter { ["ul", "ol"].contains(Self.tag($0)) }
            let text = inline(kids.filter { !["ul", "ol"].contains(Self.tag($0)) })
                .replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespaces)
            lines.append(indent + (ordered ? "\(number). " : "- ") + Self.escapeLines(text))
            number += 1
            for sub in nested { lines += list(sub, depth: depth + 1) }
        }
        return lines
    }

    private func table(_ nodes: [Reader.Node]) -> String {
        func rows(_ nodes: [Reader.Node]) -> [Reader.Node] {
            nodes.flatMap { Self.tag($0) == "tr" ? [$0] : ["thead", "tbody", "tfoot"].contains(Self.tag($0)) ? rows($0.c ?? []) : [] }
        }
        let lines = rows(nodes).map { row in
            "| " + (row.c ?? []).filter { ["td", "th"].contains(Self.tag($0)) }
                .map { inline($0.c ?? []).replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespaces)
                    .replacingOccurrences(of: "|", with: "\\|", options: .literal) }
                .joined(separator: " | ") + " |"
        }
        guard let first = lines.first else { return "" }
        let columns = first.components(separatedBy: " | ").count
        return ([first, "|" + String(repeating: " --- |", count: columns)] + lines.dropFirst()).joined(separator: "\n")
    }

    /// Only web and mail links, made absolute against the page.
    private func link(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let url = URL(page: raw, relativeTo: page),
              ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return ControlSnapshot.safeURL(url.absoluteString)
    }
}
