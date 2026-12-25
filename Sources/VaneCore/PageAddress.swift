import Foundation

extension URL {
    /// Far past any link a person follows. The page keeps it; history and other devices don't.
    public var isTooLongToKeep: Bool { absoluteString.utf8.count > Self.longestKept }
    public static let longestKept = 65_536

    /// Without the user name and password in it, for a page handed to another device.
    public var withoutSignIn: URL? {
        guard user != nil || password != nil else { return self }
        var parts = URLComponents(url: self, resolvingAgainstBaseURL: true)
        parts?.user = nil
        parts?.password = nil
        return parts?.url
    }

    /// An address as WebKit reads it. `URL(string:)` escapes an address with an odd character
    /// in it whole, so "%20" beside a "[" became "%2520"; this escapes the odd ones only. For
    /// every address a page, a browser's file or a person wrote.
    public init?(page string: String) { self.init(string: Self.escapingOdd(string)) }

    /// A link as written in the page at `base`, made absolute.
    public init?(page string: String, relativeTo base: URL?) {
        guard let url = URL(string: Self.escapingOdd(string), relativeTo: base) else { return nil }
        self = url.absoluteURL
    }

    private static func escapingOdd(_ string: String) -> String {
        if URL(string: string, encodingInvalidCharacters: false) != nil { return string }
        // From the path on: a host keeps its own brackets and international letters.
        var start = string.startIndex
        let scheme = string.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }
        for lead in [scheme + "://", "//"] where string.hasPrefix(lead) {
            start = string.dropFirst(lead.count).firstIndex { "/?#".contains($0) } ?? string.endIndex
            break
        }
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
        return out
    }
}
