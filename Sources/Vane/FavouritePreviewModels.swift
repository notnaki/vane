import Foundation

/// Website sessions, never the independently authorized Live Folders account.
package enum FavouritePreviewService: String, CaseIterable, Identifiable, Sendable {
    case github, gmail, calendar
    package var id: String { rawValue }
    var title: String {
        switch self { case .github: "GitHub"; case .gmail: "Gmail"; case .calendar: "Google Calendar" }
    }
    package var host: String {
        switch self { case .github: "github.com"; case .gmail: "mail.google.com"; case .calendar: "calendar.google.com" }
    }
    static func resolve(_ url: URL) -> Self? {
        guard url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return nil }
        return allCases.first { $0.host == url.host?.lowercased() }
    }
}

package struct FavouritePreviewContext: Hashable, Sendable {
    package let profileID: UUID
    package let service: FavouritePreviewService
    /// Account slot is part of the routing identity, not proof of who is signed in.
    let route: String
    let authuser: String?

    package init?(profileID: UUID, url: URL) {
        guard let service = FavouritePreviewService.resolve(url) else { return nil }
        self.profileID = profileID
        self.service = service
        let prefix = service == .gmail ? "mail" : "calendar"
        let parts = url.pathComponents
        if service != .github, parts.count > 3, parts[1] == prefix, parts[2] == "u",
           parts[3].allSatisfy(\.isNumber), parts[3].count < 4, !parts[3].isEmpty {
            route = "/\(prefix)/u/\(parts[3])/"
        } else { route = service == .github ? "/" : "/\(prefix)/u/0/" }
        authuser = service == .github ? nil : URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "authuser" })?.value
    }

    var siteURL: URL {
        var components = URLComponents()
        components.scheme = "https"; components.host = service.host
        components.path = route
        if let authuser { components.queryItems = [URLQueryItem(name: "authuser", value: authuser)] }
        if service == .gmail { components.fragment = "inbox" }
        return components.url!
    }
    package var entryURL: URL {
        if service == .github {
            var components = URLComponents(string: "https://github.com/pulls")!
            // `involves:` leaves out a review you were asked for, as in a pull request folder.
            components.queryItems = [URLQueryItem(name: "q", value: "is:open is:pr (involves:@me OR review-requested:@me) sort:updated-desc")]
            return components.url!
        }
        if service == .calendar {
            var components = URLComponents(url: siteURL, resolvingAgainstBaseURL: false)!
            components.path = route + "r/agenda"
            return components.url!
        }
        return siteURL
    }
    var composeURL: URL? {
        guard service == .gmail else { return nil }
        var components = URLComponents(url: siteURL, resolvingAgainstBaseURL: false)!
        components.fragment = "inbox?compose=new"
        return components.url
    }
}

package struct FavouritePreviewItem: Identifiable, Equatable, Sendable {
    package var id: String { url.absoluteString }
    let title: String
    let subtitle: String
    package let url: URL
    var unread = false
    package var status: String?
    package var timeLabel: String?
    package var snippet: String?
    package var startsAt: Date?
    package var meetingURL: URL?

    package init(title: String, subtitle: String, url: URL, unread: Bool = false, status: String? = nil,
                 timeLabel: String? = nil, snippet: String? = nil, startsAt: Date? = nil, meetingURL: URL? = nil) {
        self.title = title; self.subtitle = subtitle; self.url = url; self.unread = unread; self.status = status
        self.timeLabel = timeLabel; self.snippet = snippet; self.startsAt = startsAt; self.meetingURL = meetingURL
    }
}

package struct FavouritePreviewSnapshot: Equatable, Sendable {
    let account: String
    let items: [FavouritePreviewItem]

    package init(account: String, items: [FavouritePreviewItem]) { self.account = account; self.items = items }
}

package enum FavouritePreviewResult: Equatable, Sendable {
    case ready(FavouritePreviewSnapshot), signedOut, unavailable
}

enum FavouritePreviewState: Equatable {
    case loading, ready(FavouritePreviewSnapshot), stale(FavouritePreviewSnapshot), signedOut, unavailable
}

package enum FavouritePreviewURL {
    static func https(_ raw: String) -> URL? {
        guard raw.count <= 4096, let url = URL(string: raw), url.scheme == "https",
              url.host != nil, url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { return nil }
        return url
    }
    package static func item(_ raw: String, service: FavouritePreviewService) -> URL? {
        guard let url = https(raw), url.host == service.host else { return nil }
        switch service {
        case .github:
            let parts = url.pathComponents
            guard parts.count == 5, parts[3] == "pull", Int(parts[4]) != nil else { return nil }
        case .gmail:
            guard url.path.hasPrefix("/mail/"), let fragment = url.fragment,
                  fragment.hasPrefix("inbox/"), fragment.count > 6,
                  !fragment.contains("?"), !fragment.contains("&") else { return nil }
        case .calendar:
            guard url.path.hasPrefix("/calendar/"),
                  url.path.contains("/eventedit/") || URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.contains(where: { $0.name == "eid" && $0.value?.isEmpty == false }) == true
            else { return nil }
        }
        return url
    }
    /// Only known web meeting destinations; custom schemes still go through site controls.
    package static func meeting(_ raw: String) -> URL? {
        guard let url = https(raw), let host = url.host?.lowercased(),
              host == "meet.google.com" || host == "teams.microsoft.com" || host == "teams.live.com"
                || host == "zoom.us" || host.hasSuffix(".zoom.us") || host.hasSuffix(".webex.com")
        else { return nil }
        return url
    }
}

/// No disk tier. Account identity or its unchanged, verified authentication session
/// is required even within the same profile/slot.
struct FavouritePreviewCache {
    struct Hit { let snapshot: FavouritePreviewSnapshot; let stale: Bool }
    private struct Key: Hashable { let context: FavouritePreviewContext; let account: String }
    private struct Entry { let snapshot: FavouritePreviewSnapshot; let at: Date; let session: FavouriteSessionFingerprint? }
    private var entries: [Key: Entry] = [:]
    static let ttl: TimeInterval = 120
    static let lifetime: TimeInterval = 600
    static let capacity = 12

    mutating func store(_ snapshot: FavouritePreviewSnapshot, context: FavouritePreviewContext, now: Date = .now, session: FavouriteSessionFingerprint? = nil) {
        // Replacing the account in a slot also retires its old data.
        entries = entries.filter { $0.key.context != context || $0.key.account == snapshot.account }
        entries[Key(context: context, account: snapshot.account)] = Entry(snapshot: snapshot, at: now, session: session)
        while entries.count > Self.capacity, let oldest = entries.min(by: { $0.value.at < $1.value.at })?.key {
            entries[oldest] = nil
        }
    }
    func lookup(context: FavouritePreviewContext, account: String, now: Date = .now) -> Hit? {
        guard !account.isEmpty, let entry = entries[Key(context: context, account: account)],
              now.timeIntervalSince(entry.at) < Self.lifetime else { return nil }
        return Hit(snapshot: entry.snapshot, stale: now.timeIntervalSince(entry.at) >= Self.ttl)
    }
    /// A previously verified account can be reused without waking a parked favourite,
    /// but only while that exact route still has the same authenticated session.
    func lookup(context: FavouritePreviewContext, session: FavouriteSessionFingerprint, now: Date = .now) -> Hit? {
        guard session.hasAuthentication(for: context.service),
              let entry = entries.first(where: { $0.key.context == context && $0.value.session == session })?.value,
              now.timeIntervalSince(entry.at) < Self.lifetime else { return nil }
        return Hit(snapshot: entry.snapshot, stale: now.timeIntervalSince(entry.at) >= Self.ttl)
    }
    mutating func invalidate(profileID: UUID) { entries = entries.filter { $0.key.context.profileID != profileID } }
    mutating func removeAll() { entries.removeAll() }
}
