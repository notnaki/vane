import WebKit

/// uBlock's Chromium adapter eagerly reads ChromeSetting methods before it can
/// handle an unsupported setting. Expose only explicit failures, never pretend
/// to change browser privacy preferences. Vendor resources remain unchanged.
@MainActor package enum ExtensionMV2Compatibility {
    private static let idleWorlds = NSMapTable<WKUserContentController, NSMutableSet>(keyOptions: .weakMemory, valueOptions: .strongMemory)

    /// A cooperative timer fallback, not an assertion that WebKit reported idle.
    package static let idleScript = #"""
        (() => {
            if (typeof self.requestIdleCallback === 'function') return;
            const schedule = self.setTimeout.bind(self), cancel = self.clearTimeout.bind(self);
            const now = () => performance.now();
            Object.defineProperty(self, 'requestIdleCallback', {configurable:true, writable:true, value:(callback, options) => {
                if (typeof callback !== 'function') throw new TypeError('Idle callback must be a function');
                const queued = now(), supplied = Number(options?.timeout);
                const timeout = Number.isFinite(supplied) ? Math.max(0, supplied) : Infinity;
                return schedule(() => {
                    const start = now();
                    callback({didTimeout:start - queued >= timeout, timeRemaining:() => Math.max(0, 8 - (now() - start))});
                }, 0);
            }});
            Object.defineProperty(self, 'cancelIdleCallback', {configurable:true, writable:true, value:cancel});
        })();
        """#

    static func configureContentWorld(_ controller: WKUserContentController, context: WKWebExtensionContext) {
        let world = "WebExtension-" + context.uniqueIdentifier
        let configured = idleWorlds.object(forKey: controller) ?? NSMutableSet()
        guard !configured.contains(world) else { return }
        configured.add(world)
        idleWorlds.setObject(configured, forKey: controller)
        // WebKit names its extension content worlds by this installation ID.
        // The fallback reads no page data and exposes no extension permissions.
        controller.addUserScript(WKUserScript(source: idleScript, injectionTime: .atDocumentStart,
            forMainFrameOnly: false, in: .world(name: world)))
    }
}
