import Foundation
import vane
import VaneCore

/// Feed folders: an RSS or Atom feed's newest entries as rows. Everything here that does not
/// touch the network is pure, so `selfcheck` proves it with inline fixtures.
///
/// ponytail: Foundation's `XMLParser` and a tag scan for discovery, no feed or HTML library.
/// A row needs a link, a title and a date; discovery needs one `<link rel=alternate>`.
package enum Feeds {
    package struct Entry: Equatable, Sendable {
        package let url: String
        package let title: String
        package let date: Date?

        package init(url: String, title: String, date: Date?) {
            self.url = url
            self.title = title
            self.date = date
        }
    }

    package struct Parsed: Equatable, Sendable {
        /// The feed's own title: the folder's default name and each row's subtitle.
        package let title: String
        /// The site the feed belongs to, when it says.
        package let site: String?
        package let entries: [Entry]

        package init(title: String, site: String?, entries: [Entry]) {
            self.title = title
            self.site = site
            self.entries = entries
        }
    }

    /// How many entries a feed folder holds. A feed is a stream; past this it's an archive.
    package static let cap = 25
    /// How much of a feed or a page is read. A long-running podcast's feed goes on for many times
    /// this, its newest episodes first.
    package static let maxBytes = 5_000_000

    /// The url, if it's somewhere a tab may go: http(s) with a host. A row is a tab, so never
    /// `javascript:`, `file:` or `vane:`.
    package static func web(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(page: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host?.isEmpty == false else { return nil }
        // As a tab will store it: `URL(page:)` percent-encodes what the feed did not, and the
        // reconcile matches rows by the tab's url string.
        return url.absoluteString
    }

    /// RSS 2.0, RSS 1.0 (RDF) or Atom, or nil when the body is none of those (an HTML page,
    /// say, or a feed too broken to parse — a half-read feed would read as entries gone). One cut
    /// at `maxBytes` ends mid-entry: the entries before it are whole.
    /// `base` is where it came from: a feed may name its pages relative to itself.
    package static func parse(_ data: Data, base: URL? = nil) -> Parsed? {
        let reader = Reader()
        reader.bases = [base]
        // A blank line before `<?xml`, which many WordPress sites send, is an error to the parser.
        let parser = XMLParser(data: Data(data.drop { isSpace($0) }))
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = reader
        guard parser.parse() || data.count >= maxBytes && !reader.raws.isEmpty, reader.isFeed else { return nil }
        return reader.result()
    }

    /// The feed an HTML page advertises: its first `<link rel="alternate">` of an RSS or Atom
    /// type, resolved against the page, web schemes only.
    package static func discover(_ html: Data, base: URL) -> URL? {
        guard let text = String(data: html.prefix(maxBytes), encoding: .utf8)
                ?? String(data: html.prefix(maxBytes), encoding: .isoLatin1) else { return nil }
        for attrs in links(text) {
            let rel = attrs["rel"]?.lowercased().split(separator: " ") ?? []
            let type = attrs["type"]?.lowercased() ?? ""
            guard rel.contains("alternate"),
                  type == "application/rss+xml" || type == "application/atom+xml",
                  let href = attrs["href"]?.replacingOccurrences(of: "&amp;", with: "&"),
                  let url = URL(page: href, relativeTo: base),
                  web(url.absoluteString) != nil else { continue }
            return url
        }
        return nil
    }

    /// The attributes of each `<link …>` in `html`, names in lowercase. One pass over the bytes.
    package static func links(_ html: String) -> [[String: String]] {
        let bytes = Array(html.utf8), name = Array("link".utf8)
        var found: [[String: String]] = []
        var at = 0
        while let open = bytes[at...].firstIndex(of: UInt8(ascii: "<")) {
            at = open + 1
            let end = at + name.count
            guard end < bytes.count, zip(bytes[at..<end], name).allSatisfy({ $0 | 0x20 == $1 }),
                  !isWord(bytes[end]) else { continue }
            guard let close = bytes[end...].firstIndex(of: UInt8(ascii: ">")) else { break }
            found.append(attributes(bytes[end..<close]))
            at = close + 1
        }
        return found
    }

    private static func isLetter(_ byte: UInt8) -> Bool { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20) }
    private static func isWord(_ byte: UInt8) -> Bool {
        isLetter(byte) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "_") || byte >= 0x80
    }
    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }

    /// `name=value` pairs, the value in either quotes or none.
    private static func attributes(_ tag: ArraySlice<UInt8>) -> [String: String] {
        let quotes = [UInt8(ascii: "\""), UInt8(ascii: "'")]
        var attrs: [String: String] = [:]
        var rest = tag
        while let start = rest.firstIndex(where: { isLetter($0) || $0 == UInt8(ascii: "-") }) {
            rest = rest[start...]
            let key = rest.prefix { isLetter($0) || $0 == UInt8(ascii: "-") }
            rest = rest[key.endIndex...].drop { isSpace($0) }
            guard rest.first == UInt8(ascii: "=") else { continue }
            rest = rest.dropFirst().drop { isSpace($0) }
            let value: ArraySlice<UInt8>
            if let quote = rest.first, quotes.contains(quote) {
                rest = rest.dropFirst()
                guard let end = rest.firstIndex(of: quote) else { continue }
                value = rest[..<end]
                rest = rest[(end + 1)...]
            } else {
                value = rest.prefix { !isSpace($0) && !quotes.contains($0) }
                guard !value.isEmpty else { continue }
                rest = rest[value.endIndex...]
            }
            attrs[String(decoding: key, as: UTF8.self).lowercased()] = String(decoding: value, as: UTF8.self)
        }
        return attrs
    }

    /// What the folder shows: one entry per url, newest first when every entry has a date
    /// (feeds are usually in that order already, but not all), the feed's order otherwise.
    package static func newest(_ parsed: Parsed, cap: Int = Feeds.cap) -> [Entry] {
        var seen = Set<String>()
        var entries = parsed.entries.filter { seen.insert($0.url).inserted }
        if entries.allSatisfy({ $0.date != nil }) {
            entries = entries.enumerated().sorted {
                ($0.element.date!, -$0.offset) > ($1.element.date!, -$1.offset)
            }.map(\.element)
        }
        return Array(entries.prefix(cap))
    }

    // MARK: The wire

    /// `http:` asked for as `https:`. The app's App Transport Security allows plain http only
    /// to web content, not to `URLSession`, and most sites serve both anyway.
    package static func secure(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == "http",
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.scheme = "https"
        return parts.url ?? url
    }

    /// What the feed sheet says when an address will not make a folder.
    package static func problem(creating trouble: GitHub.Trouble) -> String {
        switch trouble {
        case .badQuery: "No feed found at that address."
        case .refused(let code): "That address answered \(code)."
        default: "Could not reach that address."
        }
    }

    /// Follows redirects only to web schemes.
    private final class Redirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection
                        response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            // To http as https, as `get` asks. Back where it came from is a loop: the reply
            // stays the redirect.
            guard let url = request.url, web(url.absoluteString) != nil, secure(url) != response.url else { return nil }
            var request = request
            request.url = secure(url)
            return request
        }
    }

    /// GET a feed or page: an ephemeral session with no cookies, no credentials and no shared
    /// cache, so a feed folder tells the site nothing about who is reading it. Stops at
    /// `maxBytes`. Returns the body and the url it finally came from.
    package static func get(_ url: URL, profileID: UUID) async -> Result<(Data, URL), GitHub.Trouble> {
        guard web(url.absoluteString) != nil else { return .failure(.badQuery) }
        let url = secure(url)
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.useProxies(of: profileID)
        // Request timeouts reset with every byte; a feed that drips forever would keep the
        // folder busy, refusing even Refresh, until relaunch.
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: Redirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("Vane", forHTTPHeaderField: "User-Agent")
        request.setValue("application/rss+xml, application/atom+xml, application/xml;q=0.9, text/html;q=0.8, */*;q=0.5",
                         forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { return .failure(.offline) }
            guard (200..<300).contains(http.statusCode) else { return .failure(.refused(http.statusCode)) }
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count == maxBytes { break }
            }
            return .success((data, http.url ?? url))
        } catch {
            return .failure(.offline)
        }
    }

    /// A feed folder's refresh: the feed, parsed. A body that is not a feed is `.badQuery`.
    package static func fetch(_ url: URL, profileID: UUID) async -> Result<Parsed, GitHub.Trouble> {
        switch await get(url, profileID: profileID) {
        case .failure(let trouble): return .failure(trouble)
        case .success(let (data, final)): return parse(data, base: final).map { .success($0) } ?? .failure(.badQuery)
        }
    }

    /// What the user typed, made into a feed: the address itself if it is one, else the feed
    /// its page advertises. `https://` is assumed when no scheme is given.
    package static func resolve(_ raw: String, profileID: UUID) async -> Result<(FeedSource, Parsed), GitHub.Trouble> {
        let typed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: typed.contains("://") ? typed : "https://" + typed) else {
            return .failure(.badQuery)
        }
        switch await get(url, profileID: profileID) {
        case .failure(let trouble): return .failure(trouble)
        case .success(let (data, final)):
            if let parsed = parse(data, base: final) { return .success((source(final, parsed), parsed)) }
            guard let found = discover(data, base: final) else { return .failure(.badQuery) }
            switch await get(found, profileID: profileID) {
            case .failure(let trouble): return .failure(trouble)
            case .success(let (data, final)):
                guard let parsed = parse(data, base: final) else { return .failure(.badQuery) }
                return .success((source(final, parsed), parsed))
            }
        }
    }

    private static func source(_ url: URL, _ parsed: Parsed) -> FeedSource {
        let name = parsed.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return FeedSource(url: url.absoluteString,
                          site: name.isEmpty ? (url.host ?? url.absoluteString) : name)
    }

    /// How much of a title is read. Far past any real one, markup included.
    package static let titleCap = 10_000
    /// How much of a post's text stands in for a title it does not have.
    static let summaryCap = 200

    /// A title as text. Feeds escape titles once, twice, or put HTML in a CDATA block; a
    /// sidebar row shows none of that.
    package static func plain(_ raw: String) -> String {
        var kept = String.UnicodeScalarView(), rest = raw.unicodeScalars.prefix(titleCap)
        while let open = rest.firstIndex(of: "<"), let close = rest[open...].firstIndex(of: ">") {
            kept.append(contentsOf: rest[..<open])
            rest = rest[rest.index(after: close)...]
        }
        kept.append(contentsOf: rest)
        var text = String(kept)
        for _ in 0..<2 { text = unescape(text) }      // `&amp;amp;` is escaped twice
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
                     "hellip": "\u{2026}", "mdash": "\u{2014}", "ndash": "\u{2013}",
                     "lsquo": "\u{2018}", "rsquo": "\u{2019}", "ldquo": "\u{201C}", "rdquo": "\u{201D}"]
        return text.replacing(/&(#[xX][0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);/) { m in
            let body = String(m.1)
            if body.hasPrefix("#") {
                let hex = body.dropFirst().first.map { $0 == "x" || $0 == "X" } ?? false
                let digits = body.dropFirst(hex ? 2 : 1)
                return UInt32(digits, radix: hex ? 16 : 10).flatMap(Unicode.Scalar.init).map { String(Character($0)) }
                    ?? String(m.0)
            }
            return named[body] ?? String(m.0)
        }
    }

    // MARK: Dates

    package static func date(_ raw: String) -> Date? {
        // Joined up: Science breaks its dates over three lines.
        var s = raw.filter { !$0.isWhitespace }
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        // `dc:date` and Atom allow a bare day (W3CDTF): midnight UTC, as the feed gave no time.
        iso.formatOptions = [.withFullDate]
        if s.count == 10, let d = iso.date(from: s) { return d }
        s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        // `yy`, not `yyyy`: RFC 822 dates may carry a two-digit year ("02 Dec 24"); `yy` reads both.
        for format in ["EEE, dd MMM yy HH:mm:ss zzz", "dd MMM yy HH:mm:ss zzz",
                       "EEE, dd MMM yy HH:mm zzz", "EEE, dd MMM yy HH:mm:ss Z", "yyyy-MM-dd'T'HH:mmXXXXX"] {
            f.dateFormat = format
            if let d = f.date(from: s) { return d }
        }
        return nil
    }

    // MARK: The reader

    private final class Reader: NSObject, XMLParserDelegate {
        struct Raw {
            var title = "", summary = "", link = "", alternate: String?, guid = "", guidIsLink = true
            var enclosure: String?, picture = false, date: String?
        }
        var isFeed = false
        var title: String?
        var site: String?
        var raws: [Raw] = []
        private var current: Raw?
        private var text = ""
        private var depth = 0
        /// How deep the entry being read sits: only its own elements count.
        private var entryDepth = 0
        /// The address relative links count from, one per open element (`xml:base`).
        var bases: [URL?] = [nil]
        /// Inside an Atom entry's `<source>`: the feed it was copied from, not the entry.
        private var inSource = false
        /// Inside a `<title>`: how deep it sits.
        private var titleDepth: Int?

        private func resolve(_ link: String) -> String {
            guard !link.isEmpty, URL(page: link)?.scheme == nil, let base = bases.last ?? nil else { return link }
            return URL(page: link, relativeTo: base)?.absoluteString ?? link
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            depth += 1
            if depth == 1 { isFeed = name == "rss" || name == "feed" || name.hasSuffix("RDF") }
            // Atom's xhtml titles are marked up: their words are all of the text in them.
            if titleDepth == nil { text = "" }
            if name == "title", titleDepth == nil { titleDepth = depth }
            let base = bases.last ?? nil
            bases.append(attributes["xml:base"].flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } ?? base)
            if inSource || titleDepth.map({ depth > $0 }) == true { return }
            switch name {
            case "item", "entry": current = Raw(); entryDepth = depth
            case "source" where current != nil: inSource = true
            case "link" where attributes["href"] != nil:
                // Atom: the alternate link (or a rel-less one) is the page.
                let rel = attributes["rel"] ?? "alternate"
                guard rel == "alternate", let href = attributes["href"].map(resolve) else { break }
                if current != nil { if current?.alternate == nil { current?.alternate = href } }
                else if site == nil { site = href }
            case "guid": current?.guidIsLink = attributes["isPermaLink"] != "false"
            case "enclosure":
                guard let url = attributes["url"] else { break }
                current?.enclosure = resolve(url)
                current?.picture = attributes["type"]?.lowercased().hasPrefix("image/") == true
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

        func parser(_ parser: XMLParser, foundCDATA block: Data) {
            text += String(data: block, encoding: .utf8) ?? ""
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
                    qualifiedName: String?) {
            depth -= 1
            if let titleDepth {
                guard depth < titleDepth else { bases.removeLast(); return }
                self.titleDepth = nil
            }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = ""
            defer { bases.removeLast() }
            if inSource { inSource = name != "source"; return }
            if current != nil {
                switch name {
                case "item", "entry": raws.append(current!); current = nil
                // Google's blog puts each author's job in a `<title>` inside `<author>`.
                case _ where depth != entryDepth: break
                case "title": current?.title = value
                case "description": current?.summary = value
                case "link" where !value.isEmpty: current?.link = resolve(value)
                case "guid": current?.guid = value
                // When it came out, not when it was last touched: WordPress writes `updated` first.
                case "pubDate" where !value.isEmpty, "published" where !value.isEmpty: current?.date = value
                case "updated", "dc:date":
                    if current?.date == nil { current?.date = value }
                default: break
                }
            } else {
                switch name {
                case "title" where title == nil: title = value
                case "link" where site == nil && !value.isEmpty: site = resolve(value)
                default: break
                }
            }
        }

        func result() -> Parsed {
            // An entry's page, then a permalink guid. Podcasts point every item at the show's
            // page: an entry whose page is the site's, or another entry's, is its file instead,
            // unless that is only the picture of an article listed twice, under one title.
            let pages = raws.map { $0.alternate ?? ($0.link.isEmpty ? nil : $0.link)
                ?? ($0.guidIsLink && !$0.guid.isEmpty ? $0.guid : nil) }
            var counts: [String: Int] = [:], titles: [String: Set<String>] = [:]
            for (raw, page) in zip(raws, pages) {
                guard let page else { continue }
                counts[page, default: 0] += 1
                titles[page, default: []].insert([raw.title, raw.summary, raw.enclosure ?? ""].first { !$0.isEmpty } ?? "")
            }
            let entries: [Entry] = zip(raws, pages).compactMap { raw, page in
                var url = page
                if let enclosure = raw.enclosure,
                   page == nil || page == site || (raw.picture ? titles[page!, default: []].count : counts[page!, default: 0]) > 1 {
                    url = enclosure
                }
                guard let url, let web = Feeds.web(url) else { return nil }
                var title = Feeds.plain(raw.title)
                // Mastodon and Bluesky posts have no title, only their text.
                if title.isEmpty { title = String(Feeds.plain(raw.summary).prefix(Feeds.summaryCap)) }
                return Entry(url: web, title: title.isEmpty ? web : title,
                             date: raw.date.flatMap(Feeds.date))
            }
            return Parsed(title: title ?? "", site: site.flatMap(Feeds.web), entries: entries)
        }
    }
}
