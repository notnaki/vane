import Foundation
import vane

/// `vane browse read`: Reader's extraction (`Reader.Node`, only `ReaderExtraction.allowed`
/// tags) as compact Markdown for an agent: headings, paragraphs, lists, quotes, code,
/// tables, and links as `[text](short url)`. Images are dropped. Pure, so tests reach it.
enum ControlMarkdown {
    static func render(title: String, nodes: [Reader.Node], page: URL?) -> String {
        let blocks = (title.isEmpty ? [] : ["# " + title]) + self.blocks(nodes, page)
        return blocks.joined(separator: "\n\n")
    }

    private static let blockTags: Set<String> = [
        "p", "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "blockquote", "pre", "hr", "table",
        "figure", "figcaption", "caption", "dl", "dt", "dd",
    ]

    private static func tag(_ node: Reader.Node) -> String { node.e?.lowercased() ?? "" }

    private static func hasBlock(_ nodes: [Reader.Node]) -> Bool {
        nodes.contains { blockTags.contains(tag($0)) || hasBlock($0.c ?? []) }
    }

    private static func blocks(_ nodes: [Reader.Node], _ page: URL?) -> [String] {
        var out: [String] = [], pending = ""
        func add(_ text: String) {
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { out.append(text) }
        }
        func flush() { add(pending); pending = "" }
        for node in nodes {
            let kids = node.c ?? []
            switch tag(node) {
            case let h where h.count == 2 && h.hasPrefix("h") && h.last!.isNumber:
                flush()
                let text = inline(kids, page).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { out.append(String(repeating: "#", count: Int(String(h.last!)) ?? 2) + " " + text) }
            case "p", "figcaption", "caption", "dt", "dd": flush(); add(inline(kids, page))
            case "ul", "ol": flush(); add(list(node, page, depth: 0).joined(separator: "\n"))
            case "blockquote":
                flush()
                add(blocks(kids, page).joined(separator: "\n\n").split(separator: "\n", omittingEmptySubsequences: false)
                    .map { "> " + $0 }.joined(separator: "\n"))
            case "pre": flush(); out.append("```\n" + plain(kids).trimmingCharacters(in: .newlines) + "\n```")
            case "hr": flush(); out.append("---")
            case "table": flush(); add(table(kids, page))
            default:
                if node.x == nil, hasBlock(kids) { flush(); out += blocks(kids, page) } else { pending += inline([node], page) }
            }
        }
        flush()
        return out
    }

    private static func inline(_ nodes: [Reader.Node], _ page: URL?) -> String {
        var out = ""
        for node in nodes {
            if let text = node.x { out += text.replacing(/\s+/, with: " "); continue }
            let kids = node.c ?? []
            let text = inline(kids, page).trimmingCharacters(in: .whitespaces)
            switch tag(node) {
            case "a":
                if let href = link(node.a?["href"], page), !text.isEmpty {
                    out += "[\(text)](\(ControlSnapshot.shortURL(href, page: page)))"
                } else { out += text }
            case "em", "i": out += text.isEmpty ? "" : "*\(text)*"
            case "strong", "b": out += text.isEmpty ? "" : "**\(text)**"
            case "code": out += text.isEmpty ? "" : "`\(text)`"
            case "br": out += "\n"
            case "img": break
            case let t where blockTags.contains(t) || t == "li": out += " " + text + " "
            default: out += inline(kids, page)
            }
        }
        return out
    }

    /// Code keeps its own spacing.
    private static func plain(_ nodes: [Reader.Node]) -> String {
        nodes.map { $0.x ?? (tag($0) == "br" ? "\n" : plain($0.c ?? [])) }.joined()
    }

    private static func list(_ node: Reader.Node, _ page: URL?, depth: Int) -> [String] {
        var lines: [String] = [], number = 1
        let ordered = tag(node) == "ol", indent = String(repeating: "  ", count: depth)
        for item in node.c ?? [] where tag(item) == "li" {
            let kids = item.c ?? []
            let nested = kids.filter { ["ul", "ol"].contains(tag($0)) }
            let text = inline(kids.filter { !["ul", "ol"].contains(tag($0)) }, page)
                .replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespaces)
            lines.append(indent + (ordered ? "\(number). " : "- ") + text)
            number += 1
            for sub in nested { lines += list(sub, page, depth: depth + 1) }
        }
        return lines
    }

    private static func table(_ nodes: [Reader.Node], _ page: URL?) -> String {
        func rows(_ nodes: [Reader.Node]) -> [Reader.Node] {
            nodes.flatMap { tag($0) == "tr" ? [$0] : ["thead", "tbody", "tfoot"].contains(tag($0)) ? rows($0.c ?? []) : [] }
        }
        let lines = rows(nodes).map { row in
            "| " + (row.c ?? []).filter { ["td", "th"].contains(tag($0)) }
                .map { inline($0.c ?? [], page).replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespaces) }
                .joined(separator: " | ") + " |"
        }
        guard let first = lines.first else { return "" }
        let columns = first.components(separatedBy: " | ").count
        return ([first, "|" + String(repeating: " --- |", count: columns)] + lines.dropFirst()).joined(separator: "\n")
    }

    /// Only web and mail links, made absolute against the page.
    private static func link(_ raw: String?, _ page: URL?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty,
              let url = URL(string: raw, relativeTo: page)?.absoluteURL,
              ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url.absoluteString
    }
}
