import AppKit
import SwiftUI
import WebKit
import vane

extension ExtensionHooks {
    /// Connects `vane`'s extension hooks to the APIs and manager here. Called by `installFeatures()`.
    package static func install() {
        // WebKit requires registration before assigning a non-default extension base URL.
        WKWebExtension.MatchPattern.registerCustomURLScheme("safari-web-extension")
        ExtensionStartup.watchSleep()
        restoreSettings = { ExtensionChromeSettings.restore(profileID: $0) }
        configure = {
            // In this order: the tab groups script runs ahead of the stand-ins, which leave a
            // namespace that is already there alone.
            ExtensionMV2Compatibility.configure($0)
            ExtensionIdentityAPI.configure($0)
            ExtensionDebuggerAPI.configure($0)
            ExtensionTabGroupsAPI.configure($0)
            ExtensionChromiumGaps.configure($0)
        }
        adoptDelegate = { $0.controller.delegate = $0 }
        sharedPage = { ExtensionHost.sharedPage($0, of: $1) }
        openOptions = { try await $0.webExtensionController($0.controller, openOptionsPageFor: $1) }
        loaded = { host, context in
            // Settings it set apply again; an engine's voices are offered (ExtensionChromeSettings, ExtensionSpeech).
            ExtensionChromeSettings.loaded(owner: context.uniqueIdentifier, profileID: host.profileID, manifest: context.webExtension.manifest)
            if ExtensionStartup.state(owner: context.uniqueIdentifier, profileID: host.profileID).panelOnAction {
                host.sidePanelsOnAction.insert(ObjectIdentifier(context))
            }
            ExtensionSpeech.shared.loaded(owner: host.notificationOwner(context), profileID: host.profileID,
                                          extensionID: host.chromeID(of: context, path: host.path(of: context)).id, manifest: context.webExtension.manifest,
                                          wake: { [weak context] in context?.loadBackgroundContent { _ in } })
        }
        unloaded = { host, context in
            (host.features[ObjectIdentifier(ExtensionWebSockets.self)] as? ExtensionWebSockets)?.close(owner: ObjectIdentifier(context))
            ExtensionChromeSettings.unloaded(owner: context.uniqueIdentifier, profileID: host.profileID,
                                             returning: host.startingIDs.contains(context.uniqueIdentifier))
            ExtensionSystem.release(owner: host.notificationOwner(context))
            ExtensionSpeech.shared.unloaded(owner: host.notificationOwner(context))
        }
        settled = { ExtensionChromeSettings.settle(profileID: $0.profileID, starting: $0.startingIDs) }
        removed = {
            ExtensionChromeSettings.removed(owner: $0, profileID: $1)
            ExtensionStartup.removed(owner: $0, profileID: $1)
        }
        safariPageFlag = { ExtensionChromiumGaps.safariPageFlag(hosts: $0) }
        isWebKitRepair = { url, base in ExtensionChromiumGaps.Request(url, base: base).map(ExtensionHost.isWebKitRepair) ?? false }
        answer = { host, url, tab, context in
            guard let request = ExtensionChromiumGaps.Request(url, base: context.baseURL) else { return nil }
            let result: Result<Any, any Error>
            do { result = .success(try await host.answer(request, tab: tab, for: context)) } catch { result = .failure(error) }
            return ExtensionChromiumGaps.reply(result)
        }
        // The frame relay goes in even with nothing installed yet: a tab's web view keeps the
        // scripts it was made with, and an extension installed later still frames pages in it.
        webPageScript = { ExtensionChromiumGaps.frameScript + (ExtensionChromiumGaps.webPageScript($0) ?? "") }
        minimumFontSize = { ExtensionChromeSettings.minimumFontSize($0) }
        proxySignIn = { await ExtensionChromeSettings.proxySignIn($0, profileID: $1, url: $2) }
        proxySignedIn = { ExtensionChromeSettings.proxySignedIn($0, profileID: $1, user: $2, password: $3) }
        forcedContentSetting = { ExtensionContentSettings.forced(scope: $0, type: $1, effective: $2) }
        workerIdentity = { ExtensionWorkerIdentity.identity(of: $0) }
        workerUserScripts = { ExtensionWorkerIdentity.userScripts(of: $0) }
        prepareWorker = { original, folder, store, bundleURL, signatureHash, manifest, userAgent, safari, userScripts in
            guard ExtensionWorkerIdentity.usesWorker(original) else { return original }
            let resources = try await Task.detached(priority: .utility) {
                let resources = try store.resources(in: folder)
                if let bundleURL, let signatureHash {
                    try ExtensionWorkerIdentity.validateSignedResources(resources, bundleURL: bundleURL, signatureHash: signatureHash)
                }
                return resources
            }.value
            return try ExtensionWorkerIdentity.prepare(original, resources: resources, manifest: manifest, userAgent: userAgent,
                                                       safari: safari, userScripts: userScripts)
        }
        closeManagement = { ExtensionManagement.close(for: $0) }
        showManagement = { ExtensionManagement.show(for: $0) }
        openManagement = { ExtensionManagement.openPage(for: $0, selecting: $1, from: $2) }
        showDetails = { ExtensionManagement.showDetails($0, title: $1) }
        managementPage = { AnyView(ExtensionManagementView(host: $0, inTab: true, openStore: $1, pending: $2)) }
        begin = { $0.begin($1) }
        scheduleStoreUpdates = { $0.scheduleStoreUpdates() }
        restartStaleWorkers = { $0.restartStaleWorkers() }
        enablePath = { await $0.enableReporting(path: $1) }
        removePath = { $0.removeReporting(path: $1) }
        chooseStoreInstall = { $0.chooseStoreInstallNow() }
        chooseAndInstall = { $0.runInstallPanel(updating: $1) }
        storeInstallMessage = { ChromeWebStorePage.receive($0, tab: $1) }
        askAccess = { ExtensionHost.accessAlert($0, $1).runModal() == .alertSecondButtonReturn }
        sidePanelRequest = { host, url, tab, store, context in
            guard let request = ExtensionSidePanelAPI.Request(url, base: context.baseURL) else { return false }
            try host.perform(request, tab: tab, store: store, for: context)
            return true
        }
        placeTab = { host, tab, index, store in try? host.tabGroups.moveTabs([tab], to: index, in: store) }
        tabGroupsRequest = { host, request, tab, window, context in
            ExtensionHost.keepAwake(context, during: request.operation)
            return try await host.tabGroups.handle(request, tab: tab, window: window, contexts: host.installed,
                                            for: context) { [debugger = host.debugger] in debugger.reply($0, for: context) }
        }
    }
}

extension ExtensionHost {
    /// The object of this type kept for this host, made on first use.
    private func feature<T: AnyObject>(_ make: () -> T) -> T {
        if let hit = features[ObjectIdentifier(T.self)] as? T { return hit }
        let fresh = make()
        features[ObjectIdentifier(T.self)] = fresh
        return fresh
    }
    /// `chrome.downloads` over the profile's list; see ExtensionDownloads.swift.
    var downloads: ExtensionDownloads { feature { ExtensionDownloads(profileID: profileID) } }
    /// Chrome's APIs over bookmarks, history and the rest; see ExtensionBrowsingAPIs.swift.
    var browsing: ExtensionBrowsing { feature { ExtensionBrowsing(profileID: profileID) } }
    var webSockets: ExtensionWebSockets { feature { ExtensionWebSockets(profileID: profileID) } }

    /// What the stand-ins script still asks for in a Safari app extension.
    static func isWebKitRepair(_ request: ExtensionChromiumGaps.Request) -> Bool {
        request.operation == "fetch" || request.operation.hasPrefix("ws.")
    }

    /// `tab`: the tab WebKit resolved from the call's `openerTabId`, one the extension may see.
    func answer(_ request: ExtensionChromiumGaps.Request, tab: ExtTab?, for context: WKWebExtensionContext) async throws -> Any {
        let key = ObjectIdentifier(context), arguments = request.arguments
        // The stand-ins are MV3-only, and so is the review that names their permissions
        // (`ExtensionAccess.vaneProvided(by:)`): an MV2 page reaching the bridge by URL gets
        // only the WebKit repairs.
        guard context.webExtension.manifest["manifest_version"] as? Int == 3
              || Self.isWebKitRepair(request) || request.operation == "contexts" else {
            throw Failure("Vane does not answer \(request.operation) for Manifest V2 extensions.")
        }
        Self.keepAwake(context, during: request.operation)
        switch request.operation {
        case "rules.begin", "rules.end":
            guard let count = Self.installingRules[key] else { return false }
            Self.installingRules[key] = request.operation == "rules.begin" ? count + 1 : max(0, count - 1)
            return true
        case "contexts":
            return extensionContexts(context)
        case "permissions.request":
            return try await requestSites(arguments["origins"] as? [String] ?? [], for: context)
        case "offscreenCreate", "offscreenHas", "offscreenClose":
            guard Set(context.webExtension.manifest["permissions"] as? [String] ?? []).contains("offscreen") else {
                throw Failure("This extension has not requested the offscreen permission.")
            }
            switch request.operation {
            case "offscreenHas":
                // A document still loading is not there yet, as in Chrome.
                return offscreenDocuments[key]?.loaded == true
            case "offscreenClose":
                guard let document = offscreenDocuments.removeValue(forKey: key) else { throw Failure("No current offscreen document.") }
                document.web.stopLoading()
                return NSNull()
            default:
                // A pending document counts: Chrome rejects a second create while one loads.
                guard offscreenDocuments[key] == nil else { throw Failure("Only a single offscreen document may be created.") }
                // `page` keeps the document inside the extension; the stand-in sends its path.
                guard let url = (arguments["url"] as? String).flatMap({ ExtensionSidePanelAPI.page($0, base: context.baseURL) }),
                      let cfg = context.webViewConfiguration else { throw Failure("Invalid offscreen document URL.") }
                // WebKit suspends an idle windowless page, and with it the worker in the same
                // process. It runs as normal instead, as in Chrome: idle, it costs next to
                // nothing. `cfg` is a copy, its preferences too, so the extension's other
                // pages keep WebKit's default.
                cfg.preferences.inactiveSchedulingPolicy = .none
                let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: cfg)
                userAgent.track(web)
                web.isInspectable = Settings.inspectorEnabled
                let document = OffscreenDocument(web, base: context.baseURL)
                // A crashed WebContent process takes the document with it; the next create makes a new one.
                document.terminated = { [weak self, weak document] in
                    if let self, let document, offscreenDocuments[key] === document { offscreenDocuments[key] = nil }
                }
                offscreenDocuments[key] = document
                // WebKit suspends audio in a page with no window; an invisible ordered host lets it play.
                if (arguments["reasons"] as? [String] ?? []).contains("AUDIO_PLAYBACK") { document.host = PreviewHostWindow(content: web) }
                // Chrome closes a document kept only for audio once it has been silent 30 seconds.
                if Set(arguments["reasons"] as? [String] ?? []) == ["AUDIO_PLAYBACK"] {
                    document.closeWhenSilent { [weak self, weak document] in
                        guard let self, let document, offscreenDocuments[key] === document else { return }
                        offscreenDocuments[key] = nil
                        document.web.stopLoading()
                    }
                }
                // Chrome resolves once the document has loaded, so its listeners are there for
                // the extension's next message.
                let loaded = await document.load(url)
                guard loaded, offscreenDocuments[key] === document else {
                    if offscreenDocuments[key] === document { offscreenDocuments[key] = nil }
                    web.stopLoading()
                    throw Failure("The offscreen document could not be loaded.")
                }
                return NSNull()
            }
        case "fetch":
            return try await credentialedFetch(arguments, for: context)
        case let operation where operation.hasPrefix("notifications."):
            guard (context.webExtension.manifest["permissions"] as? [String])?.contains("notifications") == true else {
                throw Failure("The extension does not declare the notifications permission.")
            }
            return try await ExtensionNotifications.answer(operation, arguments, owner: notificationOwner(context),
                                                           name: context.webExtension.displayName ?? "Extension",
                                                           wake: { [weak context] in context?.loadBackgroundContent { _ in } })
        case let operation where operation.hasPrefix("downloads."):
            guard ExtensionDownloadsAPI.declared(context.webExtension.manifest) else {
                throw Failure("This extension has not requested the downloads permission.")
            }
            return try await downloads.answer(String(operation.dropFirst("downloads.".count)), arguments, for: context,
                extensionID: chromeID(of: context, path: loaded.first { $0.context === context }?.path).id,
                window: frontmostStore?.window) { [unowned self] in hasOwnPageGesture(context) }
        case let operation where ExtensionBrowsing.handles(operation):
            return try await browsing.answer(operation, arguments, tab: tab, for: context) { [unowned self] in
                myFocusedStore.flatMap { $0.isPrivate || $0.isLittle ? nil : $0 } ?? myStores.first { !$0.isPrivate && !$0.isLittle }
                    ?? Windows.open(profile: ProfileManager.shared.profiles.first { $0.id == profileID })
            }
        case let operation where operation.hasPrefix("settings.content."):
            guard ExtensionDownloadsAPI.declared(context.webExtension.manifest, ExtensionContentSettings.permission) else {
                throw Failure("This extension has not requested the contentSettings permission.")
            }
            return try ExtensionContentSettings.answer(String(operation.dropFirst("settings.content.".count)), arguments,
                                                       owner: context.uniqueIdentifier, profileID: profileID)
        case let operation where operation.hasPrefix("proxyAuth."):
            guard ExtensionDownloadsAPI.declared(context.webExtension.manifest, "webRequestAuthProvider") else {
                throw Failure("This extension has not requested the webRequestAuthProvider permission.")
            }
            return await ExtensionChromeSettings.proxyAuth(String(operation.dropFirst("proxyAuth.".count)), arguments,
                                                           owner: context.uniqueIdentifier, profileID: profileID)
        case let operation where operation.hasPrefix("settings."):
            return try await ExtensionChromeSettings.answer(String(operation.dropFirst("settings.".count)), arguments,
                manifest: context.webExtension.manifest, owner: context.uniqueIdentifier, profileID: profileID)
        case let operation where ["system.", "power.", "idle.", "i18n."].contains(where: operation.hasPrefix):
            return try await ExtensionSystem.answer(operation, arguments, manifest: context.webExtension.manifest,
                                                    owner: notificationOwner(context), name: context.webExtension.displayName ?? "An extension")
        case let operation where operation.hasPrefix("tts."):
            return try await ExtensionSpeech.shared.answer(operation, arguments, manifest: context.webExtension.manifest,
                                                           owner: notificationOwner(context), profileID: profileID)
        case let operation where operation.hasPrefix("ws."):
            let origin = "chrome-extension://" + chromeID(of: context, path: loaded.first { $0.context === context }?.path).id
            if let value = try await webSockets.answer(operation, arguments, origin: origin, owner: ObjectIdentifier(context)) { return value }
            throw Failure("Vane does not answer \(operation).")
        case let operation where operation.hasPrefix("management."):
            return try await managementAnswer(String(operation.dropFirst("management.".count)), arguments, for: context)
        case let operation where operation.hasPrefix("omnibox."):
            return try await omnibox.answer(String(operation.dropFirst("omnibox.".count)), arguments, for: context)
        case let operation where operation.hasPrefix("userScripts."):
            return try await userScriptsAnswer(String(operation.dropFirst("userScripts.".count)), arguments, for: context, tab: tab)
        case let operation where ExtensionStartup.handles(operation):
            return try ExtensionStartup.answer(operation, arguments, extras: extras, for: context, profileID: profileID)
        case let operation where ExtensionExtrasAPI.handles(operation):
            return try await extrasAnswer(operation, arguments, for: context, tab: tab)
        default:
            throw Failure("Vane does not answer \(request.operation).")
        }
    }
}
