import AppKit
import ImageIO
import Security
import UniformTypeIdentifiers
#if canImport(VaneCore)
import VaneCore
#endif

/// Site web apps: the XPC contract between Vane and the unsandboxed WebAppInstaller
/// service, and the bundle building the service does. Compiled into both (make-app.sh lists
/// this file for the service, as it does AppIconPersistence.swift for IconService).
///
/// The service is unsandboxed so the app it writes to ~/Applications carries no quarantine
/// and can be ad-hoc signed. Everything it is sent is checked here as untrusted input.
@objc package protocol VaneWebAppInstalling {
    /// `request` keys: name, bundleID, startURL, scope. `icon` is raw 1024² premultiplied sRGB
    /// RGBA (AppIconPersistence's wire format), never an encoded image. Replies with the
    /// installed app's path, or nil and an error message.
    func install(_ request: [String: String], icon: Data,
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

    /// Builds the app in a temporary folder next to `folder`, signs it, and moves it into
    /// `folder`. An app with the same bundle id already there is replaced (same name or not:
    /// the user may have renamed it); any other app keeps its name and this one gets " 2".
    static func build(template: URL, request: [String: String], icon: Data,
                      entitlements: URL, into folder: URL) throws -> URL {
        guard let rawName = request["name"], let bundleID = request["bundleID"],
              let startString = request["startURL"], let scopeString = request["scope"],
              let start = URL(string: startString), let scope = URL(string: scopeString),
              ["http", "https"].contains(start.scheme?.lowercased() ?? ""),
              ["http", "https"].contains(scope.scheme?.lowercased() ?? ""),
              WebAppRules.inScope(start, scope: scope),
              bundleID.hasPrefix(WebAppRules.bundlePrefix),
              bundleID.dropFirst(WebAppRules.bundlePrefix.count).allSatisfy({ "0123456789abcdef".contains($0) }),
              bundleID.count == WebAppRules.bundlePrefix.count + 12
        else { throw Failure(description: "invalid request") }
        let name = WebAppRules.fileName(rawName)
        guard let icns = icns(fromPixels: icon) else { throw Failure(description: "invalid icon") }

        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                 appropriateFor: folder, create: true)
        defer { try? fm.removeItem(at: scratch) }
        let app = scratch.appendingPathComponent(name + ".app")
        try fm.copyItem(at: template, to: app)
        // copyItem keeps extended attributes: a Vane.app dragged out of a downloaded disk
        // image would pass its quarantine to every file here, and Gatekeeper would then block
        // this ad-hoc signed app on first launch.
        removeQuarantine(app)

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

        // The explicit designated requirement names the bundle id rather than the cdhash, so
        // a rebuilt app is still the same app to the sandbox container and to TCC.
        try run("/usr/bin/codesign", ["--force", "--sign", "-",
                                      "-r", "=designated => identifier \"\(bundleID)\"",
                                      "--entitlements", entitlements.path, app.path])

        let target = destination(for: name, bundleID: bundleID, in: folder)
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: app)
        } else {
            try fm.moveItem(at: app, to: target)
        }
        // A rename by the user leaves the old copy under another name: drop it.
        for other in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        where other.pathExtension == "app" && other.lastPathComponent != target.lastPathComponent
            && Bundle(url: other)?.bundleIdentifier == bundleID {
            try? fm.trashItem(at: other, resultingItemURL: nil)
        }
        return target
    }

    static func removeQuarantine(_ root: URL) {
        var paths = [root.path]
        if let walk = FileManager.default.enumerator(atPath: root.path) {
            for case let rel as String in walk { paths.append(root.appendingPathComponent(rel).path) }
        }
        for path in paths { removexattr(path, "com.apple.quarantine", XATTR_NOFOLLOW) }
    }

    static func destination(for name: String, bundleID: String, in folder: URL) -> URL {
        let fm = FileManager.default
        var n = 1
        while true {
            let candidate = folder.appendingPathComponent((n == 1 ? name : "\(name) \(n)") + ".app")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            if Bundle(url: candidate)?.bundleIdentifier == bundleID { return candidate }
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

    private static func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        let message = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw Failure(description: "\(tool) failed: \(String(decoding: message, as: UTF8.self))")
        }
    }
}
