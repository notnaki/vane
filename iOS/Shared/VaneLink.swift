import Foundation

/// Vane's own links, used by widgets, controls, Shortcuts and other apps:
/// `vane://search` opens a new search, `vane://open?url=<http(s) url>` opens that page in a new tab.
enum VaneLink: Equatable {
    case search
    case open(URL)

    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "vane" else { return nil }
        switch url.host()?.lowercased() {
        case "search": self = .search
        case "open":
            guard let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value,
                  let page = URL(string: raw), ["http", "https"].contains(page.scheme?.lowercased() ?? ""), page.host() != nil
            else { return nil }
            self = .open(page)
        default: return nil
        }
    }

    var url: URL {
        switch self {
        case .search: return URL(string: "vane://search")!
        case .open(let page):
            var parts = URLComponents(string: "vane://open")!
            parts.queryItems = [URLQueryItem(name: "url", value: page.absoluteString)]
            return parts.url!
        }
    }
}
