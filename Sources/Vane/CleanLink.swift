import AppKit

/// Clean only recognized tracking fields, retaining the original spelling and encoding
/// of every other query field. Generic names such as `ref` can identify page content.
package enum CleanLink {
    private static let trackingNames: Set<String> = [
        "fbclid", "gclid", "dclid", "msclkid", "gbraid", "wbraid", "twclid", "ttclid",
        "yclid", "srsltid", "igshid", "igsh", "mc_cid", "mc_eid", "_ga", "_gl",
        // The rest of what Firefox strips. Most name the one person a newsletter was sent to.
        "_hsenc", "__hssc", "__hstc", "__hsfp", "hsctatracking", "mkt_tok", "vero_id", "__s",
        "oly_anon_id", "oly_enc_id", "wickedid", "ysclid", "_openstat",
    ]

    static func string(for url: URL) -> String {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let query = components.percentEncodedQuery else { return url.absoluteString }
        let fields = query.split(separator: "&", omittingEmptySubsequences: false)
        let kept = fields.filter { field in
            let encodedName = String(field.prefix { $0 != "=" })
            let name = (encodedName.removingPercentEncoding ?? encodedName).lowercased()
            return !name.hasPrefix("utm_") && !trackingNames.contains(name)
        }
        guard kept.count != fields.count else { return url.absoluteString }
        components.percentEncodedQuery = kept.allSatisfy(\.isEmpty) ? nil : kept.joined(separator: "&")
        return components.string ?? url.absoluteString
    }

    /// Share a URL, not a string, so the system offers link-specific services.
    package static func shareURL(for url: URL) -> URL {
        URL(string: string(for: url)) ?? url
    }

    @MainActor package static func copy(_ url: URL, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(string(for: url), forType: .string)
    }
}
