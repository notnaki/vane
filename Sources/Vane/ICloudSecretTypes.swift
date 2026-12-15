import Foundation
import VaneCore

extension Notification.Name {
    package static let vaneSecretsChanged = Notification.Name("VaneSecretsChanged")
}

/// The value types of iCloud secret sync that `vane`'s Keychain code produces
/// (`Passwords.iCloudSnapshot`, `AIKeys.iCloudSnapshot`). The sync engine itself,
/// `ICloudSecrets`, is in VanePasswords and names these through typealiases.
package enum ICloudSecretTypes {
    package enum Kind: String, Codable, Sendable { case passwords, aiKeys
        package var category: ICloudCategory { self == .passwords ? .passwords : .aiKeys }
    }

    package struct Identity: Hashable, Codable, Sendable {
        package var kind: Kind
        package var profileID: UUID?
        package var origin: String?
        package var account: String
        package static func password(profileID: UUID, origin: String, account: String) -> Self {
            .init(kind: .passwords, profileID: profileID, origin: origin, account: account)
        }
        package static func aiKey(account: String) -> Self { .init(kind: .aiKeys, account: account) }
        package func validate() throws {
            guard account.utf8.count <= 4096 else { throw Failure.invalidData }
            switch kind {
            case .passwords:
                guard let profileID, profileID != Profile.incognito.id,
                      let origin, let url = URL(string: origin), let parsed = PasswordOrigin(url: url),
                      parsed.url.absoluteString == origin, parsed != PasswordOrigin.gitHubIntegrationLegacy else {
                    throw Failure.invalidData
                }
            case .aiKeys:
                guard profileID == nil, origin == nil, !account.isEmpty else { throw Failure.invalidData }
            }
        }
    }

    package enum Failure: LocalizedError, Equatable {
        case unavailable, accountRequired, revoked, keychain(OSStatus), verification, invalidData, resetRequired(ICloudCategory), staleReview, authenticationDenied
        case revisionLimit(ICloudCategory)
        package var errorDescription: String? {
            switch self {
            case .unavailable: "iCloud Keychain sync needs a signed Vane build with its provisioned Keychain access group."
            case .accountRequired: "Confirm the Apple Account and review the local merge before syncing secrets."
            case .revoked: "Secret sync paused because its account or category changed."
            case .keychain: "Keychain could not complete secret sync. Unlock this Mac's Keychain and check iCloud Passwords & Keychain in System Settings, then try again."
            case .verification: "The iCloud Keychain copy could not be verified. Your local original was kept. Try syncing again."
            case .invalidData: "An iCloud Keychain item is unsupported or damaged. Your local credentials were kept."
            case .resetRequired(let category): "\(category.title) were removed from iCloud Keychain on another Mac. Sync is paused; deliberately enable this category again to merge local copies."
            case .staleReview: "This credential changed after it was reviewed. Sync again and review the current versions before choosing one."
            case .authenticationDenied: "Authentication was not completed. Try again and use your Mac login password if Touch ID is unavailable."
            // Remove-and-re-enable starts a fresh namespace holding one revision per credential.
            case .revisionLimit(let category): "\(category.title) have too many saved versions in iCloud Keychain to sync. Your local copies were kept. Remove \(category.title) in Settings → iCloud → Remove iCloud Data…, then turn it back on to start a compact copy."
            }
        }
    }
}
