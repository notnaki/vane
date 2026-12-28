import Foundation
import Security

/// A saved credential's web origin. Paths are not origin boundaries; scheme and port are.
/// Legacy Vane items omit their port and mean HTTPS on 443.
package struct PasswordOrigin: Hashable, Sendable {
    package let host: String
    let scheme: String
    let port: Int

    package init(host: String, scheme: String = "https", port: Int? = nil) {
        self.host = host.lowercased()
        self.scheme = scheme
        self.port = port ?? (scheme == "http" ? 80 : 443)
    }

    package init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        self.init(host: host, scheme: scheme, port: url.port)
        // A host Foundation parses but cannot write back (IPv6, "%25") is no origin to save.
        guard rebuilt != nil else { return nil }
    }

    package init?(attributes: [String: Any]) {
        guard let host = attributes[kSecAttrServer as String] as? String else { return nil }
        let proto = attributes[kSecAttrProtocol as String] as? String
        let scheme: String
        if proto == kSecAttrProtocolHTTPS as String { scheme = "https" }
        else if proto == kSecAttrProtocolHTTP as String { scheme = "http" }
        else { return nil }
        let port = (attributes[kSecAttrPort as String] as? NSNumber)?.intValue ?? 0
        guard port == 0 || (1...65535).contains(port), !host.isEmpty else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        if port != 0 { components.port = port }
        guard components.url != nil else { return nil }
        self.init(host: host, scheme: scheme, port: port == 0 ? nil : port)
    }

    var isDefaultPort: Bool { port == (scheme == "http" ? 80 : 443) }
    var keychainProtocol: CFString { scheme == "http" ? kSecAttrProtocolHTTP : kSecAttrProtocolHTTPS }
    private var rebuilt: URL? {
        var parts = URLComponents()
        parts.scheme = scheme
        parts.host = host
        if !isDefaultPort { parts.port = port }
        return parts.url
    }
    /// Never traps: an imported row with an unwritable host became a crash on save.
    package var url: URL { rebuilt ?? URL(string: "https://invalid.invalid")! }

    package func key(account: String) -> String {
        // Keep last-used stamps and UI identities for existing default HTTPS credentials.
        let site = scheme == "https" && isDefaultPort ? host : url.absoluteString
        return site + "\n" + account
    }
}

extension PasswordOrigin {
    /// Where an imported login is saved. Vane fills on https pages only, so one that another
    /// app still keeps under a public site's old http address belongs to its https address, as
    /// Chrome moves it there on a visit (`HttpPasswordStoreMigrator`).
    package var imported: PasswordOrigin {
        scheme == "http" && isDefaultPort && !HTTPSOnly.isLocal(host) ? PasswordOrigin(host: host) : self
    }

    /// Where the GitHub integration token lived before it had its own Keychain service
    /// (`IntegrationTokens.legacyOrigin`, in VanePasswords). Never a web password origin.
    package static let gitHubIntegrationLegacy = PasswordOrigin(host: "api.github.com")
}
