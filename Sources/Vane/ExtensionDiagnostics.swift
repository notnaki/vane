import Foundation
import WebKit

/// Folder validation and host limitations, independent of installation consent.
@MainActor package enum ExtensionDiagnostics {
    package static let unsupportedAPIs: Set<String> = [
        "browser.runtime.sendNativeMessage", "browser.runtime.connectNative"
    ]
    package static let unsupportedPermissions: Set<String> = ["nativeMessaging"]
    package nonisolated static let unrecognized = "this WebKit version does not recognize this capability."
    package nonisolated static let notProvided = "Vane does not provide "

    /// Whether a limitation line means a feature is missing, not partly supported (issue #746).
    // ponytail: limitations persist as plain strings, so the check shares their wording.
    package nonisolated static func isUnsupported(_ limitation: String) -> Bool {
        limitation.contains(unrecognized) || limitation.contains(notProvided)
    }

    /// Successful background completion is required separately. A running page's
    /// script diagnostics stay visible without turning activation into a race.
    package static func blockingErrors(_ errors: [any Error], manifest: [String: Any]) -> [any Error] {
        displayErrors(errors, manifest: manifest).filter { !isRuntimeDiagnostic($0) && !isPartialExternallyConnectable($0) }
    }

    /// WebKit skips each unsupported `externally_connectable` pattern (such as a wildcard on
    /// a public suffix like `*.vercel.app`) and keeps the rest; Chrome ignores them too.
    /// Only those websites lose messaging, so this is a limitation, not an install failure.
    package static func isPartialExternallyConnectable(_ error: any Error) -> Bool {
        let value = error as NSError
        return value.domain == WKWebExtension.errorDomain && value.code == WKWebExtension.Error.invalidManifestEntry.rawValue
            && value.localizedDescription.contains("`externally_connectable`")
    }

    package static func runtimeErrors(_ errors: [any Error], manifest: [String: Any]) -> [any Error] {
        displayErrors(errors, manifest: manifest).filter { isRuntimeDiagnostic($0) }
    }

    private static func isRuntimeDiagnostic(_ error: any Error) -> Bool {
        let value = error as NSError
        // WebKit distinguishes ScriptExecutionError (7) from a failed
        // background load (6); the public SDK does not yet name code 7.
        // This excludes only reported runtime diagnostics, never errors
        // delivered by the required background-completion callback.
        return value.domain == WKWebExtensionContext.errorDomain && value.code == 7
    }

    /// Absent optional description metadata alone does not need attention.
    static func displayErrors(_ errors: [any Error], manifest: [String: Any]) -> [any Error] {
        errors.filter { error in
            let value = error as NSError
            return !(manifest["description"] == nil && value.domain == WKWebExtension.errorDomain
                && value.code == WKWebExtension.Error.invalidManifestEntry.rawValue
                && value.localizedDescription.contains("`description`"))
        }
    }

    package static func describe(_ errors: [any Error]) -> String {
        var seen: Set<String> = []
        return errors.flatMap { details($0, depth: 0) }.filter { seen.insert($0).inserted }.joined(separator: "\n")
    }

    private static func details(_ error: any Error, depth: Int) -> [String] {
        if error is ExtensionHost.Failure { return [error.localizedDescription] }
        let error = error as NSError
        var result = ["\(error.localizedDescription) [\(error.domain):\(error.code)]"]
        if let reason = error.localizedFailureReason { result.append(reason) }
        if let recovery = error.localizedRecoverySuggestion { result.append(recovery) }
        if depth < 3, let underlying = error.userInfo[NSUnderlyingErrorKey] as? any Error {
            result += details(underlying, depth: depth + 1)
        }
        return result
    }
}
