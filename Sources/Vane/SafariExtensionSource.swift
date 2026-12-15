import AppKit

/// Only identities obtained from Apple-anchored, resource-verified code signatures
/// become Safari runtime IDs. Info.plist team claims and loose manifests never do.
package struct SafariExtensionSource: Codable, Equatable, Sendable {
    package init(appBundleID: String, extensionBundleID: String, teamID: String, appPath: String, signatureHash: String) {
        self.appBundleID = appBundleID; self.extensionBundleID = extensionBundleID; self.teamID = teamID; self.appPath = appPath; self.signatureHash = signatureHash
    }
    package let appBundleID: String
    package let extensionBundleID: String
    package let teamID: String
    package var appPath: String
    package let signatureHash: String

    package var runtimeID: String { "\(extensionBundleID) (\(teamID))" }
    package var key: String { "/safari-extension/\(teamID)/\(extensionBundleID)" }
    package var isValid: Bool {
        Self.validBundleID(appBundleID) && Self.validBundleID(extensionBundleID)
            && teamID.range(of: #"^[A-Z0-9]{10}$"#, options: .regularExpression) != nil
            && signatureHash.range(of: #"^[a-f0-9]{40,128}$"#, options: .regularExpression) != nil
            && appPath.hasPrefix("/") && URL(fileURLWithPath: appPath).pathExtension.lowercased() == "app"
    }

    package func matches(_ other: Self) -> Bool {
        appBundleID == other.appBundleID && extensionBundleID == other.extensionBundleID && teamID == other.teamID
    }

    package static func validBundleID(_ value: String) -> Bool {
        value.count <= 255 && value.range(of: #"^[A-Za-z0-9][A-Za-z0-9-]*(\.[A-Za-z0-9][A-Za-z0-9-]*)+$"#, options: .regularExpression) != nil
    }
}
