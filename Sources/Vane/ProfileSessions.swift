import Foundation
import Network
import os

/// The proxies an extension set for each profile (`chrome.proxy`), as given to the profile's
/// data store. Kept here because asking `ProfileManager.dataStore(for:)` would create one.
/// A profile with none, and private windows, use macOS's, as their web views do.
package enum ProfileProxies {
    private struct Applied: Sendable {
        var revision = 0
        var proxies: [ProxyConfiguration] = []
    }
    private static let applied = OSAllocatedUnfairLock(initialState: [UUID: Applied]())

    package static func apply(_ proxies: [ProxyConfiguration], to profileID: UUID) {
        applied.withLock { all in
            all[profileID] = Applied(revision: (all[profileID]?.revision ?? 0) + 1, proxies: proxies)
        }
    }

    /// Goes up with every change, so a session made before it can be told apart.
    static func revision(for profileID: UUID) -> Int {
        applied.withLock { $0[profileID]?.revision ?? 0 }
    }

    static func proxies(for profileID: UUID) -> [ProxyConfiguration] {
        applied.withLock { $0[profileID]?.proxies ?? [] }
    }
}

extension URLSessionConfiguration {
    /// Sends a fetch Vane makes for a profile the way the profile's own pages go. A proxy that
    /// does not answer fails the fetch; it never goes direct instead.
    package func useProxies(of profileID: UUID) {
        let proxies = ProfileProxies.proxies(for: profileID)
        if !proxies.isEmpty { proxyConfigurations = proxies }
    }
}

/// One reused session per profile for one kind of fetch, made again when the profile's proxies
/// change. Ask for the session right before each fetch.
@MainActor package final class ProfileSessions {
    private let delegate: (any URLSessionDelegate)?
    private let configuration: @MainActor () -> URLSessionConfiguration
    private var current: [UUID: (revision: Int, session: URLSession)] = [:]
    /// Sessions a proxy change replaced. A fetch may still be entering one, so the last few are only
    /// invalidated at the end; extensions that change server all day would pile them up.
    private var replaced: [URLSession] = []

    package init(delegate: (any URLSessionDelegate)? = nil,
                 configuration: @escaping @MainActor () -> URLSessionConfiguration) {
        self.delegate = delegate
        self.configuration = configuration
    }

    deinit {
        for entry in current.values { entry.session.invalidateAndCancel() }
        for session in replaced { session.invalidateAndCancel() }
    }

    package func session(for profileID: UUID) -> URLSession {
        let revision = ProfileProxies.revision(for: profileID)
        if let known = current[profileID] {
            if known.revision == revision { return known.session }
            replaced.append(known.session)
            if replaced.count > 4 { replaced.removeFirst().finishTasksAndInvalidate() }
        }
        let configuration = self.configuration()
        configuration.useProxies(of: profileID)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        current[profileID] = (revision, session)
        return session
    }

    /// Ends every session. Call once nothing can start a fetch any more.
    func invalidate() {
        for entry in current.values { entry.session.invalidateAndCancel() }
        for session in replaced { session.invalidateAndCancel() }
    }
}
