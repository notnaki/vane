import Foundation
import Network

/// Whether text typed in the address field is an address or a search, for the Mac and iOS apps.
public enum AddressText {
    public static func authority(_ s: String) -> String {
        let head = s.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        let host = head.lastIndex(of: "@").map { String(head[head.index(after: $0)...]) } ?? String(head)   // strip user:pass@
        // A Chinese or Japanese keyboard's full stop is a dot in `baidu。com`, as in Chrome.
        // Beside its own letters it ends a sentence.
        let dotted = host.replacingOccurrences(of: "。", with: ".")
        return dotted.allSatisfy(\.isASCII) ? dotted : host
    }

    public static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { Int($0).map { 0...255 ~= $0 } ?? false }
    }

    /// The branchy one. True for `example.com`, `localhost:3000`, `192.168.1.1`, `[::1]:80`,
    /// `example.com:8080/path`; false for `swift 6.2 concurrency`, `6.2`, `3000`, `hello`.
    public static func looksLikeHost(_ s: String) -> Bool {
        // An email address, not a login at that host: `ada@example.com` searches, as in Chrome.
        if s.contains("@"), !s.contains(where: ":/?#".contains) { return false }
        // No address has a space before its path: `who owns ada@example.com?` is a search.
        if s.prefix(while: { !"/?#".contains($0) }).contains(where: \.isWhitespace) { return false }
        let auth = authority(s)
        guard !auth.isEmpty else { return false }
        var host = Substring(auth), hasPort = false
        // An IPv6 address ends in ], so only a colon after it can introduce a port.
        if !host.hasSuffix("]"), let colon = host.lastIndex(of: ":") {
            let port = host[host.index(after: colon)...]
            guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }),
                  UInt16(port) != nil else { return false }
            host = host[..<colon]
            hasPort = true
        }
        if host.hasPrefix("[") {
            guard host.hasSuffix("]") else { return false }
            // Brackets also occur in search terms such as "[SwiftUI] list selection".
            return IPv6Address(String(host.dropFirst().dropLast())) != nil
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !host.isEmpty, labels.allSatisfy({ label in
            !label.isEmpty && label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        }) else { return false }
        if isIPv4(String(host)) { return true }
        if host.lowercased() == "localhost" || host.lowercased().hasSuffix(".localhost") { return true }
        // An all-letters last label is the only thing separating a bare host from a phrase
        // with a dot in it: "swift 6.2 concurrency" dies on the space, "6.2" on the digit.
        // ponytail: no IANA list of real endings, only what is a file and never a site, so a
        // typo like "exmaple.con" still navigates. An intranet's own endings have to.
        // A single word is a device on the network only with a port: `raspberrypi:8123`, not `16:9`.
        guard labels.count > 1, let tld = labels.last else { return hasPort && host.contains(where: \.isLetter) }
        // An international ending as other programs write it: `xn--e1afmkfd.xn--p1ai`.
        guard tld.count >= 2, tld.allSatisfy(\.isLetter) || tld.lowercased().hasPrefix("xn--") else { return false }
        return hasPort || s.contains("/") || !fileTypes.contains(tld.lowercased())
    }

    /// `node.js` and `notes.txt` are looked up, as in Chrome, unless a port or a path says
    /// otherwise. File types people type that are not top-level domains: not `zip`, `mov`, `md`,
    /// `sh`, `rs`, `py`, `pl` or `so`, which are.
    private static let fileTypes: Set<String> = [
        "js", "jsx", "mjs", "ts", "tsx", "json", "html", "htm", "css", "scss", "php", "asp", "aspx", "jsp",
        "txt", "rtf", "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv", "xml", "yml", "yaml", "toml",
        "ini", "conf", "cfg", "log", "plist", "lock", "exe", "dll", "dmg", "pkg", "iso", "apk", "ipa", "jar",
        "swift", "kt", "go", "cpp", "hpp", "cs", "rb", "vue", "svelte", "lua", "sql", "db", "dat", "bin",
        "png", "jpg", "jpeg", "gif", "svg", "webp", "heic", "psd", "wav", "flac", "avi", "mkv", "webm",
        "tar", "gz", "rar", "bak", "tmp", "ttf", "otf", "woff", "epub",
    ]
}
