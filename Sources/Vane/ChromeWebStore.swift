import Foundation

package struct ChromeWebStore: Codable, Equatable, Sendable {
    package let id: String
    package var checkedAt: Date? = nil
    package var key: String { "/chrome-web-store/" + id }
    package var isValid: Bool { Self.validID(id) }
    package var listingURL: URL { URL(string: "https://chromewebstore.google.com/detail/" + id)! }

    package struct Failure: LocalizedError {
        package let detail: String
        package init(detail: String) { self.detail = detail }
        package var errorDescription: String? { detail }
    }

    package init(input: String) throws {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.validID(text) { id = text; return }
        guard let url = URL(string: text), Self.isStoreURL(url) else {
            throw Failure(detail: "Paste a Chrome Web Store extension link or its 32-letter extension ID.")
        }
        let parts = url.path.components(separatedBy: "/")
        guard (parts.count == 3 || parts.count == 4), parts[1] == "detail",
              let candidate = parts.last, Self.validID(candidate), !parts.dropFirst().contains("") else {
            throw Failure(detail: "Open an extension’s detail page in the Chrome Web Store and copy its link.")
        }
        id = candidate
    }

    package static func validID(_ id: String) -> Bool { id.utf8.count == 32 && id.utf8.allSatisfy { (97...112).contains($0) } }
    static func isStoreURL(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == "chromewebstore.google.com"
            && url.user == nil && url.password == nil && (url.port == nil || url.port == 443)
    }
}
