import vane
import Foundation

extension CommandsHooks {
    /// Called from `installFeatures()` (Sources/VaneApp/Features.swift).
    package static func install() {
        topResult = { query, isPrivate, profileID, session in
            await InstantLinks.topResult(for: query, isPrivate: isPrivate, profileID: profileID, using: session)
        }
    }
}
