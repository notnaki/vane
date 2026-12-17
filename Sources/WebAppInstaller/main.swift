import AppKit
import CoreServices

/// The unsandboxed half of Add to Dock: builds, signs and places a site web app in
/// ~/Applications. Only the Vane.app that contains it may connect (its own designated
/// requirement, as IconService does), and it writes nowhere else.
final class WebAppInstaller: NSObject, NSXPCListenerDelegate, VaneWebAppInstalling {
    private let host: URL
    private let requirement: String

    init?(service: URL) {
        guard let host = WebAppBundle.hostBundle(for: service),
              let requirement = AppIconPersistence.signingRequirement(for: host) else { return nil }
        self.host = host
        self.requirement = requirement
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == getuid() else { return false }
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: VaneWebAppInstalling.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func install(_ request: [String: String], icon: Data,
                 withReply reply: @escaping @Sendable (String?, String?) -> Void) {
        // The real home, not a container: this service is unsandboxed, but be explicit.
        guard let home = getpwuid(getuid()).flatMap({ String(validatingCString: $0.pointee.pw_dir) }) else {
            reply(nil, "no home folder"); return
        }
        let folder = URL(fileURLWithPath: home).appendingPathComponent("Applications", isDirectory: true)
        let entitlements = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/WebApp.entitlements")
        do {
            let app = try WebAppBundle.build(template: WebAppBundle.template(in: host), request: request,
                                             icon: icon, entitlements: entitlements, into: folder)
            LSRegisterURL(app as CFURL, true)
            reply(app.path, nil)
        } catch {
            reply(nil, "\(error)")
        }
    }
}

guard let service = WebAppInstaller(service: Bundle.main.bundleURL) else { exit(1) }
let listener = NSXPCListener.service()
listener.delegate = service
listener.resume()
