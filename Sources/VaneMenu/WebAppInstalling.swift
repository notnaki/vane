import AppKit
import ImageIO
import Security
import UniformTypeIdentifiers
#if canImport(VaneCore)
import VaneCore
#endif
#if canImport(vane)
import vane
#endif

/// Site web apps: the XPC contract between Vane and the unsandboxed WebAppInstaller
/// service, and the bundle building the service does. Compiled into both (make-app.sh lists
/// this file for the service, as it does AppIconPersistence.swift for IconService).
///
/// The service is unsandboxed so the app it writes to ~/Applications carries no quarantine
/// and can be ad-hoc signed. Everything it is sent is checked here as untrusted input.
@objc package protocol VaneWebAppInstalling {
    /// `request` keys: name, bundleID, startURL, scope, and optionally replaces (the ids,
    /// space-separated, the same site and profile was installed under before). `icon` is raw
    /// 1024² premultiplied sRGB RGBA (AppIconPersistence's wire format), never an encoded
    /// image. Replies with the installed app's path and the designated requirement it was
    /// signed with (read before the app left the installer's own folder), or nils and an
    /// error message.
    func install(_ request: [String: String], icon: Data,
                 withReply reply: @escaping @Sendable (String?, String?, String?) -> Void)

    /// The `vane` command and the agents' skill (docs/CLI.md): `install` puts them in place, with
    /// the skill for exactly the agents said yes to; otherwise it only looks. Replies with
    /// `vane install --check`'s line, or nil and an error message. Takes no path, name or text:
    /// what goes where is the bundled `vane`'s own say.
    func agentTools(install: Bool, claudeCode: Bool, others: Bool,
                    withReply reply: @escaping @Sendable (String?, String?) -> Void)
}

package enum WebAppBundle {
    package static let serviceName = "io.github.notnaki.vane.WebAppInstaller"

    struct Failure: Error, CustomStringConvertible { let description: String }

    /// The template inside the Vane.app that contains `service`.
    static func template(in host: URL) -> URL {
        host.appendingPathComponent("Contents/Library/WebAppHost.app")
    }

    /// The Vane.app that embeds this service at Contents/XPCServices/<name>.xpc.
    static func hostBundle(for service: URL) -> URL? {
        let xpcServices = service.deletingLastPathComponent()
        let host = xpcServices.deletingLastPathComponent().deletingLastPathComponent()
        guard service.lastPathComponent == serviceName + ".xpc", xpcServices.lastPathComponent == "XPCServices",
              host.pathExtension == "app", !host.path.contains("/AppTranslocation/") else { return nil }
        return host
    }

    /// Runs the `vane` inside `host`, which knows where its link and skills go.
    static func agentTools(in host: URL, install: (claudeCode: Bool, others: Bool)?) -> (line: String?, error: String?) {
        let vane = host.appendingPathComponent("Contents/Helpers/vane").path
        do {
            if let install {
                let agents = (install.others ? ["general"] : []) + (install.claudeCode ? ["claude-code"] : [])
                try run(vane, ["install", "--only", agents.isEmpty ? "none" : agents.joined(separator: ",")])
            }
            return (try run(vane, ["install", "--check"]).trimmingCharacters(in: .whitespacesAndNewlines), nil)
        } catch let failure as RunFailure {
            let message = failure.message.trimmingCharacters(in: .whitespacesAndNewlines)
            return (nil, message.isEmpty ? "the vane command stopped before it was done" : message)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    /// What a copy of the template must be signed as. In a Developer ID build that is the
    /// service's own requirement (its signer) under the template's identifier; an ad-hoc
    /// build has only the template's own hash to go by.
    static func templateRequirement(service: String, template: String?) -> String? {
        let own = "identifier \"\(serviceName)\""
        guard service.contains(own) else { return template }
        return service.replacingOccurrences(of: own, with: "identifier \"\(WebAppRules.bundlePrefix)template\"")
    }

    /// Apps added before per-install ids, which take no links until their site is added again.
    package static func outdated(in folder: URL) -> [(id: String, name: String, url: URL)] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { app in
                guard app.pathExtension == "app", let info = info(app), info.scope != nil,
                      isWebAppID(info.id, hexDigits: 12) else { return nil }
                return (id: info.id, name: app.deletingPathExtension().lastPathComponent, url: app)
            }
            .sorted { $0.name < $1.name }
    }

    /// Builds the app in a temporary folder next to `folder`, signs it, and moves it into
    /// `folder`; returns where it went and its signature. An app already there with the same
    /// bundle id (or one of the `replaces` ids) and the same scope is replaced (same name or
    /// not: the user may have renamed it); any other app keeps its name and this one gets
    /// " 2". An app for another scope is never replaced: one under this very bundle id fails
    /// the install instead.
    static func build(template: URL, templateRequirement: String, request: [String: String], icon: Data,
                      entitlements: URL, into folder: URL) throws -> (app: URL, signature: String) {
        let replaced = (request["replaces"] ?? "").split(separator: " ").map(String.init)
        guard let rawName = request["name"], let bundleID = request["bundleID"],
              let startString = request["startURL"], let scopeString = request["scope"],
              let start = URL(string: startString), let scope = URL(string: scopeString),
              ["http", "https"].contains(start.scheme?.lowercased() ?? ""),
              ["http", "https"].contains(scope.scheme?.lowercased() ?? ""),
              WebAppRules.inScope(start, scope: scope),
              isWebAppID(bundleID, hexDigits: 32),
              replaced.allSatisfy({ isWebAppID($0, hexDigits: 12) || isWebAppID($0, hexDigits: 32) })
        else { throw Failure(description: "invalid request") }
        let name = WebAppRules.fileName(rawName)
        guard let icns = icns(fromPixels: icon) else { throw Failure(description: "invalid icon") }

        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let ids = Set([bundleID] + replaced)
        let existing = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "app" }
        if existing.contains(where: { info($0)?.id == bundleID && !replaceable($0, ids: ids, scope: scope) }) {
            throw Failure(description: "another site's app is installed under this id")
        }
        let scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: folder, create: true)
        defer { try? fm.removeItem(at: scratch) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scratch.path)
        let app = scratch.appendingPathComponent(name + ".app")
        try fm.copyItem(at: template, to: app)
        // copyItem keeps extended attributes: a Vane.app dragged out of a downloaded disk
        // image would pass its quarantine to every file here, and Gatekeeper would then block
        // this ad-hoc signed app on first launch.
        removeQuarantine(app)
        // The copy, not the original: what is checked is what gets signed.
        guard AppIconPersistence.verified(app, requirement: templateRequirement) else {
            throw Failure(description: "the web-app template in this copy of Vane is damaged")
        }

        let plistURL = app.appendingPathComponent("Contents/Info.plist")
        guard var plist = NSDictionary(contentsOf: plistURL) as? [String: Any] else {
            throw Failure(description: "template has no Info.plist")
        }
        plist["CFBundleIdentifier"] = bundleID
        plist["CFBundleName"] = String(name.prefix(15))
        plist["CFBundleDisplayName"] = name
        plist[WebAppRules.startKey] = start.absoluteString
        plist[WebAppRules.scopeKey] = scope.absoluteString
        plist[WebAppRules.versionKey] = plist["CFBundleVersion"] as? String ?? "1"
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL)
        let resources = app.appendingPathComponent("Contents/Resources")
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        try icns.write(to: resources.appendingPathComponent("AppIcon.icns"))

        // No explicit requirement: an ad-hoc signature's designated requirement is then its
        // cdhash, so the sandbox container and camera/microphone grants belong to this exact
        // build. A rebuild is a new app to them.
        try run("/usr/bin/codesign", ["--force", "--sign", "-", "--options", "runtime",
                                      "--entitlements", entitlements.path, app.path])
        // Read here, before the move, and sent back with the reply.
        guard let signature = AppIconPersistence.signingRequirement(for: app), signature.hasPrefix("cdhash H\"")
        else { throw Failure(description: "the signed app has no cdhash requirement") }
        // Checked whole before it can replace a working copy. Vane checks the same hash again
        // at the destination before it records the app or sends the login (WebApps.record).
        guard AppIconPersistence.verified(app, requirement: "identifier \"\(bundleID)\" and (\(signature))"),
              (try? Data(contentsOf: plistURL)) == data
        else { throw Failure(description: "the new app changed while it was being signed") }

        let target = destination(for: name, in: folder) { replaceable($0, ids: ids, scope: scope) }
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: app)
        } else {
            try fm.moveItem(at: app, to: target)
        }
        // A rename by the user, or the shorter id of an older install, leaves the old copy
        // under another name: drop it.
        for other in existing
        where other.lastPathComponent != target.lastPathComponent && replaceable(other, ids: ids, scope: scope) {
            try? fm.trashItem(at: other, resultingItemURL: nil)
        }
        return (target, signature)
    }

    static func isWebAppID(_ id: String, hexDigits: Int) -> Bool {
        id.hasPrefix(WebAppRules.bundlePrefix) && id.count == WebAppRules.bundlePrefix.count + hexDigits
            && id.dropFirst(WebAppRules.bundlePrefix.count).allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// Read from disk each time (Bundle caches by path, and this service outlives installs).
    static func info(_ app: URL) -> (id: String, scope: String?)? {
        guard let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let id = plist["CFBundleIdentifier"] as? String else { return nil }
        return (id, plist[WebAppRules.scopeKey] as? String)
    }

    /// One of `ids`, made for the same scope: the same web app, which this install updates.
    static func replaceable(_ app: URL, ids: Set<String>, scope: URL) -> Bool {
        guard let info = info(app), ids.contains(info.id), let theirs = info.scope.flatMap(URL.init(string:))
        else { return false }
        return theirs.absoluteString == scope.absoluteString
    }

    static func removeQuarantine(_ root: URL) {
        var paths = [root.path]
        if let walk = FileManager.default.enumerator(atPath: root.path) {
            for case let rel as String in walk { paths.append(root.appendingPathComponent(rel).path) }
        }
        for path in paths { removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW) }
    }

    static func destination(for name: String, in folder: URL, replacing: (URL) -> Bool) -> URL {
        let fm = FileManager.default
        var n = 1
        while true {
            let candidate = folder.appendingPathComponent((n == 1 ? name : "\(name) \(n)") + ".app")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            if replacing(candidate) { return candidate }
            n += 1
        }
    }

    /// Encode only: the raw pixels were checked for size, and no decoder runs on them.
    static func icns(fromPixels data: Data) -> Data? {
        let side = 1024
        guard data.count == side * side * 4, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.icns.identifier as CFString, 3, nil) else { return nil }
        for size in [1024, 256, 64] {
            guard let scaled = size == side ? image : scale(image, to: size, space: space) else { return nil }
            CGImageDestinationAddImage(dest, scaled, nil)
        }
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    private static func scale(_ image: CGImage, to size: Int, space: CGColorSpace) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        return ctx.makeImage()
    }

    private struct RunFailure: Error, CustomStringConvertible {
        let tool: String, message: String
        var description: String { "\(tool) failed: \(message)" }
    }

    @discardableResult
    private static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        // Each is a few lines at most, so reading one to its end can't block on the other.
        let out = Pipe(), err = Pipe()
        p.standardError = err
        p.standardOutput = out
        try p.run()
        let message = err.fileHandleForReading.readDataToEndOfFile()
        let output = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw RunFailure(tool: tool, message: String(decoding: message, as: UTF8.self))
        }
        return String(decoding: output, as: UTF8.self)
    }
}
