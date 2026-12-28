import Foundation
import CryptoKit
import ImageIO

package enum ReadingQueueFailure: LocalizedError {
    case privateBrowsing, unsupported, staleCapture, missing, futureVersion, tooLarge
    case invalid(String), storage(String)
    package var errorDescription: String? {
        switch self {
        case .privateBrowsing: "Offline saving is unavailable in private browsing."
        case .unsupported: "No readable article was found on this page. Try an article page rather than a PDF, app, or sign-in screen."
        case .staleCapture: "The page or profile changed before saving finished. Try saving again."
        case .missing: "This saved article no longer exists."
        case .futureVersion: "This saved article needs a newer version of Vane."
        case .tooLarge: "This article exceeds the offline queue limits. Use a smaller article or remove saved articles and try again."
        case .invalid(let reason), .storage(let reason): reason
        }
    }
}

package struct ReadingArticle: Codable, Sendable, Identifiable, Equatable {
    package struct Node: Codable, Sendable, Equatable {
        package var x: String?; package var e: String?; package var a: [String: String]?; package var c: [Node]?
        /// How a list is numbered and cells are merged, and under "tag" the element `e` stands in
        /// for: a formula's, a table's caption. Apart from `a` and `e`, where a version from before
        /// them refuses the article, and with it everything else iCloud sends. Reader picks what it draws.
        package var r: [String: String]?
        package init(x: String? = nil, e: String? = nil, a: [String: String]? = nil, c: [Node]? = nil, r: [String: String]? = nil) {
            self.x = x; self.e = e; self.a = a; self.c = c; self.r = r
        }
    }
    package struct Resource: Codable, Sendable, Equatable {
        package var name: String; package var byteCount: Int; package var digest: String
        package var pixelWidth: Int; package var pixelHeight: Int
        package init(name: String, byteCount: Int, digest: String, pixelWidth: Int, pixelHeight: Int) {
            self.name = name; self.byteCount = byteCount; self.digest = digest; self.pixelWidth = pixelWidth; self.pixelHeight = pixelHeight
        }
    }
    var version = 1
    package var id = UUID()
    package var profileID: UUID
    package var title: String
    package var sourceURL: String
    package var capturedAt = Date.now
    package var isRead = false
    package var byline = ""
    package var nodes: [Node]
    package var resources: [Resource] = []
    package var missingImages = 0
    // Absent on existing archives, where both halves are present. A child-only sync
    // creates an opaque placeholder without accidentally exporting the other category.
    package var hasQueueMetadata: Bool?
    package var hasOfflineContent: Bool?
    // The memberwise initializer, written out so VaneReader can call it.
    package init(version: Int = 1, id: UUID = UUID(), profileID: UUID, title: String, sourceURL: String, capturedAt: Date = .now,
                 isRead: Bool = false, byline: String = "", nodes: [Node], resources: [Resource] = [], missingImages: Int = 0,
                 hasQueueMetadata: Bool? = nil, hasOfflineContent: Bool? = nil) {
        self.version = version; self.id = id; self.profileID = profileID; self.title = title; self.sourceURL = sourceURL
        self.capturedAt = capturedAt; self.isRead = isRead; self.byline = byline; self.nodes = nodes; self.resources = resources
        self.missingImages = missingImages; self.hasQueueMetadata = hasQueueMetadata; self.hasOfflineContent = hasOfflineContent
    }
}

// An extension, so the struct keeps its memberwise initializer for vane's own callers.
extension ReadingArticle {
    package init(id: UUID, profileID: UUID, title: String, sourceURL: String, capturedAt: Date, nodes: [Node]) {
        self.init(id: id, profileID: profileID, title: title, sourceURL: sourceURL, capturedAt: capturedAt, nodes: nodes, resources: [])
    }
}

package struct ReadingQueueCandidate: Sendable {
    package var article: ReadingArticle
    package var images: [String: Data]
    package init(article: ReadingArticle, images: [String: Data]) { self.article = article; self.images = images }
}

package enum ReadingArticleCodec {
    package static let recordLimit = 4 * 1024 * 1024
    static let textLimit = 2 * 1024 * 1024
    package static let snapshotLimit = 20 * 1024 * 1024
    package static let imageLimit = 5 * 1024 * 1024
    static let articleLimit = 1_000
    package static let tags: Set<String> = ["p", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "pre", "code", "ul", "ol", "li", "figure", "figcaption", "img", "a", "em", "strong", "b", "i", "br", "hr", "sup", "sub", "dl", "dt", "dd", "table", "thead", "tbody", "tfoot", "tr", "th", "td"]
    package static func webURL(_ value: String) -> URL? {
        guard value.utf8.count <= 16_384, let url = URL(string: value),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }
    /// What a saved link may lead to. A copy with any other link is refused whole.
    package static func isLink(_ value: String) -> Bool {
        webURL(value) != nil || (value.utf8.count <= 16_384 && URL(string: value)?.scheme == "mailto" && !value.contains("\n"))
    }
    static func resourceName(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, ["png", "jpg"].contains(String(parts[1])),
              let id = UUID(uuidString: String(parts[0])) else { return false }
        return String(parts[0]) == id.uuidString.lowercased()
    }
    package static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    static func encode(_ article: ReadingArticle) throws -> Data {
        try validateRecord(article)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(article)
        guard data.count <= recordLimit else { throw ReadingQueueFailure.tooLarge }
        return data
    }
    static func decode(_ data: Data, profileID: UUID, articleID: UUID) throws -> ReadingArticle {
        guard data.count <= recordLimit else { throw ReadingQueueFailure.tooLarge }
        // Reject excessively nested JSON before JSONDecoder constructs a recursive tree.
        var depth = 0, quoted = false, escaped = false
        for byte in data {
            if quoted {
                if escaped { escaped = false }
                else if byte == 92 { escaped = true }
                else if byte == 34 { quoted = false }
            } else if byte == 34 { quoted = true }
            else if byte == 123 || byte == 91 { depth += 1; if depth > 140 { throw ReadingQueueFailure.tooLarge } }
            else if byte == 125 || byte == 93 { depth -= 1 }
        }
        let article = try JSONDecoder().decode(ReadingArticle.self, from: data)
        guard article.profileID == profileID, article.id == articleID else { throw ReadingQueueFailure.invalid("The article belongs to another profile or entry.") }
        try validateRecord(article)
        return article
    }
    package static func validateRecord(_ article: ReadingArticle) throws {
        guard article.version == 1 else { throw ReadingQueueFailure.futureVersion }
        guard article.profileID != Profile.incognito.id, webURL(article.sourceURL) != nil,
              !article.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              article.title.utf8.count <= 16_384, article.byline.utf8.count <= 16_384,
              article.capturedAt.timeIntervalSince1970.isFinite,
              (0...20).contains(article.missingImages), article.resources.count <= 20,
              Set(article.resources.map(\.name)).count == article.resources.count else { throw ReadingQueueFailure.invalid("Invalid saved article metadata.") }
        for resource in article.resources {
            guard resourceName(resource.name), (1...imageLimit).contains(resource.byteCount),
                  resource.digest.count == 64, resource.digest.allSatisfy({ $0.isHexDigit }),
                  resource.pixelWidth > 0, resource.pixelHeight > 0,
                  resource.pixelWidth <= 40_000_000 / resource.pixelHeight else { throw ReadingQueueFailure.invalid("Invalid saved image metadata.") }
        }
        let images = Set(article.resources.map { "images/" + $0.name })
        var referenced = Set<String>(), stack = article.nodes.map { ($0, 1) }, count = 0, textBytes = 0
        while let (node, depth) = stack.popLast() {
            count += 1
            guard depth <= 64, count <= 50_000 else { throw ReadingQueueFailure.tooLarge }
            if let text = node.x {
                guard node.e == nil, node.a == nil, node.c == nil else { throw ReadingQueueFailure.invalid("Invalid article text node.") }
                textBytes += text.utf8.count
                guard textBytes <= textLimit else { throw ReadingQueueFailure.tooLarge }
                continue
            }
            guard let tag = node.e, tags.contains(tag) else { throw ReadingQueueFailure.invalid("Unsupported saved article markup.") }
            for (key, value) in node.a ?? [:] {
                guard value.utf8.count <= 16_384 else { throw ReadingQueueFailure.tooLarge }
                if tag == "img", key == "src" { guard images.contains(value) else { throw ReadingQueueFailure.invalid("A saved image is missing.") }; referenced.insert(value) }
                else if tag == "img", key == "alt" { continue }
                else if tag == "a", key == "href" {
                    guard isLink(value) else { throw ReadingQueueFailure.invalid("Invalid article link.") }
                } else { throw ReadingQueueFailure.invalid("Unsupported saved article attribute.") }
            }
            if tag == "img" { guard node.a?["src"] != nil, node.c?.isEmpty != false else { throw ReadingQueueFailure.invalid("Invalid image node.") } }
            stack += (node.c ?? []).map { ($0, depth + 1) }
        }
        guard referenced == images, !plainText(article).isEmpty else { throw ReadingQueueFailure.invalid("The saved article has no readable text or contains unused images.") }
    }
    package static func validate(_ candidate: ReadingQueueCandidate) throws {
        let record = try encode(candidate.article)
        guard Set(candidate.images.keys) == Set(candidate.article.resources.map(\.name)) else { throw ReadingQueueFailure.invalid("Saved image files do not match the article.") }
        var remaining = snapshotLimit - record.count
        for resource in candidate.article.resources {
            guard let data = candidate.images[resource.name], data.count == resource.byteCount,
                  data.count <= remaining, digest(data) == resource.digest,
                  let size = rasterSize(data), size.0 == resource.pixelWidth, size.1 == resource.pixelHeight else { throw ReadingQueueFailure.invalid("A saved image is damaged or too large.") }
            remaining -= data.count
        }
    }
    static func rasterSize(_ data: Data) -> (Int, Int)? {
        guard data.count <= imageLimit, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?, ["public.png", "public.jpeg"].contains(type),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 40_000_000 / height,
              CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary) != nil else { return nil }
        return (width, height)
    }
    static func plainText(_ article: ReadingArticle) -> String {
        var parts: [String] = [], stack = article.nodes.reversed().map { $0 }
        while let node = stack.popLast() {
            if let text = node.x { parts.append(text) }
            if let children = node.c { stack += children.reversed() }
            if ["p", "li", "br", "td", "th"].contains(node.e ?? "") { parts.append(" ") }
        }
        return parts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func matches(_ article: ReadingArticle, query: String) -> Bool {
        // Each word somewhere, in any order, as `Library.matches` has it.
        let words = query.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let fields = [article.title, article.sourceURL, article.byline, plainText(article)]
        return words.allSatisfy { word in
            fields.contains { $0.range(of: word, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }
}
