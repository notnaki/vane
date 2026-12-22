import Foundation
import CryptoKit
import ExtensionResourceBridge
import Security
import WebKit
import vane

/// A resource view and synchronous bootstrap for MV3 navigator identity. Apple's system
/// WebKit still owns execution, HTTP user agents, storage and extension permissions.
@MainActor enum ExtensionWorkerIdentity {
    private static var association: UInt8 = 0

    private final class Runtime: NSObject {
        let identity: String
        let userScripts: Bool
        init(identity: String, userScripts: Bool) { self.identity = identity; self.userScripts = userScripts }
    }

    static func identity(of ext: WKWebExtension) -> String? { runtime(of: ext)?.identity }
    /// Whether its worker was given `chrome.userScripts`.
    static func userScripts(of ext: WKWebExtension) -> Bool { runtime(of: ext)?.userScripts == true }
    private static func runtime(of ext: WKWebExtension) -> Runtime? {
        objc_getAssociatedObject(ext, &association) as? Runtime
    }

    static func usesWorker(_ ext: WKWebExtension) -> Bool {
        (ext.manifest["manifest_version"] as? Int) == 3 && VaneExtensionUsesServiceWorker(ext)
    }

    /// Check exact bytes against the resource seal before adding any Vane code.
    /// Disk verification alone would leave a check/read race for signed sources.
    nonisolated static func validateSignedResources(_ resources: [String: Data], bundleURL: URL,
                                                    signatureHash: String) throws {
        var code: SecStaticCode?, info: CFDictionary?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString("anchor apple generic" as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSRestrictSymlinks), requirement) == errSecSuccess,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any], let hash = values[kSecCodeInfoUnique as String] as? Data,
              hash.map({ String(format: "%02x", $0) }).joined() == signatureHash else {
            throw ExtensionHost.Failure("The accepted Safari extension signature changed. Choose Update from App to review it.")
        }
        for (path, data) in resources {
            guard SecCodeValidateFileResource(code, ("Resources/" + path) as CFString, data as CFData, []) == errSecSuccess else {
                throw ExtensionHost.Failure("An accepted Safari extension resource does not match its signature. Choose Update from App.")
            }
        }
    }

    /// `safari`: a Safari app extension, whose worker gets no Chromium API scripts.
    /// `userScripts`: the user allowed its user scripts, so its worker has `chrome.userScripts`.
    static func prepare(_ original: WKWebExtension, resources originalResources: [String: Data],
                        manifest: [String: Any], userAgent: String, safari: Bool = false, userScripts: Bool = false) throws -> WKWebExtension {
        guard usesWorker(original) else { return original }
        guard let manifestBytes = originalResources["manifest.json"],
              let snapshotManifest = try JSONSerialization.jsonObject(with: manifestBytes) as? [String: Any],
              NSDictionary(dictionary: snapshotManifest).isEqual(to: manifest),
              let background = manifest["background"] as? [String: Any] else {
            throw ExtensionHost.Failure("The extension manifest changed while preparing its worker identity. Retry with the accepted source.")
        }
        let generated = background["service_worker"] == nil
        let declared = (background["service_worker"] as? String).map { [$0] }
            ?? (background["scripts"] as? [String] ?? [])
        guard !declared.isEmpty else { throw ExtensionHost.Failure("The extension has no worker script resource.") }
        let base = URL(string: "https://vane.invalid/")!
        let scripts = try declared.map { path -> URL in
            guard let components = URLComponents(string: path), components.scheme == nil, components.host == nil,
                  let url = URL(string: path, relativeTo: base)?.absoluteURL,
                  url.scheme == base.scheme, url.host == base.host, url.query == nil, url.fragment == nil,
                  originalResources[String(url.path.dropFirst())] != nil else {
                throw ExtensionHost.Failure("The extension background script must be a resource inside its own extension.")
            }
            return url
        }
        let modules = background["type"] as? String == "module"
        let paths = scripts.map { $0.path(percentEncoded: true) }
        let firstPath = String(scripts[0].path.dropFirst())
        let directory: String
        if !generated, let slash = firstPath.lastIndex(of: "/") { directory = String(firstPath[...slash]) }
        else { directory = "" }
        // Adjacent explicit wrappers preserve the worker's API base directory for
        // relative importScripts. Generated workers retain their virtual root.
        // Canonical vendor URLs preserve module identity, including entry cycles.
        let template = try bootstrap(userAgent: userAgent, token: "", safari: safari, userScripts: userScripts)
        let templateEntry = try entrySource(bootstrap: template, modulePath: modules ? "__VANE_IDENTITY_MODULE__" : nil, scripts: paths)
        var digest = SHA256()
        func include(_ data: Data) {
            var size = UInt64(data.count).bigEndian
            withUnsafeBytes(of: &size) { digest.update(data: Data($0)) }
            digest.update(data: data)
        }
        include(Data("Vane MV3 navigator resources 4 memory cache".utf8))
        include(Data(directory.utf8)); include(Data(template.utf8)); include(Data(templateEntry.utf8))
        // A Chrome package can ship a separate Safari code path that uses APIs its
        // Chrome manifest never requested. Change identity only in its isolated world.
        let chrome = try JSONSerialization.data(withJSONObject: ActAsChrome.chromeUA, options: [.fragmentsAllowed])
        let contentScript = """
        ;(() => {
          if (!/Safari\\//.test(navigator.userAgent) || /Chrom/.test(navigator.userAgent)) return;
          const ua = \(String(decoding: chrome, as: UTF8.self));
          Object.defineProperties(Navigator.prototype, {
            userAgent: {get: () => ua, configurable: true},
            appVersion: {get: () => ua.replace(/^Mozilla\\//, ''), configurable: true}
          });
        })();
        """ + "\n" + ExtensionChromiumGaps.contentScript
        include(Data(contentScript.utf8))
        for name in originalResources.keys.sorted() { include(Data(name.utf8)); include(originalResources[name]!) }
        let token = digest.finalize().map { String(format: "%02x", $0) }.joined()
        let modulePath = "__vane_worker_identity_" + token + ".mjs"
        let entryPath = directory + "__vane_worker_entry_" + token + ".js"
        var resources = originalResources
        guard resources[entryPath] == nil, !modules || resources[modulePath] == nil else {
            throw ExtensionHost.Failure("The extension conflicts with its worker identity resources.")
        }
        let shim = try bootstrap(userAgent: userAgent, token: token, safari: safari, userScripts: userScripts)
        if modules { resources[modulePath] = Data(shim.utf8) }
        resources[entryPath] = Data(try entrySource(bootstrap: shim, modulePath: modules ? modulePath : nil, scripts: paths).utf8)
        var runtimeManifest = manifest, runtimeBackground = background
        var entryURL = URLComponents()
        entryURL.path = "/" + entryPath
        runtimeBackground["service_worker"] = entryURL.percentEncodedPath
        if generated { runtimeBackground["preferred_environment"] = ["service_worker"] }
        runtimeManifest["background"] = runtimeBackground
        if !safari { adaptChromeManifest(&runtimeManifest, name: original.displayName) }
        // Content scripts read `chrome.runtime` constants WebKit lacks at their top level.
        // Vane's stand-in runs first in each declared group; vendor scripts stay unchanged.
        // MAIN-world groups run in the page's own world, where `chrome` is the page's.
        func isolated(_ group: [String: Any]) -> Bool {
            (group["world"] as? String)?.uppercased() != "MAIN" && !((group["js"] as? [String])?.isEmpty ?? true)
        }
        guard resources[ExtensionChromiumGaps.releasePath] == nil else {
            throw ExtensionHost.Failure("The extension conflicts with its worker identity resources.")
        }
        resources[ExtensionChromiumGaps.releasePath] = Data(ExtensionChromiumGaps.releaseFile.utf8)
        if safari, var groups = manifest["content_scripts"] as? [[String: Any]] {
            for index in groups.indices where isolated(groups[index]) {
                groups[index]["js"] = [ExtensionChromiumGaps.releasePath] + (groups[index]["js"] as? [String] ?? [])
            }
            runtimeManifest["content_scripts"] = groups
        }
        if !safari, var groups = manifest["content_scripts"] as? [[String: Any]] {
            let gapsPath = "__vane_content_gaps_" + token + ".js"
            if groups.contains(where: isolated) {
                guard resources[gapsPath] == nil else {
                    throw ExtensionHost.Failure("The extension conflicts with its worker identity resources.")
                }
                resources[gapsPath] = Data(contentScript.utf8)
            }
            for index in groups.indices {
                // WebKit's in-memory resource loader looks up content paths by key.
                for key in ["js", "css"] {
                    guard let paths = groups[index][key] as? [String] else { continue }
                    groups[index][key] = paths.map { path in
                        var relative = path[...]
                        while relative.hasPrefix("./") { relative = relative.dropFirst(2) }
                        let name = String(relative)
                        return originalResources[name] != nil ? name : path
                    }
                }
                if isolated(groups[index]), let js = groups[index]["js"] as? [String] { groups[index]["js"] = [gapsPath] + js }
            }
            runtimeManifest["content_scripts"] = groups
        }
        resources["manifest.json"] = try JSONSerialization.data(withJSONObject: runtimeManifest, options: [.sortedKeys])
        var error: NSError?
        guard let ext = VaneCreateResourceExtension(resources, &error) else {
            throw error ?? ExtensionHost.Failure("Extension worker identity initialization is unavailable.")
        }
        objc_setAssociatedObject(ext, &association, Runtime(identity: userAgent, userScripts: userScripts), .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return ext
    }

    nonisolated static func chromeExtensionMatch(_ pattern: String) -> Bool {
        let prefix = "chrome-extension://", suffix = "/*"
        guard pattern.hasPrefix(prefix), pattern.hasSuffix(suffix) else { return false }
        return ChromeWebStore.validID(String(pattern.dropFirst(prefix.count).dropLast(suffix.count)))
    }

    private static func adaptChromeManifest(_ manifest: inout [String: Any], name: String?) {
        if var commands = manifest["commands"] as? [String: Any],
           let action = commands["_execute_action"] as? [String: Any], action.isEmpty, manifest["action"] != nil {
            // Some system WebKit versions reject an action command without fields.
            commands["_execute_action"] = ["description": name ?? "Extension action"]
            manifest["commands"] = commands
        }
        if let groups = manifest["web_accessible_resources"] as? [[String: Any]] {
            manifest["web_accessible_resources"] = groups.compactMap { group -> [String: Any]? in
                guard let matches = group["matches"] as? [String], matches.contains(where: chromeExtensionMatch) else {
                    return group
                }
                // WebKit cannot match another Chrome extension's origin. Never turn
                // an extension-only resource group into an unrestricted one.
                let webMatches = matches.filter { !chromeExtensionMatch($0) }
                guard !webMatches.isEmpty else { return nil }
                var adapted = group
                adapted["matches"] = webMatches
                return adapted
            }
        }
    }

    /// Vendor scripts remain separate, unmodified Scripts or canonical Modules.
    /// Keep their parsing/directive semantics and let native loading enforce CSP.
    static func entrySource(bootstrap: String, modulePath: String?, scripts: [String]) throws -> String {
        if let modulePath {
            return "import '/\(modulePath)';\n" + (try scripts.map { path in
                let literal = try JSONSerialization.data(withJSONObject: path, options: [.fragmentsAllowed])
                return "import \(String(decoding: literal, as: UTF8.self));"
            }).joined(separator: "\n") + "\n"
        }
        let paths = try JSONSerialization.data(withJSONObject: scripts)
        return bootstrap + "\nimportScripts(...\(String(decoding: paths, as: UTF8.self)));\n"
    }

    static func bootstrap(userAgent: String, token: String, safari: Bool = false, userScripts: Bool = false) throws -> String {
        let config = try JSONSerialization.data(withJSONObject: ["ua": userAgent, "token": token], options: [.sortedKeys])
        return """
        ;(() => {
          if (typeof ServiceWorkerGlobalScope === 'undefined' || !(globalThis instanceof ServiceWorkerGlobalScope)) return;
          const config = \(String(decoding: config, as: UTF8.self));
          const marker = Symbol.for('vane.worker.identity.' + config.token);
          if (!globalThis[marker]) {
            const proto = WorkerNavigator.prototype;
            Object.defineProperties(proto, {
              userAgent: {get: () => config.ua, configurable: true},
              appVersion: {get: () => config.ua.replace(/^Mozilla\\//, ''), configurable: true}
            });
            if (navigator.userAgent !== config.ua) throw new Error('Vane worker identity bootstrap failed');
            Object.defineProperty(globalThis, marker, {value: true});
          }
          if (navigator.userAgent !== config.ua) throw new Error('Vane worker identity bootstrap failed');
        })();
        """ + "\n" + (safari ? ExtensionChromiumGaps.safariFlag + "\n" : "") + (userScripts ? ExtensionUserScriptsAPI.flag + "\n" : "")
            + ExtensionIdentityAPI.script + "\n" + ExtensionDebuggerAPI.script + "\n" + ExtensionTabGroupsAPI.script
            + "\n" + ExtensionChromiumGaps.script + "\n" + ExtensionSidePanelAPI.script
    }

}
