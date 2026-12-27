import Foundation
import WebKit
import vane

extension ExtensionHost {
    /// A credentialed request from the extension to a site it may access, sent with the
    /// profile's cookies as Chrome sends them; cookies the reply sets land in the profile.
    /// Null when the extension may not access the site: the page then fetches as WebKit does.
    /// Redirects are followed here, one hop at a time, so each hop carries only its own
    /// site's cookies and a hop to a site the extension may not access fails.
    // ponytail: the whole body arrives at once; stream over the bridge if an extension
    // reads a credentialed event stream.
    package func credentialedFetch(_ arguments: [String: Any], for context: WKWebExtensionContext) async throws -> Any {
        func allowed(_ url: URL) -> Bool {
            ["http", "https"].contains(url.scheme?.lowercased()) && url.host != nil
                && [.grantedExplicitly, .grantedImplicitly].contains(context.permissionStatus(for: url))
        }
        guard var url = (arguments["url"] as? String).flatMap(URL.init(string:)), allowed(url),
              let store = controller.configuration.defaultWebsiteDataStore else { return NSNull() }
        var method = arguments["method"] as? String ?? "GET"
        var body = (arguments["body"] as? String).flatMap { Data(base64Encoded: $0) }
        let origin = "chrome-extension://" + chromeID(of: context, path: loaded.first { $0.context === context }?.path).id
        let first = ExtensionDebuggerAPI.origin(of: url)
        // As the Fetch spec drops them: body headers once the body is, credentials off-origin.
        var dropped: Set<String> = ["cookie", "host", "content-length", "origin"]
        for _ in 0..<20 {
            var request = URLRequest(url: url)
            request.httpMethod = method
            for case let pair as [String] in arguments["headers"] as? [Any] ?? [] where pair.count == 2
                && !dropped.contains(pair[0].lowercased()) {
                request.setValue(pair[1], forHTTPHeaderField: pair[0])
            }
            if let ua = arguments["ua"] as? String { request.setValue(ua, forHTTPHeaderField: "User-Agent") }
            // As Chrome: a site that checks who asks would refuse a read that names the extension.
            if !["GET", "HEAD"].contains(method.uppercased()) { request.setValue(origin, forHTTPHeaderField: "Origin") }
            request.httpBody = body
            let cookies = Self.cookies(await store.httpCookieStore.allCookies(), for: url)
            if !cookies.isEmpty { request.setValue(HTTPCookie.requestHeaderFields(with: cookies)["Cookie"], forHTTPHeaderField: "Cookie") }
            let (data, response) = try await fetchSession.data(for: request, delegate: NoRedirects.shared)
            guard let http = response as? HTTPURLResponse else { throw Failure("The site sent no HTTP response.") }
            let fields = http.allHeaderFields.reduce(into: [String: String]()) { $0["\($1.key)"] = "\($1.value)" }
            for cookie in Self.storable(fields, from: url) {
                await store.httpCookieStore.setCookie(cookie)
            }
            if [301, 302, 303, 307, 308].contains(http.statusCode),
               let next = http.value(forHTTPHeaderField: "Location").flatMap({ URL(string: $0, relativeTo: url)?.absoluteURL }) {
                if let redirect = arguments["redirect"] as? String, redirect != "follow" {
                    return ["redirected": redirect, "url": url.absoluteString]
                }
                guard allowed(next) else { throw Failure("Redirected to a site the extension may not access.") }
                if (http.statusCode == 303 && method.uppercased() != "HEAD")
                    || ([301, 302].contains(http.statusCode) && method.uppercased() == "POST") {
                    method = "GET"
                    body = nil
                    dropped.formUnion(["content-type", "content-encoding", "content-language", "content-location"])
                }
                if ExtensionDebuggerAPI.origin(of: next) != first { dropped.insert("authorization") }
                url = next
                continue
            }
            return ["status": http.statusCode, "statusText": http.statusCode == 200 ? "OK" : HTTPURLResponse.localizedString(forStatusCode: http.statusCode).capitalized,
                    "headers": fields.filter { $0.key.lowercased() != "set-cookie" }.map { [$0.key, $0.value] },
                    "body": data.base64EncodedString(), "url": url.absoluteString]
        }
        throw Failure("Too many redirects.")
    }

    /// The profile's cookies a request to `url` carries: domain, path (on a `/` boundary),
    /// secure and expiry, as RFC 6265 matches them.
    nonisolated static func cookies(_ all: [HTTPCookie], for url: URL) -> [HTTPCookie] {
        guard let host = url.host?.lowercased() else { return [] }
        let raw = url.path(percentEncoded: true)
        let secure = securelyReached(url), path = raw.isEmpty ? "/" : raw
        return all.filter { cookie in
            let domain = cookie.domain.lowercased()
            let hostMatches = domain.hasPrefix(".") ? host == domain.dropFirst() || host.hasSuffix(domain) : host == domain
            let pathMatches = path == cookie.path || (path.hasPrefix(cookie.path)
                && (cookie.path.hasSuffix("/") || path.dropFirst(cookie.path.count).first == "/"))
            return hostMatches && pathMatches && (!cookie.isSecure || secure) && (cookie.expiresDate ?? .distantFuture) > Date()
        }
    }

    /// https, or the local machine, which Chrome also counts as secure for cookies.
    nonisolated static func securelyReached(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return url.scheme?.lowercased() == "https" || ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
            || host.hasSuffix(".localhost")
    }

    /// The cookies a response's headers set that the site may set (see below). Foundation
    /// gives a cookie with no Path attribute the request's directory, so the headers are
    /// read a second time against a deeper path: a cookie that is still at `/` there
    /// named `Path=/` itself.
    nonisolated static func storable(_ fields: [String: String], from url: URL) -> [HTTPCookie] {
        // Read as https where the local machine counts as secure: some Foundation versions
        // drop a Secure cookie that arrives over plain http even from localhost.
        var read = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if securelyReached(url) { read?.scheme = "https" }
        let parsed = read?.url ?? url
        var deeper = read
        deeper?.path = "/path/probe"
        let rooted = deeper?.url.map { HTTPCookie.cookies(withResponseHeaderFields: fields, for: $0) } ?? []
        return storable(HTTPCookie.cookies(withResponseHeaderFields: fields, for: parsed), from: url,
                        explicitRootPath: Set(rooted.filter { $0.path == "/" }.map(\.name)))
    }

    /// The response cookies a site may set, as a browser keeps them (RFC 6265 and the
    /// cookie prefixes draft): the cookie's domain must domain-match the responding host and
    /// be no wider than its registrable domain; a Secure cookie needs https (or the local
    /// machine); `__Secure-` needs Secure; `__Host-` needs Secure, no Domain attribute and
    /// an explicit `Path=/` (its name in `explicitRootPath`).
    nonisolated static func storable(_ cookies: [HTTPCookie], from url: URL, explicitRootPath: Set<String>) -> [HTTPCookie] {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return [] }
        let secure = securelyReached(url)
        let address = host.contains(":") || host.split(separator: ".").allSatisfy { $0.allSatisfy(\.isNumber) }
        let site = TidyTabs.registrableDomain(host)
        return cookies.filter { cookie in
            let raw = cookie.domain.lowercased(), hostOnly = !raw.hasPrefix(".")
            let domain = hostOnly ? raw : String(raw.dropFirst())
            let matches = domain == host
                || (!address && host.hasSuffix("." + domain) && domain.contains(".")
                    && (domain == site || domain.hasSuffix("." + site)))
            guard matches, !cookie.isSecure || secure else { return false }
            if cookie.name.lowercased().hasPrefix("__secure-") { return cookie.isSecure }
            if cookie.name.lowercased().hasPrefix("__host-") {
                return cookie.isSecure && hostOnly && cookie.path == "/" && explicitRootPath.contains(cookie.name)
            }
            return true
        }
    }

    /// Hands each redirect back to `credentialedFetch` instead of following it.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        static let shared = NoRedirects()
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}
