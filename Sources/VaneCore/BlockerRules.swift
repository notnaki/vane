import Foundation

// The pure EasyList → WKContentRuleList JSON converter and the built-in list, with no
// AppKit or WebKit, so the iPhone app compiles this file unchanged (see iOS/project.yml).

// MARK: - The rule shape WebKit compiles

/// One content-blocker rule, in WebKit's own vocabulary. Encodable so the JSON is
/// generated rather than string-built — a hand-built rule with a stray comma fails the
/// whole compile, and a failed compile means no blocking at all.
///
/// Declaration order is the encoding order, so the same filter text always produces the
/// same bytes. That matters: the JSON's hash is the compile-cache identifier.
public struct BlockRule: Codable, Equatable {
    public struct Trigger: Codable, Equatable {
        public var urlFilter: String
        public var urlFilterIsCaseSensitive: Bool?
        public var ifDomain: [String]?
        public var unlessDomain: [String]?
        public var resourceType: [String]?
        public var loadType: [String]?
        public var ifTopURL: [String]?
        /// Only read, from rules an older version saved: `child-document` says the same.
        public var loadContext: [String]?
        public init(urlFilter: String, urlFilterIsCaseSensitive: Bool? = nil, ifDomain: [String]? = nil, unlessDomain: [String]? = nil, resourceType: [String]? = nil, loadType: [String]? = nil, ifTopURL: [String]? = nil) {
            self.urlFilter = urlFilter; self.urlFilterIsCaseSensitive = urlFilterIsCaseSensitive; self.ifDomain = ifDomain; self.unlessDomain = unlessDomain; self.resourceType = resourceType; self.loadType = loadType; self.ifTopURL = ifTopURL
        }

        public enum CodingKeys: String, CodingKey {
            case urlFilter     = "url-filter"
            case urlFilterIsCaseSensitive = "url-filter-is-case-sensitive"
            case ifDomain      = "if-domain"
            case unlessDomain  = "unless-domain"
            case resourceType  = "resource-type"
            case loadType      = "load-type"
            case ifTopURL      = "if-top-url"
            case loadContext   = "load-context"
        }
    }

    public struct Action: Codable, Equatable {
        public var type: String
        public var selector: String?
        public init(type: String, selector: String? = nil) {
            self.type = type; self.selector = selector
        }
    }

    public var trigger: Trigger
    public var action: Action
    public init(trigger: Trigger, action: Action) {
        self.trigger = trigger; self.action = action
    }

    public var isException: Bool { action.type == "ignore-previous-rules" }

    /// Every WebKit resource type except `top-document`, the page being opened, and `popup`: a
    /// filter covers windows a page opens only when it says so.
    public static let allButThePage = ["child-document", "image", "style-sheet", "script", "font", "media",
                                       "raw", "svg-document", "csp-report"]
}

/// `example.com#@#.banner`: `.banner` stays on that site. No hosts: it stays everywhere.
private struct HidingException {
    let line: String, number: Int, source: Int, hosts: [String]?, selector: String

    init?(_ line: String, hosts: ([Substring]) -> (yes: [String]?, no: [String]?)?, number: Int, source: Int) {
        guard let hash = line.range(of: "#@#"),
              let domains = hosts(line[..<hash.lowerBound].split(separator: ",", omittingEmptySubsequences: false)),
              domains.no == nil else { return nil }
        selector = line[hash.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !selector.isEmpty, !selector.hasPrefix("+js("), !selector.hasSuffix("$badfilter") else { return nil }
        self.line = line; self.number = number; self.source = source; self.hosts = domains.yes
    }
}

/// What `@@||site.example^` leaves alone on that site's pages, by its option.
private enum OpenPart {
    /// `$generichide`: elements hidden on every site. `$elemhide`: every hidden element. `$document`: all of it.
    case genericHiding, hiding, everything
}

/// The EasyList converter, shared with the iOS app. Each app's `Blocker` adopts this, so
/// calls read `Blocker.convert(…)` on both; the methods are statically dispatched.
public protocol BlockerRuleConverting {}

extension BlockerRuleConverting {
    /// FNV-1a. `hashValue` is seeded per process, which would miss the cache every launch.
    public nonisolated static func hash(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        return String(h, radix: 36)
    }

    // MARK: - EasyList → content-rule-list JSON

    /// Supported: `||domain^` host anchors, `|` start/end anchors, `*` wildcards,
    /// `@@` exceptions, `$third-party` / `$~third-party`, the resource-type options
    /// (`script`, `image`, `stylesheet`, `document`, `subdocument`, `font`, `media`,
    /// `xmlhttprequest`, `websocket`, `ping`, `popup`), positive-only or negative-only `$domain` restrictions, and
    /// `domains##selector` cosmetic rules, `$match-case`, `$all`, and exact resource exclusions.
    ///
    /// Also supports a conservative ASCII regex subset and exact network `$badfilter`.
    /// `##+js(…)` scriptlets go to `Scriptlets` (a page script, not a WebKit rule) and count
    /// as rules when the library has them, as does a `:style(overflow: …)` that lets a page scroll.
    /// `domains#@#selector` takes its sites out of the `##selector` rules, in every source.
    /// `$important` blocks are read as plain ones (see `importantRule`), and `@@||site^` with
    /// `$generichide`, `$elemhide` or `$document` leaves that site's pages alone.
    /// Skipped and counted: other regex constructs, `#?#` / `#$#` cosmetic variants, a `#@#`
    /// for one subdomain of a site another rule names,
    /// unknown scriptlets, procedural selectors, aggregated resource exclusions,
    /// `$redirect`, `$csp`, `$removeparam`, non-ASCII patterns, and anything with an
    /// option this does not know — an unknown option can invert a rule's meaning, so an
    /// unrecognised one drops the whole line.
    public nonisolated static func convert(_ text: String, excludingHosts: [String] = []) -> BlockerConversion {
        convertSources([text], excludingHosts: excludingHosts)
    }

    /// Admission before allocating line arrays/rules. Reject the whole candidate so a
    /// limit never silently drops part of an installed blocking policy.
    public nonisolated static func convertBoundedSources(_ texts: [String]) throws -> BlockerConversion {
        try validateSourceBounds(texts)
        return convertSources(texts)
    }

    public nonisolated static func validateSourceBounds(_ texts: [String]) throws {
        var bytes = 0
        var lines = 0
        for text in texts {
            bytes += text.utf8.count
            guard bytes <= 64 * 1024 * 1024 else { throw BlockerFiles.Failure("Combined filter lists exceed the 64 MB limit. Previous rules remain active.") }
            var lineLength = 0
            var previousWasCR = false
            for byte in text.utf8 {
                if byte == 10 || byte == 13 {
                    if byte != 10 || !previousWasCR { lines += 1 }
                    previousWasCR = byte == 13
                    lineLength = 0
                    guard lines <= 1_000_000 else { throw BlockerFiles.Failure("Combined filter lists exceed the one million line limit. Previous rules remain active.") }
                } else {
                    previousWasCR = false
                    lineLength += 1
                    guard lineLength <= 64 * 1024 else { throw BlockerFiles.Failure("A filter rule exceeds the 64 KB line limit. Previous rules remain active.") }
                }
            }
            lines += 1
        }
        guard lines <= 1_000_000 else { throw BlockerFiles.Failure("Combined filter lists exceed the one million line limit. Previous rules remain active.") }
    }

    public nonisolated static func convertSources(_ texts: [String], excludingHosts: [String] = []) -> BlockerConversion {
        // Preprocess across all sources, but never execute unsupported conditional
        // branches. A badfilter removes one filter identity, not every rule matching
        // that URL (which an ignore-previous-rules action would incorrectly do).
        var disabled = Set<String>(), disabledPatterns = Set<String>()
        for text in texts where mentions("badfilter", in: text) {
            var depth = 0
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("!#if") { depth += 1; continue }
                if line.hasPrefix("!#endif") { depth = max(0, depth - 1); continue }
                if depth == 0, let target = badfilterTarget(line) {
                    disabled.insert(networkIdentity(target))
                    disabledPatterns.insert(networkPattern(target).lowercased())
                }
            }
        }
        var rules: [BlockRule] = []
        var report = BlockerReport()
        var scriptlets = Scriptlets.Table()
        var kept: [HidingException] = []
        var openSites: [OpenPart: [String]] = [:], openCount = 0
        func skip(_ line: String, _ number: Int, _ source: Int, _ reason: String) {
            report.skipped += 1
            report.reasonCounts[reason, default: 0] += 1
            if report.diagnostics.count < 20 {
                report.diagnostics.append(.init(line: number, reason: reason, sample: String(line.prefix(240)), source: source))
            }
        }
        for (source, text) in texts.enumerated() {
            var conditionalDepth = 0
            for (index, raw) in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines).enumerated() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("!#if") { conditionalDepth += 1; continue }
                if line.hasPrefix("!#endif") { conditionalDepth = max(0, conditionalDepth - 1); continue }
                if line.isEmpty || line.hasPrefix("!") || line.hasPrefix("[") { continue }
                if conditionalDepth == 0, badfilterTarget(line) != nil { continue }
                if conditionalDepth == 0, !disabled.isEmpty, disabledPatterns.contains(networkPattern(line).lowercased()),
                   disabled.contains(networkIdentity(line)), !line.contains("#") { continue }
                var scriptlet = conditionalDepth == 0 ? Scriptlets.parse(line) : nil
                if case .rule(let parsed) = scriptlet {
                    if scriptlets.add(parsed) { continue }
                    scriptlet = .unsupported("Scriptlet table full")
                }
                if conditionalDepth == 0, scriptlet == nil, let site = openSite(line) {
                    openSites[site.part, default: []].append("*" + site.host); openCount += 1
                } else if conditionalDepth == 0, scriptlet == nil, let rule = importantRule(line) ?? rule(for: line) {
                    rules.append(rule)
                } else if conditionalDepth == 0, scriptlet == nil,
                          let exception = HidingException(line, hosts: { domainLists($0) }, number: index + 1, source: source + 1) {
                    kept.append(exception)
                } else {
                    var reason = conditionalDepth > 0 ? "Conditional rule" : unsupportedReason(line)
                    if case .unsupported(let why) = scriptlet { reason = why }
                    skip(line, index + 1, source + 1, reason)
                }
            }
        }
        let refused = apply(kept, to: &rules)
        for exception in refused {
            skip(exception.line, exception.number, exception.source, unsupportedReason(exception.line))
        }
        // Exceptions must follow blocks across all sources, and come before what they leave on:
        // each cancels everything ahead of it, in its own list, on the pages it is for.
        func leaveOpen(_ part: OpenPart) -> [BlockRule] {
            guard let hosts = openSites[part] else { return [] }
            return [BlockRule(trigger: .init(urlFilter: ".*", ifDomain: hosts), action: .init(type: "ignore-previous-rules"))]
        }
        var blocks = rules.filter { !$0.isException }
        if openSites[.genericHiding] != nil || openSites[.hiding] != nil {
            let hides = blocks.filter { $0.action.selector != nil }, requests = blocks.filter { $0.action.selector == nil }
            blocks = hides.filter { $0.trigger.ifDomain == nil }
            blocks += leaveOpen(.genericHiding)
            blocks += hides.filter { $0.trigger.ifDomain != nil }
            blocks += leaveOpen(.hiding)
            blocks += requests
        }
        var ordered = blocks + rules.filter { $0.isException }
        ordered += leaveOpen(.everything)
        ordered += siteExceptionRules(excludingHosts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let data = (try? encoder.encode(ordered)) ?? Data("[]".utf8)
        report.rules = ordered.count - openSites.count + openCount + scriptlets.count + kept.count - refused.count
        return BlockerConversion(json: String(decoding: data, as: UTF8.self), report: report, scriptlets: scriptlets.text)
    }

    /// `@@||site.example^$generichide`: what stays off on that site's pages.
    private nonisolated static func openSite(_ line: String) -> (part: OpenPart, host: String)? {
        guard line.hasPrefix("@@||") else { return nil }
        let parts = networkParts(String(line.dropFirst(2)))
        guard let options = parts.options, let host = wholeSite(parts.pattern) else { return nil }
        switch networkOptions(options) {
        case ["generichide"], ["ghide"]: return (.genericHiding, host)
        case ["elemhide"], ["ehide"]: return (.hiding, host)
        case ["document"], ["doc"]: return (.everything, host)
        default: return nil
        }
    }

    /// An `$important` block, as the plain block it also is. Lists use it to undo an `@@` that
    /// keeps a site working, because the blocker they are for puts a harmless copy of the script
    /// in its place. Nothing does that here, so the `@@` stands.
    private nonisolated static func importantRule(_ line: String) -> BlockRule? {
        guard mentions("important", in: line), !line.hasPrefix("@@"), !line.contains("#") else { return nil }
        let parts = networkParts(line)
        guard let options = parts.options?.split(separator: ",", omittingEmptySubsequences: false).map(String.init) else { return nil }
        let rest = options.filter { $0.trimmingCharacters(in: .whitespaces).lowercased() != "important" }
        guard rest.count < options.count else { return nil }
        return rule(for: parts.pattern + (rest.isEmpty ? "" : "$" + rest.joined(separator: ",")))
    }

    /// Takes each exception's sites out of the rules that hide its selector. WebKit has no
    /// exception for element hiding alone: `ignore-previous-rules` would drop every rule there.
    /// Returns those WebKit cannot express: a rule for `a.com` cannot leave out `b.a.com`.
    private nonisolated static func apply(_ kept: [HidingException], to rules: inout [BlockRule]) -> [HidingException] {
        guard !kept.isEmpty else { return [] }
        let selectors = Set(kept.map(\.selector))
        let hiding = Dictionary(grouping: rules.indices.filter { rules[$0].action.selector.map(selectors.contains) == true },
                                by: { rules[$0].action.selector! })
        var dropped = Set<Int>(), refused: [HidingException] = []
        func covers(_ site: String, _ host: String) -> Bool { host == site || host.hasSuffix("." + site.dropFirst()) }
        for exception in kept {
            var partial = false
            for index in hiding[exception.selector] ?? [] {
                guard let hosts = exception.hosts else { dropped.insert(index); continue }
                if let named = rules[index].trigger.ifDomain {
                    let left = named.filter { name in !hosts.contains { covers($0, name) } }
                    if left.isEmpty { dropped.insert(index) } else { rules[index].trigger.ifDomain = left }
                    if left.contains(where: { name in hosts.contains { covers(name, $0) } }) { partial = true }
                } else {
                    let others = rules[index].trigger.unlessDomain ?? []
                    rules[index].trigger.unlessDomain = others + hosts.filter { !others.contains($0) }
                }
            }
            if partial { refused.append(exception) }
        }
        if !dropped.isEmpty { rules = rules.indices.filter { !dropped.contains($0) }.map { rules[$0] } }
        return refused
    }

    /// Per-profile "allow on this site" hosts become one trailing `ignore-previous-rules`
    /// rule. Adding `unless-top-url` to each block instead breaks the whole compile:
    /// WebKit allows only one of if-domain / unless-domain / if-top-url / unless-top-url
    /// per trigger, and `$domain=` and `site##selector` rules already carry one. Mixing
    /// condition kinds across rules in one list is fine. `ruleChunks` repeats every
    /// exception in each chunk, so this cancels earlier rules in every compiled list.
    public nonisolated static func siteExceptionRules(_ hosts: [String]) -> [BlockRule] {
        guard !hosts.isEmpty else { return [] }
        let patterns = Set(hosts.map { $0.lowercased() }).sorted().map {
            "^https?://" + NSRegularExpression.escapedPattern(for: $0) + "(:[0-9]+)?/"
        }
        return [topURLException(patterns)]
    }

    /// One rule that cancels every earlier rule on pages whose top URL matches `patterns`.
    public nonisolated static func topURLException(_ patterns: [String]) -> BlockRule {
        BlockRule(trigger: .init(urlFilter: ".*", ifTopURL: patterns), action: .init(type: "ignore-previous-rules"))
    }

    /// WebKit caps each compiled list at 150,000 rules, and ends the app over a list with 65,535
    /// rules that match every address on some sites only ("Too many uncombined actions"), which
    /// is what `site.example##selector` becomes. Exceptions only cancel earlier rules in their
    /// own list, so every chunk has all of them, each in its place among the rules around it.
    public nonisolated static func ruleChunks(_ json: String, ruleLimit: Int = 150_000, hidingLimit: Int = 60_000) throws -> [String] {
        guard ruleLimit > 0, hidingLimit > 0 else { throw BlockerFiles.Failure("Invalid compiled rule limit.") }
        // Every rule has one `"trigger":` key, and a quote inside a selector is written `\"`:
        // the key alone counts the rules, without reading tens of megabytes into objects.
        let data = Data(json.utf8)
        if data.count(of: Data("\"trigger\":".utf8), upTo: ruleLimit) <= ruleLimit,
           data.count(of: Data("\"css-display-none\"".utf8), upTo: hidingLimit) <= hidingLimit { return [json] }
        let rules = try JSONDecoder().decode([BlockRule].self, from: data)
        let capacity = ruleLimit - rules.reduce(0) { $0 + ($1.isException ? 1 : 0) }
        guard capacity > 0 else {
            throw BlockerFiles.Failure("Filter exceptions exceed WebKit’s per-list limit. Previous rules remain active.")
        }
        var chunk = 0, blocks = 0, hiding = 0
        let places = rules.map { rule -> Int? in
            if rule.isException { return nil }
            let hides = rule.action.selector != nil
            if blocks == capacity || (hides && hiding == hidingLimit) { chunk += 1; blocks = 0; hiding = 0 }
            blocks += 1
            if hides { hiding += 1 }
            return chunk
        }
        guard chunk < 8 else {
            throw BlockerFiles.Failure("The selected filters exceed the eight compiled-list limit. Previous rules remain active.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return try (0...chunk).map { number in
            let part = zip(rules, places).filter { $0.1 == nil || $0.1 == number }.map { $0.0 }
            return String(decoding: try encoder.encode(part), as: UTF8.self)
        }
    }

    private nonisolated static func unsupportedReason(_ line: String) -> String {
        if [":has-text(", ":-abp-", ":style(", ":remove(", ":matches-css", ":upward(", ":xpath(", ":nth-ancestor(", ":watch-attr("].contains(where: line.contains) {
            return "Procedural selector"
        }
        if line.contains("#@#") || line.contains("#?#") || line.contains("#$#") { return "Cosmetic variant or exception" }
        if !line.allSatisfy({ $0.isASCII }) { return "Non-ASCII rule" }
        let body = line.hasPrefix("@@") ? String(line.dropFirst(2)) : line
        if body.hasPrefix("/"), networkParts(body).pattern.hasSuffix("/") { return "Regular expression" }
        if line.contains("domain=") || line.contains("##") { return "Invalid or mixed domain restriction / selector" }
        if line.contains("$") { return "Unsupported or invalid option" }
        return "Unsupported pattern"
    }

    /// One filter line to one rule, or nil if WebKit cannot express it.
    public nonisolated static func rule(for line: String) -> BlockRule? {
        // Cosmetic first: `##` lines start with `#`, which is also a comment marker.
        // Bytes first, here and below: searching text by characters took most of the time a
        // long list needs, and nearly every line has nothing to find.
        if line.utf8.contains(UInt8(ascii: "#")) {
            if let hash = line.range(of: "##") { return cosmetic(line, at: hash) }
            // Everything else with a `#` is either a hosts-file comment or one of the cosmetic
            // variants (`#@#` is a `HidingException`; `#?#`/`#$#` procedural rules have no answer).
            // A network pattern never legitimately contains one — fragments are not sent.
            if line.contains("#") { return nil }
        }

        var body = line
        var exception = false
        if body.hasPrefix("@@") {
            exception = true
            body = String(body.dropFirst(2))
        }

        var trigger = BlockRule.Trigger(urlFilter: "")
        let parts = networkParts(body)
        body = parts.pattern
        if let options = parts.options {
            guard applyOptions(options, to: &trigger) else { return nil }
        }
        guard let filter = urlFilter(body, matchCase: trigger.urlFilterIsCaseSensitive == true) else { return nil }
        trigger.urlFilter = filter
        // `sendBeacon` is a `$ping` too, but `other` to WebKit, beside workers and event streams. A
        // rule for one address can take those; one for a whole site, or every site, must not.
        if let types = trigger.resourceType, types.contains("ping"), !types.contains("other"),
           body.contains(/(^|[^\/:])\/\w/) { trigger.resourceType = types + ["other"] }
        // An untyped rule is about what a page loads: `/banner-ads/` must not keep an article with
        // that in its address from opening. One for a whole site still does, as in uBlock Origin,
        // but not `$third-party`: a page being opened never is, and a window opened to it is one.
        if !exception, trigger.resourceType == nil, trigger.loadType == ["third-party"] || wholeSite(body) == nil {
            trigger.resourceType = BlockRule.allButThePage
        }
        return BlockRule(trigger: trigger,
                         action: .init(type: exception ? "ignore-previous-rules" : "block"))
    }

    /// A terminal regex `$` is an anchor, not the start of filter options. Split at the byte, so
    /// an accent typed onto the `$` stays in the options, where it makes the rule unreadable.
    public nonisolated static func networkParts(_ body: String) -> (pattern: String, options: String?) {
        if body.hasPrefix("/"), let slash = body.utf8.lastIndex(of: UInt8(ascii: "/")), slash != body.startIndex {
            let suffix = body[body.utf8.index(after: slash)...]
            if suffix.isEmpty { return (body, nil) }
            if suffix.hasPrefix("$") { return (String(body[...slash]), String(suffix.dropFirst())) }
        }
        if let dollar = body.utf8.firstIndex(of: UInt8(ascii: "$")) {
            return (String(body[..<dollar]), String(body[body.utf8.index(after: dollar)...]))
        }
        return (body, nil)
    }

    public nonisolated static func networkOptions(_ options: String) -> [String] {
        options.split(separator: ",", omittingEmptySubsequences: false)
            .map { trimmed($0).lowercased() }
    }

    /// Foundation's trimming, asked only when an end could be a space.
    private nonisolated static func trimmed(_ text: Substring) -> String {
        if let first = text.utf8.first, let last = text.utf8.last, 0x21...0x7E ~= first, 0x21...0x7E ~= last { return String(text) }
        return text.trimmingCharacters(in: .whitespaces)
    }

    private nonisolated static func withoutException(_ line: String) -> String {
        line.hasPrefix("@@") ? String(line.dropFirst(2)) : line
    }
    private nonisolated static func networkPattern(_ line: String) -> String { networkParts(withoutException(line)).pattern }

    private nonisolated static func networkIdentity(_ line: String) -> String {
        let parts = networkParts(withoutException(line))
        let options = parts.options.map { $0.split(separator: ",", omittingEmptySubsequences: false)
            .map { value -> String in
                let option = value.trimmingCharacters(in: .whitespaces).lowercased()
                switch option {
                case "3p", "third-party", "~1p", "~first-party": return "third-party"
                case "1p", "first-party", "~3p", "~third-party": return "first-party"
                default:
                    if option.hasPrefix("domain=") {
                        return "domain=" + Set(option.dropFirst(7).split(separator: "|").map(String.init)).sorted().joined(separator: "|")
                    }
                    return option
                }
            }.sorted().joined(separator: ",") }
        let matchCase = options?.split(separator: ",").contains("match-case") == true
        let pattern = matchCase ? parts.pattern : parts.pattern.lowercased()
        return (line.hasPrefix("@@") ? "@@" : "") + pattern + (options.map { "$" + $0 } ?? "")
    }

    /// Read as bytes: every line of every list is asked, and almost none has the word.
    /// For a lowercase word whose first letter is not in it again.
    private nonisolated static func mentions(_ word: StaticString, in text: String) -> Bool {
        var matched = 0
        for byte in text.utf8 {
            let letter = byte | 0x20
            if letter == word.utf8Start[matched] {
                matched += 1
                if matched == word.utf8CodeUnitCount { return true }
            } else { matched = letter == word.utf8Start[0] ? 1 : 0 }
        }
        return false
    }

    private nonisolated static func badfilterTarget(_ line: String) -> String? {
        guard mentions("badfilter", in: line) else { return nil }
        guard !line.contains("#"), !line.hasPrefix("!"), !line.hasPrefix("[") else { return nil }
        let parts = networkParts(withoutException(line))
        guard let options = parts.options else { return nil }
        let values = options.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard values.filter({ $0.lowercased() == "badfilter" }).count == 1 else { return nil }
        let kept = values.filter { $0.lowercased() != "badfilter" }
        // Repeated domain/party options are order-sensitive in the legacy parser.
        // Sorting them would conflate different targets and remove the wrong rule.
        let keys = kept.map { value -> String in
            let option = value.lowercased()
            if option.hasPrefix("domain=") { return "domain" }
            if ["third-party", "3p", "~first-party", "~1p", "~third-party", "~3p", "first-party", "1p"].contains(option) { return "party" }
            return option
        }
        guard Set(keys).count == keys.count else { return nil }
        let target = (line.hasPrefix("@@") ? "@@" : "") + parts.pattern + (kept.isEmpty ? "" : "$" + kept.joined(separator: ","))
        // uBlock decomposes these particular domain-scoped patterns. Until that
        // decomposition is supported, report the modifier rather than accept a
        // partial-domain disable that would have no effect here.
        if ["*", "|http://", "|https://"].contains(parts.pattern),
           kept.contains(where: { $0.lowercased().hasPrefix("domain=") }) { return nil }
        guard rule(for: target) != nil || openSite(target) != nil || importantRule(target) != nil else { return nil }
        return target
    }

    /// Deliberately smaller than WebKit's grammar: no groups/alternation, special
    /// escapes, counted/lazy quantifiers or assertions. Passing through an unknown
    /// regex construct could change its meaning even if WebKit accepted it.
    private nonisolated static func safeRegex(_ pattern: String, matchCase: Bool) -> String? {
        let chars = Array(pattern)
        guard !chars.isEmpty, chars.count <= 4096,
              chars.allSatisfy({ $0.isASCII && !$0.isWhitespace }) else { return nil }
        var i = 0
        var atom = false
        func category(_ c: Character) -> Int {
            if c >= "0" && c <= "9" { return 1 }
            if c >= "a" && c <= "z" { return 2 }
            if c >= "A" && c <= "Z" { return 3 }
            return 0
        }
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "\\":
                i += 1
                guard i < chars.count, "\\.^$+?*[]{}()|/-".contains(chars[i]) else { return nil }
                atom = true
            case "[":
                i += 1
                if i < chars.count, chars[i] == "^" { i += 1 }
                let start = i
                while i < chars.count, chars[i] != "]" {
                    guard category(chars[i]) != 0 || chars[i] == "_" || chars[i] == "-" else { return nil }
                    if chars[i] == "-", i > start, i + 1 < chars.count, chars[i + 1] != "]" {
                        guard category(chars[i - 1]) != 0,
                              category(chars[i - 1]) == category(chars[i + 1]),
                              chars[i - 1] <= chars[i + 1] else { return nil }
                    }
                    i += 1
                }
                guard i < chars.count, i > start else { return nil }
                atom = true
            case "*", "+", "?":
                guard atom else { return nil }
                atom = false // Reject repeated and lazy quantifiers.
            case "^":
                guard i == 0 else { return nil }
                atom = false
            case "$":
                guard i == chars.count - 1 else { return nil }
                atom = false
            case "(", ")", "|", "{", "}", "]": return nil
            default: atom = true
            }
            i += 1
        }
        return matchCase ? pattern : pattern.lowercased()
    }

    /// `example.com,~shop.example.com##.banner` → css-display-none.
    private nonisolated static func cosmetic(_ line: String,
                                             at hash: Range<String.Index>) -> BlockRule? {
        let selector = line[hash.upperBound...].trimmingCharacters(in: .whitespaces)
        guard !selector.isEmpty, selector.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        // Scriptlets and uBlock/AdGuard procedural selectors are not CSS; WebKit's
        // stylesheet cannot host them and a truncated version would hide the wrong nodes.
        if selector.utf8.contains(where: { $0 == UInt8(ascii: ":") || $0 == UInt8(ascii: "+") }) {
            for unsupported in ["+js(", ":has-text(", ":-abp-", ":style(", ":remove(",
                                ":matches-css", ":upward(", ":xpath(", ":nth-ancestor(", ":watch-attr("] {
                if selector.contains(unsupported) { return nil }
            }
        }
        guard let domains = domainLists(line[..<hash.lowerBound].split(separator: ",", omittingEmptySubsequences: false)) else { return nil }
        // `.*` because a cosmetic rule applies to every URL its domains allow.
        return BlockRule(trigger: .init(urlFilter: ".*",
                                        ifDomain: domains.yes,
                                        unlessDomain: domains.no),
                         action: .init(type: "css-display-none", selector: selector))
    }


    /// Returns false when an option cannot be represented — the caller then drops the rule.
    private nonisolated static func applyOptions(_ options: String,
                                                 to trigger: inout BlockRule.Trigger) -> Bool {
        var types: [String] = []
        var excluded = Set<String>()
        for option in networkOptions(options) {
            switch option {
            case "match-case":
                trigger.urlFilterIsCaseSensitive = true
            case "third-party", "3p", "~first-party", "~1p":
                trigger.loadType = ["third-party"]
            case "~third-party", "~3p", "first-party", "1p":
                trigger.loadType = ["first-party"]
            case "all": // The page itself as well, for sites that are only ever a trap.
                types = ["top-document", "popup"] + BlockRule.allButThePage
            default:
                if let type = blockerResourceTypes[option] {
                    if !types.contains(type) { types.append(type) }
                } else if option.hasPrefix("~"),
                          ["script", "image", "stylesheet", "font", "media", "popup"].contains(String(option.dropFirst())),
                          let type = blockerResourceTypes[String(option.dropFirst())] {
                    excluded.insert(type)
                } else if option.hasPrefix("domain=") {
                    guard let list = domainLists(option.dropFirst(7).split(separator: "|", omittingEmptySubsequences: false)) else { return false }
                    guard list.yes != nil || list.no != nil else { return false }
                    trigger.ifDomain = list.yes
                    trigger.unlessDomain = list.no
                } else {
                    return false
                }
            }
        }
        if !excluded.isEmpty {
            // `allButThePage` has several EasyList types under `raw`; subtracting one of
            // those would lose meaning, and drops the rule above.
            if types.isEmpty { types = BlockRule.allButThePage }
            types.removeAll { excluded.contains($0) }
            guard !types.isEmpty else { return false }
        }
        // A rule for requests of both kinds means the address, so it can take beacons as well (see `rule`).
        if types.contains("fetch"), types.contains("ping"), !types.contains("other") { types.append("other") }
        if !types.isEmpty { trigger.resourceType = types }
        return true
    }

    /// Mixed positive/negative restrictions cannot be represented with WebKit's domain
    /// triggers. Reject the whole rule rather than silently discard an exclusion.
    private nonisolated static func domainLists(_ parts: [Substring]) -> (yes: [String]?, no: [String]?)? {
        if parts.isEmpty || parts == [""] { return (nil, nil) }
        var yes: [String] = [], no: [String] = [], entities = false
        for part in parts {
            let negated = part.hasPrefix("~")
            let domain = String(negated ? part.dropFirst() : part).lowercased()
            // `shop.*` is that name under any ending, which WebKit cannot say. The other sites
            // in the list keep the rule; one that names nothing else is dropped.
            if !negated, domain.hasSuffix(".*") { entities = true; continue }
            guard isDottedHost(domain) else { return nil }
            if negated { no.append("*" + domain) } else { yes.append("*" + domain) }
        }
        guard yes.isEmpty || no.isEmpty, !entities || !yes.isEmpty else { return nil }
        return (yes.isEmpty ? nil : yes, no.isEmpty ? nil : no)
    }

    /// The host of `||site.example^`, or nil for a pattern that says more or less than a site.
    private nonisolated static func wholeSite(_ pattern: String) -> String? {
        guard pattern.hasPrefix("||") else { return nil }
        let host = pattern.dropFirst(2).lowercased()
        let name = host.hasSuffix("^") ? String(host.dropLast()) : host
        return isDottedHost(name) ? name : nil
    }

    /// Two or more labels of ASCII letters, digits and inner hyphens.
    private nonisolated static func isDottedHost(_ domain: String) -> Bool {
        let dot = UInt8(ascii: "."), hyphen = UInt8(ascii: "-")
        var previous = dot, dots = 0
        for byte in domain.utf8 {
            switch byte {
            case dot:
                guard previous != dot, previous != hyphen else { return false }
                dots += 1
            case hyphen: guard previous != dot else { return false }
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "0")...UInt8(ascii: "9"): break
            default: return false
            }
            previous = byte
        }
        return dots > 0 && previous != dot && previous != hyphen
    }

    /// Translate an EasyList pattern into WebKit's url-filter regex, or nil if it uses
    /// something the regex subset has no answer for.
    private nonisolated static func urlFilter(_ pattern: String, matchCase: Bool = false) -> String? {
        // WebKit requires lowercase filter literals in its default insensitive mode;
        // match-case opts into sensitive matching and keeps the original pattern.
        let text = matchCase ? pattern : pattern.lowercased()
        // Bytes are characters from here on: ASCII only, and no spaces.
        var p = text.utf8[...]
        guard !p.isEmpty, p.allSatisfy({ $0 < 0x80 && $0 != 0x20 && !(0x09...0x0D ~= $0) }) else { return nil }
        let slash = UInt8(ascii: "/"), pipe = UInt8(ascii: "|")
        if p.first == slash, p.last == slash, p.count > 2 {
            return safeRegex(String(pattern.dropFirst().dropLast()), matchCase: matchCase)
        }

        var out = ""
        if p.starts(with: "||".utf8) {
            p = p.dropFirst(2)
            guard let first = p.first, first != UInt8(ascii: "*"), first != pipe else { return nil }
            // Host anchors apply across URL schemes (including ws/wss). Keep optional
            // userinfo separate from subdomains, and neither may cross the authority.
            out = "^[a-z][a-z0-9+.-]*://([^/?#@]*@)?([^/?#:@]+\\.)?"
        } else if p.first == pipe {
            p = p.dropFirst()
            out = "^"
        }
        var tail = ""
        if p.last == pipe { p = p.dropLast(); tail = "$" }
        // ponytail: `^` stays the cheap separator class. A stricter authority-end tail
        // (`(:[0-9]+)?[/?#]`) made WebKit compile ~80x slower; its only gain was not
        // over-blocking `host@other` userinfo URLs, which is not a bypass.
        // A `|` left in the middle is alternation-ish syntax this does not handle.
        guard !p.isEmpty, !p.contains(pipe) else { return nil }

        for byte in p {
            let c = Character(Unicode.Scalar(byte))
            switch c {
            case "*": out += ".*"
            // The separator `^`: anything that cannot appear in a hostname or path atom.
            // A trailing one still matches because WebKit canonicalises URLs to have a
            // path, so there is always at least a `/` to consume.
            case "^": out += matchCase ? "[^a-zA-Z0-9_.%-]" : "[^a-z0-9_.%-]"
            case ".", "?", "+", "$", "(", ")", "[", "]", "{", "}", "\\":
                out += "\\" + String(c)
            default: out.append(c)
            }
        }
        return out + tail
    }

    // MARK: - Built-in list

    /// A starter list, so blocking works on first launch with no subscription and no
    /// network fetch. High-value ad exchanges, tag managers and session recorders only —
    /// nothing that breaks logins or payments, and no generic cosmetic rules (those are
    /// what break layouts, and they are the reason people turn blockers off).
    /// `$third-party`, as EasyPrivacy has it: without it WebKit refuses to open the company's
    /// own site as well (mixpanel.com, Google Analytics).
    /// ponytail: a static constant, not a downloaded-and-updated subscription. There is no
    /// network dependency; URL subscriptions are separate opt-in sources.
    public nonisolated static var builtin: String { """
    ! Vane built-in starter list
    ||doubleclick.net^$third-party
    ||googlesyndication.com^$third-party
    ||googleadservices.com^$third-party
    ||googletagservices.com^$third-party
    ||googletagmanager.com^$third-party
    ||google-analytics.com^$third-party
    ||analytics.google.com^$third-party
    ||adservice.google.com^
    ||2mdn.net^$third-party
    ||adnxs.com^$third-party
    ||adsrvr.org^$third-party
    ||amazon-adsystem.com^$third-party
    ||criteo.com^$third-party
    ||criteo.net^$third-party
    ||taboola.com^$third-party
    ||outbrain.com^$third-party
    ||scorecardresearch.com^$third-party
    ||quantserve.com^$third-party
    ||quantcount.com^$third-party
    ||moatads.com^$third-party
    ||rubiconproject.com^$third-party
    ||pubmatic.com^$third-party
    ||openx.net^$third-party
    ||casalemedia.com^$third-party
    ||indexww.com^$third-party
    ||sharethrough.com^$third-party
    ||smartadserver.com^$third-party
    ||adform.net^$third-party
    ||teads.tv^$third-party
    ||zedo.com^$third-party
    ||bidswitch.net^$third-party
    ||mathtag.com^$third-party
    ||yieldmo.com^$third-party
    ||serving-sys.com^$third-party
    ||flashtalking.com^$third-party
    ||adsafeprotected.com^$third-party
    ||doubleverify.com^$third-party
    ||ads-twitter.com^$third-party
    ||advertising.com^$third-party
    ||adcolony.com^$third-party
    ||applovin.com^$third-party
    ||inmobi.com^$third-party
    ||media.net^$third-party
    ||hotjar.com^$third-party
    ||hotjar.io^$third-party
    ||mouseflow.com^$third-party
    ||fullstory.com^$third-party
    ||crazyegg.com^$third-party
    ||mixpanel.com^$third-party
    ||segment.io^$third-party
    ||segment.com^$third-party
    ||chartbeat.com^$third-party
    ||chartbeat.net^$third-party
    ||optimizely.com^$third-party
    ||clarity.ms^$third-party
    ||branch.io^$third-party
    ||appsflyer.com^$third-party
    ||adjust.com^$third-party
    ||kissmetrics.com^$third-party
    ||connect.facebook.net^$script,third-party
    ||facebook.com/tr^$image,third-party
    ||bat.bing.com^
    ||static.ads-twitter.com^
    """ }

}

/// Files imported into Vane are owned snapshots, so moving the original cannot silently
/// change protection. Source loading fails as a whole if any requested list is unreadable.
/// EasyList resource options → WebKit resource types, each its own: `raw` is requests, sockets and
/// pings together, and `document` the page itself too. EasyPrivacy's `*$ping,third-party` as `raw`
/// stopped every request to another site, and `||site^$ping` all of that site's own.
private let blockerResourceTypes: [String: String] = [
    "document": "document", "doc": "document", "subdocument": "child-document",
    "script": "script", "image": "image", "stylesheet": "style-sheet",
    "font": "font", "media": "media", "popup": "popup",
    "xmlhttprequest": "fetch", "websocket": "websocket", "ping": "ping", "other": "other",
    // uBlock Origin's short names, common in its own and AdGuard's lists.
    "xhr": "fetch", "frame": "child-document", "css": "style-sheet",
]

public enum BlockerFiles {
    public struct Failure: LocalizedError {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public static let sourceByteLimit = 8 * 1024 * 1024

    public static func readText(_ file: URL) throws -> String {
        // Read at most limit+1, even if the file grows after opening or its metadata lies.
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= sourceByteLimit {
            let chunk = try handle.read(upToCount: min(64 * 1024, sourceByteLimit + 1 - data.count)) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        guard data.count <= sourceByteLimit else { throw Failure("Filter list exceeds the 8 MB limit.") }
        guard let text = String(data: data, encoding: .utf8) else { throw Failure("Filter list is not UTF-8 text.") }
        return text
    }

    public static func importList(_ text: String, into directory: URL) throws -> String {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = UUID().uuidString + ".txt"
        try text.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        return name
    }

    public static func sources(builtin: String, files: [URL]) throws -> String {
        try sourceTexts(builtin: builtin, files: files).joined(separator: "\n")
    }

    public static func sourceTexts(builtin: String, files: [URL]) throws -> [String] {
        var result = [builtin]
        var bytes = builtin.utf8.count
        for file in files {
            do {
                let text = try readText(file)
                bytes += text.utf8.count
                guard bytes <= 64 * 1024 * 1024 else { throw Failure("Combined filter lists exceed the 64 MB limit. Previous rules remain active.") }
                result.append(text)
            }
            catch let failure as Failure { throw Failure("Couldn’t use filter list “\(file.lastPathComponent)”. " + failure.localizedDescription) }
            catch { throw Failure("Couldn’t read filter list “\(file.lastPathComponent)”. Restore that file or reconnect its drive, then retry.") }
        }
        return result
    }

    public static func check() -> [(String, Bool)] {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("Vane-filter-check-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let original = root.appendingPathComponent("original.txt")
            let text = "||fixture.example^"
            try text.write(to: original, atomically: true, encoding: .utf8)
            let folder = root.appendingPathComponent("owned")
            let name = try importList(try String(contentsOf: original, encoding: .utf8), into: folder)
            try fm.removeItem(at: original)
            let owned = folder.appendingPathComponent(name)
            let loaded = try sources(builtin: "builtin", files: [owned])
            var out = [("imported filter list survives removal of original", loaded == "builtin\n" + text)]
            do {
                _ = try sources(builtin: "builtin", files: [owned, original])
                out.append(("missing filter input fails whole candidate instead of dropping protection", false))
            } catch {
                out.append(("missing filter input fails whole candidate instead of dropping protection", true))
            }
            let file = root.appendingPathComponent("not-a-directory")
            try Data().write(to: file)
            do {
                _ = try importList(text, into: file)
                out.append(("failed filter import reports persistence failure", false))
            } catch {
                out.append(("failed filter import reports persistence failure", true))
            }
            return out
        } catch { return [("filter filesystem fixtures: \(error.localizedDescription)", false)] }
    }
}

private extension Data {
    /// How often `key` occurs, giving up once past `limit`.
    func count(of key: Data, upTo limit: Int) -> Int {
        var found = 0, from = startIndex
        while found <= limit, let hit = range(of: key, in: from..<endIndex) { found += 1; from = hit.upperBound }
        return found
    }
}
