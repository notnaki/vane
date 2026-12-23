import Foundation
import Network

/// Whether text typed in the address field is an address or a search, for the Mac and iOS apps.
public enum AddressText {
    public static func authority(_ s: String) -> String {
        let head = s.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard let at = head.lastIndex(of: "@") else { return String(head) }
        return String(head[head.index(after: at)...])       // strip user:pass@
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
        // ponytail: no IANA TLD list, so "notes.txt" navigates. Ceiling: ship the list.
        // A single word is a device on the network only with a port: `raspberrypi:8123`, not `16:9`.
        guard labels.count > 1, let tld = labels.last else { return hasPort && host.contains(where: \.isLetter) }
        return tld.count >= 2 && tld.allSatisfy(\.isLetter)
    }
}
