import Foundation

/// Hotel, airport and café Wi-Fi that wants a login first. Such a network intercepts plain
/// http and answers it with its login page, but https can only fail: a timeout, a refused
/// connection or someone else's certificate. With HTTPS-Only on, every address Vane loads is
/// https, so the login page never appears until you happen to load an http site.
///
/// When a page fails to connect, Vane asks Apple's captive-portal address over http, as macOS
/// does. If something other than Apple answers, the tab opens that address so the network
/// can show its login page, and HTTPS-Only steps aside until the network lets Apple answer.
@MainActor public enum CaptivePortal {
    /// Answers `Success` on an open network; a portal redirects it or answers with its own page.
    /// ATS allows this one host over http (`NSExceptionDomains` in make-app.sh and iOS/project.yml).
    public nonisolated static let probe = URL(string: "http://captive.apple.com/hotspot-detect.html")!

    /// A portal is in the way: HTTPS-Only lets main-frame http through until it's gone.
    public private(set) static var active = false
    private static var checking = false
    private static var opened: TimeInterval?

    /// The failures a portal causes. A DNS failure or no network at all is not one, and neither
    /// is a failed http load: a portal answers http (the check itself, its login page).
    public nonisolated static func mayBePortal(_ error: Error) -> Bool {
        let e = error as NSError
        guard (e.userInfo[NSURLErrorFailingURLErrorKey] as? URL)?.scheme?.lowercased() != "http" else { return false }
        return e.domain == NSURLErrorDomain && [
            NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
            NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
            NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateHasBadDate,
            NSURLErrorServerCertificateNotYetValid,
        ].contains(e.code)
    }

    /// Apple's page says Success. A redirect, or a page of the network's own, is a portal; an
    /// error (a proxy's 403, a 5xx) says nothing either way: nil.
    public nonisolated static func isPortal(status: Int, body: String) -> Bool? {
        switch status {
        case 300..<400: return true
        case 200: return !body.contains("<TITLE>Success</TITLE>")
        default: return nil
        }
    }

    /// After a page failed with `error`: if a portal is in the way, `open` gets the address
    /// to load so the network shows its login page, and says whether it did (a tab you've moved
    /// on from doesn't); otherwise `otherwise` runs. At most one check at a time.
    public static func check(after error: Error, open: @escaping @MainActor (URL) -> Bool,
                      otherwise: @escaping @MainActor () -> Void = {}) {
        // Checks again while a portal is up, so a login page you closed comes back on the next failure,
        // but not right after opening it: a login page that itself fails on https would loop.
        // Longer than a load's 60 s timeout, so a login page that times out can't loop either; uptime,
        // because joining a network can set the clock.
        // ponytail: a fixed 90 s window; per-tab tracking if a portal ever needs it sooner.
        let recent = opened.map { ProcessInfo.processInfo.systemUptime - $0 < 90 } ?? false
        guard mayBePortal(error), !checking, !(active && recent) else { return otherwise() }
        checking = true
        Task {
            let portal = await isPortalNow()
            checking = false
            guard portal == true else { return otherwise() }
            active = true
            // The 90 s only start once a login page is really up: a dropped answer mustn't hide the next one.
            if open(probe) { opened = ProcessInfo.processInfo.systemUptime }
        }
    }

    /// While a portal was in the way, each finished page checks again, so HTTPS-Only comes
    /// back as soon as the login went through.
    public static func recheck() {
        guard active, !checking else { return }
        checking = true
        Task {
            let portal = await isPortalNow()
            checking = false
            if portal == false { active = false }
        }
    }

    /// nil when the check itself couldn't complete (offline) or got an error: that says nothing either way.
    private static func isPortalNow() async -> Bool? {
        var request = URLRequest(url: probe, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5)
        request.httpShouldHandleCookies = false
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return isPortal(status: status, body: String(decoding: data, as: UTF8.self))
        } catch {
            return nil
        }
    }

    /// Redirects are not followed: a portal's redirect is itself the answer.
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpCookieStorage = nil
        return URLSession(configuration: c, delegate: NoRedirects(), delegateQueue: nil)
    }()
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}
