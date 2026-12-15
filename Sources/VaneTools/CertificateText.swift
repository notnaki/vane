import Foundation
import vane

/// The words of the certificate and sign-in prompts (`CertificatePrompts`), kept apart from
/// the trust decisions in vane's `CertificateTrust` so the wording can be asserted offline.
extension CertificateTrust {
    /// Plain language, in the words a person would use. Every case says what is wrong *and*
    /// what the innocent explanation is, because most of these really are just neglect.
    package static func detail(_ fault: Fault) -> String {
        switch fault {
        case .expired:
            return "This site’s certificate has expired. Usually that means nobody renewed it — but an expired certificate is also what a replayed old one looks like."
        case .notYetValid:
            return "This site’s certificate isn’t valid yet. It was issued for a date in the future, or this Mac’s clock is wrong."
        case .hostname:
            return "This certificate was issued for a different site. Whoever answered is not the address you typed."
        case .revoked:
            return "This site’s certificate was revoked by the authority that issued it. Certificates get revoked when their private key is known to be stolen."
        case .selfSigned:
            return "This certificate signed itself. Nobody vouches for it, so it proves nothing at all about who is on the other end."
        case .unknownRoot:
            return "This certificate was issued by an authority this Mac doesn’t recognise. That is normal behind a corporate proxy — and it is also exactly what someone intercepting the connection looks like."
        case .unknown:
            return "Vane couldn’t verify this site’s identity, and macOS didn’t say why."
        }
    }

    /// A 64-character hex run is unreadable and unverifiable; grouped bytes can actually be
    /// compared against what the site's operator tells you over the phone.
    package static func spaced(_ hex: String) -> String {
        stride(from: 0, to: hex.count, by: 2).map { i in
            let s = hex.index(hex.startIndex, offsetBy: i)
            return String(hex[s..<hex.index(s, offsetBy: min(2, hex.count - i))])
        }.joined(separator: " ")
    }

    /// The server's realm is its own words: quoted, on one line and short, so it can't pass
    /// for Vane's (or macOS's) instructions under the real host name.
    package static func realmText(_ realm: String) -> String {
        let line = realm.components(separatedBy: .newlines).joined(separator: " ")
        return line.count > 40 ? String(line.prefix(40)) + "…" : line
    }
}
