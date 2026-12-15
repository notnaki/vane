import vane
import VaneAI
import VaneCore
import VaneDevices
import VaneEasel
import VaneExtensions
import VaneImport
import VanePasswords
import VaneSync
import VaneUpdater
import AppKit
import Network
import Security
import WebKit

/// Opt-in checks against unmodified upstream packages in an isolated signed app.
/// Run: VANE_DATA_DIR=~/Downloads/<isolated-folder> Vane.app/Contents/MacOS/vane extensioncheck
/// An optional fixtures/bitwarden-account.json (scripts/seed-extensioncheck-vault.mjs) adds
/// vault unlock and autofill against a disposable self-hosted server. `--bitwarden-store` checks
/// the Chrome Web Store Bitwarden (what a store user installs) instead of the Firefox fixture.
/// The fixture folders and accepted installation records are retained for restart checks.
@MainActor package enum ExtensionAppChecks {
    private static var runner: Runner?

    package static func run() -> Never {
        let manager = FileManager.default
        guard let override = Store.overrideDirectory,
              let downloads = manager.urls(for: .downloadsDirectory, in: .userDomainMask).first else {
            refuse("Set VANE_DATA_DIR to an existing isolated directory under Downloads.")
        }
        let directory = URL(fileURLWithPath: override).resolvingSymlinksInPath().standardizedFileURL
        let downloadsRoot = downloads.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        var isDirectory: ObjCBool = false
        guard directory.path.hasPrefix(downloadsRoot),
              manager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
              Bundle.main.bundleURL.pathExtension == "app", sandboxedSignature() else {
            refuse("Requires a signed sandboxed .app and an existing isolated VANE_DATA_DIR under Downloads.")
        }
        let arguments = ProcessInfo.processInfo.arguments
        // --store ID[,URL[,CSS selector]]: install from the Chrome Web Store (or a fixtures/ folder)
        // instead of the bundled fixtures. A URL starting with "/" is a loopback fixture page;
        // the selector counts the extension's own injected elements there.
        let store = arguments.indices.filter { arguments[$0] == "--store" && $0 + 1 < arguments.count }.map { arguments[$0 + 1] }
        let syntheticOnly = arguments.contains("--synthetic-only") || !store.isEmpty
        let bitwardenStore = arguments.contains("--bitwarden-store")
        for name in (syntheticOnly ? [] : ["darkreader-mv3", "ubolite-safari"] + (bitwardenStore ? [] : ["bitwarden-firefox"])) {
            let fixture = directory.appendingPathComponent("fixtures/" + name)
            guard fixture.resolvingSymlinksInPath().path.hasPrefix(directory.path + "/"),
                  manager.fileExists(atPath: fixture.appendingPathComponent("manifest.json").path) else {
                refuse("Missing local fixture fixtures/" + name + "/manifest.json.")
            }
        }
        // A Downloads location alone does not prove this is a disposable profile.
        // Mint a marker only before Vane has written any library or preferences here;
        // reruns require that marker to identify this exact canonical directory.
        let marker = directory.appendingPathComponent("extensioncheck-fixture.json")
        if manager.fileExists(atPath: marker.path) {
            guard (try? marker.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  let data = try? Data(contentsOf: marker),
                  let identity = try? JSONDecoder().decode(Isolation.self, from: data),
                  identity.schema == 1, identity.purpose == "Vane extensioncheck fixtures",
                  identity.directory == directory.path else {
                refuse("The isolation marker is invalid or belongs to a different directory.")
            }
        } else {
            guard let names = try? manager.contentsOfDirectory(atPath: directory.path),
                  Set(names).isSubset(of: ["fixtures", ".DS_Store"]) else {
                refuse("A first run requires a directory containing only fixtures; existing profile/library data is not allowed.")
            }
            do {
                let identity = Isolation(schema: 1, purpose: "Vane extensioncheck fixtures", directory: directory.path, id: UUID())
                try JSONEncoder().encode(identity).write(to: marker, options: .withoutOverwriting)
            } catch { refuse("Could not mint the isolated fixture-directory marker.") }
        }
        let check = Runner(directory: directory, syntheticOnly: syntheticOnly, store: store, bitwardenStore: bitwardenStore)
        runner = check
        let deadline = check.manualFill ? 660 : 240
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(deadline)) {
            check.record("overall deadline", .failed, "Exceeded \(deadline) seconds; a platform callback did not finish.")
            check.finish()
        }
        Task { await check.run() }
        NSApp.run()
        refuse("The application run loop ended before extensioncheck completed.")
    }

    private static func refuse(_ message: String) -> Never {
        FileHandle.standardError.write(Data(("FAIL extensioncheck: " + message + "\n").utf8))
        exit(2)
    }

    private static func sandboxedSignature() -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let entitlements = dictionary[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else { return false }
        return entitlements["com.apple.security.app-sandbox"] as? Bool == true
    }

    private enum Result: String, Codable { case verified = "VERIFIED", unavailable = "UNAVAILABLE", failed = "FAILED" }
    private struct Isolation: Codable { let schema: Int; let purpose: String; let directory: String; let id: UUID }
    private struct SettingProbe: Codable { let contextID: String; let brightness: Int }
    private struct Finding: Codable { let workflow: String; let result: Result; let detail: String }
    private struct Report: Codable { let profileID: UUID; let findings: [Finding] }
    /// Throwaway self-hosted test account; see docs/EXTENSION-VALIDATION.md.
    private struct VaultAccount: Codable { let server, email, masterPassword, username, password: String }
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    @MainActor private final class Runner {
        let directory: URL
        let syntheticOnly: Bool
        let storeItems: [String]
        var manualFill: Bool { storeItems.count == 1 && storeItems[0].hasSuffix(",/manual-fill") }
        let bitwardenStore: Bool
        var profileID: UUID?
        var store: TabStore?
        var server: Server?
        var findings: [Finding] = []
        var permissionTimer: Timer?
        var popupAnchors: [NSView] = []

        init(directory: URL, syntheticOnly: Bool, store: [String], bitwardenStore: Bool) {
            self.directory = directory; self.syntheticOnly = syntheticOnly; storeItems = store; self.bitwardenStore = bitwardenStore
        }

        func record(_ workflow: String, _ result: Result, _ detail: String) {
            findings.append(Finding(workflow: workflow, result: result, detail: detail))
            print("\(result.rawValue) extensioncheck: \(workflow) — \(detail)")
            fflush(stdout)
        }

        func run() async {
            do {
                HTTPSOnly.enabled = false
                let profile = ProfileManager.shared.active
                profileID = profile.id
                print("extensioncheck isolated profileID=\(profile.id.uuidString); use disposable test data only")
                fflush(stdout)
                // Explicit fixture install consent is injected below. Optional runtime
                // requests are denied in unattended checks. Manual testers decide normally.
                let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard self?.manualFill == false, NSApp.modalWindow != nil else { return }
                        self?.record("runtime permission prompt", .unavailable, "Denied by the opt-in fixture harness; no additional access approved.")
                        NSApp.stopModal(withCode: .alertSecondButtonReturn)
                    }
                }
                permissionTimer = timer
                RunLoop.main.add(timer, forMode: .common)
                RunLoop.main.add(timer, forMode: .modalPanel)
                let media = directory.appendingPathComponent("fixtures/playback.mp4").resolvingSymlinksInPath()
                let info = try? media.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                let video = (media.path.hasPrefix(directory.path + "/") && info?.isRegularFile == true)
                    && (info?.fileSize ?? Int.max) <= 1_000_000 ? try? Data(contentsOf: media) : nil
                let server = try Server(video: video)
                self.server = server
                try await wait("loopback fixture starts") { server.port != nil || server.error != nil }
                if let error = server.error { throw Failure(error) }
                guard let port = server.port else { throw Failure("The loopback listener has no port.") }
                let base = "http://127.0.0.1:\(port)"
                let store = Windows.open(profile: profile, session: [])
                self.store = store
                let tab = store.newBlankTab()
                tab.go(URL(string: base + "/page")!)
                try await wait("controlled page loads") { tab.web.title == "Vane extension fixture" && !tab.web.isLoading }
                let baseline = try await tab.web.evaluateJavaScript("getComputedStyle(document.body).backgroundColor") as? String
                let restoredStyle = try await tab.web.evaluateJavaScript("document.querySelectorAll('style.darkreader').length > 0") as? Bool == true
                record("controlled ordinary browser page", baseline == "rgb(255, 255, 255)" || restoredStyle ? .verified : .failed,
                       "Real Vane window and loopback page; background \(baseline ?? "unavailable"), restored Dark Reader styles present=\(restoredStyle). A restart may restore styling before the first page loads.")
                if !syntheticOnly {
                    await darkReader(tab: tab, base: base)
                    await blocker(tab: tab, base: base)
                    await passwordManager(tab: tab, base: base)
                }
                if storeItems.isEmpty { await syntheticRuntime(tab: tab) }
                for item in storeItems { await storePackage(item, base: base) }
            } catch {
                record("harness setup", .failed, error.localizedDescription)
            }
            finish()
        }

        /// Production download, CRX verification, review and activation; a restart restores it.
        private func installStore(_ source: ChromeWebStore, label: String) async throws -> WKWebExtensionContext {
            guard let profileID else { throw Failure("No isolated profile.") }
            let host = ExtensionHost.host(for: profileID)
            try await wait("prior extension operations settle", seconds: 25) { !host.isBusy }
            if let existing = host.loaded.first(where: { $0.path == source.key })?.context {
                record(label + " restore", .verified, "Accepted installation restored with its existing identity.")
                return existing
            }
            let accepted = try await host.installStore(source, review: { [weak self] _ in
                self?.record(label + " review", .verified, "Explicit test acceptance of the store package before activation.")
                return true
            })
            guard let loaded = host.loaded.first(where: { $0.path == source.key })?.context else {
                let failure = host.entries.first(where: { $0.path == source.key })?.failure
                throw Failure(failure ?? "Not activated (accepted=\(accepted)).")
            }
            for limitation in host.entries.first(where: { $0.path == source.key })?.compatibility ?? [] {
                record(label + " compatibility", .unavailable, limitation)
            }
            return loaded
        }

        private func install(_ fixture: String) async throws -> WKWebExtensionContext {
            guard let profileID else { throw Failure("No isolated profile.") }
            let host = ExtensionHost.host(for: profileID)
            try await wait("prior extension operations settle", seconds: 25) { !host.isBusy }
            let folder = directory.appendingPathComponent("fixtures/" + fixture)
            let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("manifest.json"))) as? [String: Any]
            let version = manifest?["version"] as? String ?? "unknown"
            let path = folder.resolvingSymlinksInPath().path
            if let existing = host.loaded.first(where: { $0.path == path })?.context {
                record(fixture + " " + version + " restore", .verified, "Accepted installation restored with its existing identity.")
                return existing
            }
            let accepted = try await host.load(folder, installing: true) { [weak self] review in
                self?.record(fixture + " " + version + " review", .verified,
                             "Explicit test acceptance before activation; required access reviewed for this known local fixture.")
                return true
            }
            guard accepted, let context = host.loaded.first(where: { $0.path == path })?.context else {
                throw Failure("The fixture did not activate after explicit test consent.")
            }
            record(fixture + " " + version + " install", .verified,
                   "Production staging, manifest/resource validation, managed copy, and loaded WebKit context.")
            for limitation in host.entries.first(where: { $0.path == path })?.compatibility ?? [] {
                record(fixture + " compatibility", .unavailable, limitation)
            }
            return context
        }

        private func darkReader(tab: Tab, base: String) async {
            do {
                let context = try await install("darkreader-mv3")
                tab.go(URL(string: base + "/page?darkreader")!)
                try await wait("Dark Reader page loads") { tab.web.title == "Vane extension fixture" && !tab.web.isLoading }
                let script = "document.querySelectorAll('style.darkreader').length > 0 && getComputedStyle(document.body).backgroundColor !== 'rgb(255, 255, 255)'"
                do {
                    try await waitJavaScript("Dark Reader changes visible page style", in: tab.web, script: script, seconds: 20)
                    let count = try await tab.web.evaluateJavaScript("document.querySelectorAll('style.darkreader').length") as? Int ?? 0
                    record("Dark Reader \(context.webExtension.version ?? "unknown") controlled content script", .verified,
                           "\(count) injected Dark Reader stylesheets; the known white page rendered with a changed computed background.")
                } catch { record("Dark Reader visible page transformation", .failed, error.localizedDescription) }
                _ = await popup(context, tab: tab, label: "Dark Reader popup", expected: "/dark reader|darkreader|on|off/i.test(document.body.innerText)")
                if let options = await options(context, label: "Dark Reader options") {
                    await darkReaderSetting(context, in: options)
                }
            } catch { record("Dark Reader package", .unavailable, error.localizedDescription) }
        }

        private func darkReaderSetting(_ context: WKWebExtensionContext, in web: WKWebView) async {
            let probeURL = directory.appendingPathComponent("darkreader-option-probe.json")
            func readBrightness() async throws -> Int? {
                let value = try await web.callAsyncJavaScript("return (await browser.runtime.sendMessage({type:'ui-bg-get-data'}))?.data?.settings?.theme?.brightness ?? null;",
                                                            arguments: [:], in: nil, contentWorld: .page)
                return (value as? NSNumber)?.intValue
            }
            do {
                if FileManager.default.fileExists(atPath: probeURL.path) {
                    let saved = try JSONDecoder().decode(SettingProbe.self, from: Data(contentsOf: probeURL))
                    let current = try await readBrightness()
                    record("Dark Reader actual option across process restart",
                           saved.contextID == context.uniqueIdentifier && current == saved.brightness ? .verified : .failed,
                           "Compared its real theme brightness option and persistent WebKit identity with the preceding completed fixture run.")
                    return
                }
                guard try await readBrightness() != nil else { throw Failure("Dark Reader did not expose its theme settings through its UI message API.") }
                _ = try await web.callAsyncJavaScript("void browser.runtime.sendMessage({type:'ui-bg-set-theme',data:{brightness:110}}).catch(()=>{}); return true;",
                                                     arguments: [:], in: nil, contentWorld: .page)
                let deadline = ContinuousClock.now + .seconds(10)
                while try await readBrightness() != 110 {
                    guard ContinuousClock.now < deadline else { throw Failure("The actual theme brightness option did not change to 110.") }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let probe = SettingProbe(contextID: context.uniqueIdentifier, brightness: 110)
                try JSONEncoder().encode(probe).write(to: probeURL, options: .atomic)
                record("Dark Reader actual option setting", .verified, "Its existing UI-background message API changed and read back theme brightness=110 in the isolated profile.")
                record("Dark Reader actual option across process restart", .unavailable,
                       "Prepared the persisted option/identity probe; rerun extensioncheck in this same fixture directory to verify a fresh process.")
            } catch { record("Dark Reader actual option setting", .unavailable, error.localizedDescription) }
        }

        private func blocker(tab: Tab, base: String) async {
            do {
                let context = try await install("ubolite-safari")
                _ = await popup(context, tab: tab, label: "uBlock Origin Lite popup",
                                expected: "!document.body.classList.contains('loading') && document.querySelector('#gotoDashboard')?.getClientRects().length > 0")
                guard let options = await options(context, label: "uBlock Origin Lite dashboard") else { return }
                do {
                    let rules = try await options.callAsyncJavaScript("return await browser.declarativeNetRequest.getEnabledRulesets();",
                                                                    arguments: [:], in: nil, contentWorld: .page) as? [String] ?? []
                    record("uBlock Origin Lite enabled static rulesets", rules.isEmpty ? .failed : .verified,
                           "WebKit reports these enabled ruleset identifiers: " + rules.sorted().joined(separator: ", ") + ". This does not assert real-site blocking.")
                    let existing = try await options.callAsyncJavaScript("return await browser.declarativeNetRequest.getDynamicRules();",
                                                                        arguments: [:], in: nil, contentWorld: .page) as? [[String: Any]] ?? []
                    let existingIDs = Set(existing.compactMap { ($0["id"] as? NSNumber)?.intValue })
                    var ruleID = 1_900_000_001
                    while existingIDs.contains(ruleID) { ruleID -= 1 }
                    let rule: [String: Any] = ["id": ruleID, "priority": 1, "action": ["type": "block"],
                                             "condition": ["urlFilter": base + "/blocked-by-fixture.js", "resourceTypes": ["script"]]]
                    _ = try await options.callAsyncJavaScript("await browser.declarativeNetRequest.updateDynamicRules({addRules:[rule]}); return true;",
                                                             arguments: ["id": ruleID, "rule": rule], in: nil, contentWorld: .page)
                    do {
                        server?.requests["/blocked-by-fixture.js"] = 0
                        tab.go(URL(string: base + "/block-check")!)
                        try await wait("controlled DNR page loads") { tab.web.title == "Vane DNR fixture" && !tab.web.isLoading }
                        let allowed = try await tab.web.evaluateJavaScript("window.fixtureAllowed === true") as? Bool == true
                        let blocked = try await tab.web.evaluateJavaScript("window.fixtureBlocked !== true") as? Bool == true
                        let reachedServer = server?.requests["/blocked-by-fixture.js"] ?? 0
                        record("uBlock Origin Lite context controlled DNR request", allowed && blocked && reachedServer == 0 ? .verified : .failed,
                               "Temporary harness dynamic rule: control script executed=\(allowed), blocked script absent=\(blocked), blocked endpoint requests=\(reachedServer). This tests WebKit DNR through uBOL’s context, not upstream filter coverage.")
                    } catch { record("controlled DNR page", .failed, error.localizedDescription) }
                    _ = try await options.callAsyncJavaScript("await browser.declarativeNetRequest.updateDynamicRules({removeRuleIds:[id]}); return true;",
                                                             arguments: ["id": ruleID], in: nil, contentWorld: .page)
                    record("controlled DNR rule cleanup", .verified, "Removed only the temporary harness rule; upstream rules were preserved.")
                } catch { record("uBlock Origin Lite DNR API workflow", .unavailable, error.localizedDescription) }
            } catch { record("uBlock Origin Lite package", .unavailable, error.localizedDescription) }
        }

        private func passwordManager(tab: Tab, base: String) async {
            var authenticated = false
            do {
                // Bitwarden's Chrome Web Store listing: the MV3 package a store user installs.
                let storeSource = bitwardenStore ? try ChromeWebStore(input: "nngceckbapebfimnlniiiahkandclblb") : nil
                var context = if let storeSource { try await installStore(storeSource, label: "Bitwarden store package") } else { try await install("bitwarden-firefox") }
                let version = context.webExtension.version ?? "unknown"
                let accountURL = directory.appendingPathComponent("fixtures/bitwarden-account.json")
                guard FileManager.default.fileExists(atPath: accountURL.path), let profileID else {
                    if let popup = await popup(context, tab: tab, label: "Bitwarden unauthenticated popup",
                                               expected: "/log in|login|create account|get started/i.test(document.body.innerText)") {
                        let clicked = try await popup.evaluateJavaScript("""
                            (() => { const item = [...document.querySelectorAll('button,a')].find(e => /settings/i.test((e.getAttribute('aria-label') || '') + ' ' + e.innerText)); if (!item) return false; item.click(); return true; })()
                            """) as? Bool == true
                        if clicked {
                            try await waitJavaScript("Bitwarden unauthenticated settings render", in: popup,
                                                     script: "/settings|environment|server/i.test(document.body.innerText)")
                            record("Bitwarden unauthenticated settings", .verified, "Opened the visible Settings control without entering account or vault credentials.")
                        } else {
                            record("Bitwarden unauthenticated settings", .unavailable, "No Settings control was exposed on the observed signed-out popup screen.")
                        }
                    }
                    _ = await options(context, label: "Bitwarden options")
                    record("Bitwarden authenticated workflows", .unavailable, "No fixtures/bitwarden-account.json; account login, vault unlock and autofill were not tested.")
                    return
                }
                authenticated = true
                let account = try JSONDecoder().decode(VaultAccount.self, from: Data(contentsOf: accountURL))
                // The account file must never carry real credentials: loopback servers only.
                guard let server = URL(string: account.server), server.scheme == "https",
                      ["127.0.0.1", "localhost", "127-0-0-1.local-ip.sh"].contains(server.host?.lowercased() ?? "") else {
                    throw Failure("bitwarden-account.json must name an https loopback server.")
                }
                // Bitwarden selects its Safari code on WebKit and retries a missing desktop
                // "sleep" request without yielding. Like Chrome, Vane answers such requests
                // with "host not found" by default; nothing is switched on here.
                let host = ExtensionHost.host(for: profileID)
                let path = storeSource?.key ?? directory.appendingPathComponent("fixtures/bitwarden-firefox").resolvingSymlinksInPath().path
                guard let entry = host.entries.first(where: { $0.path == path }), entry.nativeMessagingErrorCompatibilityEnabled,
                      let current = host.loaded.first(where: { $0.path == path })?.context else {
                    throw Failure("Chrome-like native messaging errors are not on by default.")
                }
                context = current
                record("Bitwarden default native messaging", .verified,
                       "On without any setting: desktop requests fail with Chrome's \"host not found\"; no desktop app is contacted.")
                guard let popup = await popup(context, tab: tab, label: "Bitwarden \(version) popup",
                    expected: "/^#\\/(intro-carousel|login|lock|tabs\\/)/.test(location.hash) && document.body.innerText.trim().length > 20") else {
                    throw Failure("The Bitwarden popup did not become usable.")
                }
                let helpers = """
                    if (!window.__vaneLog) {
                      window.__vaneLog = [];
                      for (const level of ['error', 'warn']) { const original = console[level]; console[level] = (...args) => { window.__vaneLog.push(level + ': ' + args.map(a => a instanceof Error ? a.name + ': ' + a.message + ' @ ' + String(a.stack).split('\\n')[0] : typeof a === 'object' ? JSON.stringify(a) : String(a)).join(' ').slice(0, 400)); original.apply(console, args); }; }
                      addEventListener('unhandledrejection', event => window.__vaneLog.push('rejection: ' + (event.reason?.message ?? String(event.reason)).slice(0, 400)));
                    }
                    const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
                    const control = text => [...document.querySelectorAll('button,a')]
                      .filter(e => e.getClientRects().length > 0 && e.innerText.trim() === text).pop();
                    const until = async (what, probe, ms = 10000, every = 100) => {
                      for (const end = Date.now() + ms;;) {
                        const value = probe(); if (value) return value;
                        if (Date.now() > end) throw new Error('Timed out: ' + what + ' at ' + location.hash + ' showing: ' + document.body.innerText.replace(/\\s+/g, ' ').trim().slice(0, 160) + ' console: ' + window.__vaneLog.slice(-12).join(' | '));
                        await sleep(every);
                      }
                    };
                    const type = (field, value) => {
                      field.focus();
                      Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(field, value);
                      field.dispatchEvent(new Event('input', {bubbles: true}));
                      field.dispatchEvent(new Event('change', {bubbles: true}));
                    };

                    """
                // Only the popup's own visible controls are used: the same fields and
                // buttons a person fills in, set and activated from script, not the pointer.
                let outcome = try await evaluate(helpers + """
                    const unlocked = () => location.hash.startsWith('#/tabs/');
                    if (unlocked()) return 'was already unlocked';
                    const locked = location.hash.startsWith('#/lock');
                    if (!locked) {
                      // The welcome screen can ignore a press while the extension is still starting.
                      await until('login form', () => location.hash.startsWith('#/login') || void control('Log in')?.click(), 30000, 1000);
                      const selector = await until('server selector', () => location.hash.startsWith('#/login') && (control('bitwarden.com') || control('self-hosted')));
                      if (selector.innerText.trim() === 'bitwarden.com') {
                        selector.click();
                        (await until('self-hosted option', () => control('self-hosted'))).click();
                        type(await until('server URL field', () => document.getElementById('self_hosted_env_settings_form_input_base_url')), account.server);
                        await sleep(200);
                        control('Save').click();
                        await until('server saved', () => !document.getElementById('self_hosted_env_settings_form_input_base_url') && control('self-hosted'));
                      }
                      type(await until('email field', () => document.querySelector('input[type=email]')), account.email);
                      await sleep(200);
                      control('Continue').click();
                    }
                    type(await until('master password field', () => document.querySelector('input[type=password]')), account.masterPassword);
                    await sleep(200);
                    document.querySelector('button[type=submit]').click();
                    await until('vault opens', unlocked, 40000);
                    return locked ? 'unlocked a locked vault with the master password' : 'logged in and unlocked with email and master password';
                    """, in: popup, arguments: ["account": ["server": account.server, "email": account.email, "masterPassword": account.masterPassword]], seconds: 150) // above the script's own waits (≤130 s)
                record("Bitwarden \(version) vault unlock", .verified,
                       "Real popup form: \(outcome); vault synced from the throwaway self-hosted server \(URL(string: account.server)?.host ?? "unknown").")
                // Like a person opening a sign-in page in a new tab with the vault unlocked.
                // The tab that was open before this install did not always receive the
                // extension's messages in the same session; see docs/EXTENSION-VALIDATION.md.
                host.closeActionPopup(context, for: tab)
                try await wait("Bitwarden popup closes") { host.actionPopupWindow(context, for: tab) == nil }
                guard let store else { throw Failure("No browser window.") }
                let page = store.newBlankTab()
                page.go(URL(string: base + "/login")!)
                try await wait("login fixture loads") { page.web.title == "Vane login fixture" && !page.web.isLoading }
                store.current = page.id
                try await wait("login fixture is the selected tab") { store.active === page }
                guard let reader = await self.popup(context, tab: page, label: "Bitwarden \(version) popup on the login page",
                    expected: "location.hash.startsWith('#/tabs/') && document.body.innerText.trim().length > 20") else {
                    throw Failure("The Bitwarden popup did not become usable.")
                }
                // Bitwarden injects its form reader after each page load, and its popup reads
                // the page once when it opens. Observe that reader instead of guessing a delay;
                // reopening the popup afterwards makes it read the ready page.
                _ = try await evaluate(helpers + """
                    const tab = (await browser.tabs.query({active: true, currentWindow: true}))[0];
                    if (tab?.url !== url) throw new Error('The extension does not see the login fixture as the active tab.');
                    let ready = false;
                    await until('Bitwarden form reader in the login page', () => {
                      Promise.race([browser.tabs.sendMessage(tab.id, {command: 'collectPageDetailsImmediately'}), sleep(1000)])
                        .then(details => { ready ||= !!details?.fields?.length; }, () => {});
                      return ready;
                    }, 30000, 500);
                    return 'ready';
                    """, in: reader, arguments: ["url": base + "/login"], seconds: 40)
                host.closeActionPopup(context, for: page)
                try await wait("Bitwarden popup closes") { host.actionPopupWindow(context, for: page) == nil }
                guard let filler = await self.popup(context, tab: page, label: "Bitwarden \(version) popup on the ready login page",
                    expected: "location.hash.startsWith('#/tabs/') && document.body.innerText.trim().length > 20") else {
                    throw Failure("The Bitwarden popup did not become usable.")
                }
                let toast = try await evaluate(helpers + """
                    (await until('Fill control for the matching login', () => control('Fill'), 20000)).click();
                    await sleep(1500);
                    return (document.getElementById('toast-container')?.innerText ?? '').replace(/\\s+/g, ' ').trim();
                    """, in: filler, seconds: 40)
                let read = "return JSON.stringify([document.getElementById('username').value, document.getElementById('password').value]);"
                var values: [String] = []
                let deadline = ContinuousClock.now + .seconds(10)
                while true {
                    values = (try? JSONDecoder().decode([String].self, from: Data(try await evaluate(read, in: page.web).utf8))) ?? []
                    if values == [account.username, account.password] || ContinuousClock.now >= deadline { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let filled = values == [account.username, account.password]
                record("Bitwarden \(version) popup autofill", filled ? .verified : .failed,
                       "Fill for the matching vault item on a loopback login form in a new tab: username matches=\(values.first == account.username), password matches=\(values.last == account.password)\(toast.isEmpty ? "" : "; popup message: " + toast).")
                record("Bitwarden desktop integration", .unavailable, "Biometric unlock and other desktop-app features need native messaging, which Vane does not provide.")
            } catch {
                record("Bitwarden package", authenticated ? .failed : .unavailable, error.localizedDescription)
                if let profileID, let context = ExtensionHost.host(for: profileID).loaded.first(where: { $0.context.webExtension.displayName?.hasPrefix("Bitwarden") == true })?.context, !context.errors.isEmpty {
                    record("Bitwarden context errors", .unavailable, ExtensionDiagnostics.describe(context.errors))
                }
            }
        }

        private func syntheticRuntime(tab: Tab) async {
            guard let profileID else { return }
            let host = ExtensionHost.host(for: profileID)
            let folder = directory.appendingPathComponent("fixtures/vane-smoke-mv3")
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(#"{"manifest_version":3,"name":"Vane Assembled Runtime Fixture","version":"1.0","description":"Synthetic assembled-app runtime checks","background":{"service_worker":"worker.js","type":"module"},"permissions":["storage"],"action":{"default_popup":"popup.html"},"options_page":"options.html","commands":{"fixture":{"suggested_key":{"mac":"Command+Shift+Y"},"description":"Assembled check command"}}}"#.utf8)
                    .write(to: folder.appendingPathComponent("manifest.json"))
                try Data("<title>Vane runtime fixture</title><p>Runtime fixture ready</p><script src='fixture.js'></script>".utf8).write(to: folder.appendingPathComponent("options.html"))
                try Data("<title>Vane popup fixture</title><p>Popup fixture ready</p>".utf8).write(to: folder.appendingPathComponent("popup.html"))
                try Data("window.fixtureCommands=[];browser.commands.onCommand.addListener(name=>window.fixtureCommands.push(name));".utf8).write(to: folder.appendingPathComponent("fixture.js"))
                try Data("export const startup = navigator.userAgent;".utf8).write(to: folder.appendingPathComponent("worker-first.js"))
                try Data("""
                    import {startup} from './worker-first.js';
                    browser.runtime.onMessage.addListener(message => {
                      if (message !== 'vane-worker-identity') return;
                      return (async () => {
                        await chrome.storage.local.set({vaneWorkerSmoke:'saved'});
                        const {vaneWorkerSmoke} = await browser.storage.local.get('vaneWorkerSmoke');
                        return {startup, current:navigator.userAgent, saved:vaneWorkerSmoke,
                                aliases:chrome.runtime.id === browser.runtime.id};
                      })();
                    });
                    """.utf8).write(to: folder.appendingPathComponent("worker.js"))
                let context = try await install("vane-smoke-mv3")
                defer { try? host.remove(folder: folder.path) }
                _ = await popup(context, tab: tab, label: "Synthetic actual action window", expected: "document.body.innerText.includes('Popup fixture ready')")
                guard let options = await options(context, label: "Synthetic actual options window",
                                                  expected: "document.body.innerText.includes('Runtime fixture ready')"),
                      let window = store?.window else {
                    record("Synthetic MV3 navigator identity", .failed, "The native options owner was unavailable.")
                    return
                }
                let identity = try await options.callAsyncJavaScript("return await chrome.runtime.sendMessage('vane-worker-identity');",
                                                                     arguments: [:], in: nil, contentWorld: .page) as? [String: Any]
                let selected = try await options.evaluateJavaScript("navigator.userAgent") as? String
                let valid = selected != nil && identity?["startup"] as? String == selected
                    && identity?["current"] as? String == selected && identity?["saved"] as? String == "saved"
                    && identity?["aliases"] as? Bool == true && context.webExtensionController === host.controller
                record("Synthetic MV3 navigator identity", valid ? .verified : .failed,
                       "First module dependency and current worker navigator agree with the selected page identity; native chrome/browser messaging and storage retain the owning controller.")
                window.makeKeyAndOrderFront(nil)
                NSApp.activate()
                window.makeFirstResponder(nil)
                do {
                    try await wait("real browser key focus") { window.isKeyWindow }
                    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                        modifierFlags: [.command, .shift], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: "Y", charactersIgnoringModifiers: "Y",
                        isARepeat: false, keyCode: 16) else { throw Failure("Could not create keyboard event.") }
                    let routed = ExtensionCommands.handle(event)
                    try await waitJavaScript("command listener receives real routed NSEvent", in: options,
                                             script: "window.fixtureCommands.includes('fixture')")
                    record("Synthetic native keyboard command", routed ? .verified : .failed,
                           "Real key Vane window, NSEvent matching, profile-scoped dispatch, and WebKit commands listener; no simulated key-window override.")
                } catch { record("Synthetic native keyboard command", .unavailable, error.localizedDescription) }
            } catch { record("Synthetic runtime fixture", .failed, error.localizedDescription) }
        }

        /// Unmodified store package through the production download, CRX verification and review path,
        /// or a folder under fixtures/. Content scripts are observed from outside: page-world DOM
        /// references to the extension's own origin (including open shadow roots) and WebKit's answer.
        private func storePackage(_ item: String, base: String) async {
            let parts = item.split(separator: ",", maxSplits: 2).map(String.init)
            guard !parts.isEmpty else { record("package " + item, .failed, "Expected --store <ID or fixture>."); return }
            let source = try? ChromeWebStore(input: parts[0])
            let fixture = !parts[0].contains("/") && !parts[0].hasPrefix(".")
                && FileManager.default.fileExists(atPath: directory.appendingPathComponent("fixtures/" + parts[0] + "/manifest.json").path)
            guard profileID != nil, let store = self.store, source != nil || fixture else {
                record("package " + item, .failed, "Expected --store <32-letter ID or fixtures/ folder>[,URL[,CSS selector]]."); return
            }
            let label = "package " + (source?.id ?? parts[0])
            let checksStylus = source?.id == "clngdbkpkpeebahjckkjfobafhncgmne" && parts.dropFirst().first == "/style-check"
            do {
                let context: WKWebExtensionContext
                if let source { context = try await installStore(source, label: label) } else { context = try await install(parts[0]) }
                record(label + " install", .verified, "\(context.webExtension.displayName ?? "?") \(context.webExtension.version ?? "?") MV\(context.webExtension.manifestVersion) activated.")
                if parts.dropFirst().first == "/ad-check", let server {
                    let before = server.requests["/88/tag.min.js"] ?? 0
                    let first = store.newBlankTab(loading: URL(string: base + "/ad-check?first")!)
                    try await waitJavaScript("first navigation control", in: first.web,
                                             script: "document.readyState === 'complete' && location.search === '?first' && window.fixtureAllowed === true")
                    let absent = try await first.web.evaluateJavaScript("window.fixtureBlocked !== true") as? Bool == true
                    let count = (server.requests["/88/tag.min.js"] ?? 0) - before
                    let scope = store.extensions.installed.count == 1 ? label : "Combined profile"
                    record(scope + " first navigation", absent && count == 0 ? .verified : .failed,
                           "Control ran; ad script absent=\(absent); ad requests=\(count).")
                }
                try? await Task.sleep(for: .seconds(4))
                record(label + " background", context.errors.isEmpty ? .verified : .unavailable,
                       context.errors.isEmpty ? "No context errors after startup." : ExtensionDiagnostics.describe(context.errors))
                if parts.dropFirst().first == "/newtab-check" {
                    store.newTab(nil)
                    guard let page = store.active else { throw Failure("New Tab did not create an extension page.") }
                    try await wait("new tab loads the extension page", seconds: 20) {
                        page.web.url?.host == context.baseURL.host && !page.web.isLoading
                    }
                    try await waitJavaScript("new tab renders its content", in: page.web,
                                             script: "document.body?.innerText.trim().length > 20")
                    let text = try await evaluate("return document.body.innerText.trim().slice(0, 180);", in: page.web)
                    record(label + " new tab", .verified, "New Tab rendered the installed extension page: \(text)")
                    return
                }
                if parts.dropFirst().first == "/segment-check" {
                    try await checkSegmentSkipping(tab: store.newBlankTab(), label: label)
                    return
                }
                if parts.dropFirst().first == "/speed-check" || parts.dropFirst().first == "/pip-check" {
                    guard server?.video != nil else { throw Failure("Add the disposable fixtures/playback.mp4 to run the video check.") }
                    let page = store.newBlankTab(loading: URL(string: base + "/speed-check")!)
                    try await waitJavaScript("test video metadata becomes available", in: page.web,
                                             script: "(document.querySelector('video')?.readyState ?? 0) > 0")
                    if parts.dropFirst().first == "/pip-check" {
                        let host = store.extensions
                        let api = try await evaluate("return typeof HTMLVideoElement.prototype.requestPictureInPicture;", in: page.web)
                        record(label + " page picture-in-picture API", .verified, "requestPictureInPicture is " + api + " in WebKit.")
                        host.run(context, for: page, from: nil)
                        try await wait("the extension puts the video in Picture in Picture") { page.pictureInPicture }
                        record(label + " picture-in-picture", .verified, "The extension's toolbar action put the fixture video in Picture in Picture.")
                        return
                    }
                    try await waitJavaScript("video controls injected", in: page.web,
                                             script: "!!document.querySelector('vsc-controller')?.shadowRoot?.querySelector('[data-action=faster]')")
                    let rate = try await evaluate("""
                        document.querySelector('vsc-controller').shadowRoot.querySelector('[data-action=faster]').click();
                        return String(document.querySelector('video').playbackRate);
                        """, in: page.web)
                    guard let speed = Double(rate), speed > 1 else { throw Failure("Expected faster playback. Got \(rate).") }
                    record(label + " playback speed", .verified, "The extension's faster button changed video playback to \(rate)×.")
                    return
                }
                let tab = store.newBlankTab()
                tab.go(URL(string: base + "/page")!)
                try await wait("store page loads") { !tab.web.isLoading && tab.web.url?.path == "/page" }
                if parts.dropFirst().first == "/prediction-check" {
                    let host = store.extensions
                    guard storeItems.count == 1, host.installed.count == 1, let profileID,
                          let path = host.path(of: context) else {
                        throw Failure("Use one extension in an isolated profile for the prediction check.")
                    }
                    try await wait("extension vetoes speculative connections") {
                        Predictive.predictionBlocked.contains(profileID)
                    }
                    try await host.setEnabled(false, for: path)
                    guard !Predictive.predictionBlocked.contains(profileID) else {
                        throw Failure("Prediction veto remained after disabling the extension.")
                    }
                    try await host.setEnabled(true, for: path)
                    try await wait("prediction veto returns on reactivation") {
                        Predictive.predictionBlocked.contains(profileID)
                    }
                    record(label + " prediction", .verified, "Profile veto applied, cleared on disable, and restored on reactivation.")
                    return
                }
                if parts.dropFirst().first == "/picker-check" {
                    guard let panel = await popup(context, tab: tab, label: label + " picker menu",
                        expected: """
                            [...document.querySelectorAll('#color-picker-menuitem')].some(item =>
                                item.checkVisibility({visibilityProperty:true,opacityProperty:true}) &&
                                item.offsetWidth > 0 && !item.innerText.trim().startsWith('--'))
                            """) else { throw Failure("No initialized color picker menu.") }
                    try await waitJavaScript("complete popup", in: panel, script: "document.readyState === 'complete'")
                    _ = try await panel.evaluateJavaScript("document.querySelector('#color-picker-menuitem').click()")
                    try await waitJavaScript("color picker opens", in: panel, script: """
                        [...document.querySelectorAll('#colorpicker input')].some(input =>
                            input.checkVisibility({visibilityProperty:true,opacityProperty:true}) && input.offsetWidth > 0)
                        """)
                    record(label + " picker", .verified, "Opened the popup menu and displayed the color picker inputs.")
                    return
                }
                if parts.dropFirst().first == "/capture-check" {
                    tab.go(URL(string: base + "/capture-check")!)
                    try await wait("tall capture fixture is visible") {
                        tab.web.title == "Vane capture fixture" && !tab.web.isLoading
                            && tab.existingWeb?.window === store.window && store.window?.isVisible == true
                    }
                    store.extensions.run(context, for: tab, from: nil)
                    var result: WKWebView?
                    try await wait("extension opens a capture result", seconds: 30) {
                        result = store.tabs.compactMap(\.existingWeb).first {
                            $0.url?.host == context.baseURL.host && $0.url?.path == "/capture.html" && !$0.isLoading
                        }
                        return result != nil
                    }
                    guard let result else { throw Failure("No captured image page.") }
                    do {
                        try await waitJavaScript("captured image exceeds the viewport", in: result, script: """
                            [...document.images, ...document.querySelectorAll('canvas')].some(image =>
                                (image.naturalWidth ?? image.width) > 200 && (image.naturalHeight ?? image.height) > 1200)
                            """, seconds: 15)
                    } catch {
                        let detail = (try? await evaluate("return document.body.innerText.trim().slice(0, 500);", in: result)) ?? ""
                        throw Failure(error.localizedDescription + (detail.isEmpty ? "" : "\nCapture result: " + detail))
                    }
                    record(label + " full page capture", .verified, "The extension displayed an image of the scrolling fixture beyond one viewport.")
                    return
                }
                let manualFill = parts.dropFirst().first == "/manual-fill"
                if manualFill {
                    guard storeItems.count == 1, store.extensions.installed.count == 1 else {
                        throw Failure("Use one extension in an isolated profile for a manual fill check.")
                    }
                    tab.go(URL(string: base + "/test-form")!)
                    try await wait("isolated login form") { !tab.web.isLoading && tab.web.title == "Vane test form" }
                    // A standalone extension page allows testing the vault even when a
                    // native action window would dismiss as focus moves to the form.
                    if let action = context.webExtension.manifest["action"] as? [String: Any],
                       let path = action["default_popup"] as? String,
                       let url = URL(string: path, relativeTo: context.baseURL)?.absoluteURL,
                       ExtensionHost.ownsPage(url, context: context) {
                        store.newBlankTab(loading: url, extensionContext: context)
                    }
                    store.palette = nil
                    store.window?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                    record(label + " form", .verified, "Local form ready. Open the extension using its toolbar or menu.")
                    try await waitJavaScript("finish the manual test", in: tab.web,
                        script: "document.getElementById('done')?.disabled", seconds: 600)
                    let matched = try await tab.web.evaluateJavaScript("document.getElementById('result')?.dataset.matched === 'yes'") as? Bool == true
                    record(label + " disposable values", matched ? .verified : .unavailable,
                           "Manual test (input source unknown): both expected test values observed=\(matched). No form data recorded.")
                    return
                }
                if let check = parts.dropFirst().first, ["/cookie-check", "/writing-check", "/style-check"].contains(check) {
                    guard storeItems.count == 1, store.extensions.installed.count == 1 else {
                        throw Failure("Run this page check with only the package under test installed.")
                    }
                }
                if parts.dropFirst().first == "/writing-check" {
                    let editor = store.newBlankTab(loading: URL(string: base + "/writing-check")!)
                    try await wait("writing fixture is active") {
                        store.active === editor && !editor.web.isLoading && editor.web.title == "Writing fixture"
                    }
                    try await waitJavaScript("writing assistant on a focused editor", in: editor.web, script: """
                        document.activeElement === document.querySelector('textarea') &&
                        document.querySelector('grammarly-extension') !== null
                        """, seconds: 25)
                    record(label + " writing", .verified, "Writing assistant DOM attached on a page with a focused textarea.")
                    guard let panel = await popup(context, tab: editor, label: label + " editor popup",
                        expected: """
                            [...document.querySelectorAll('button,input,a[href],[role=button]')].some(e =>
                              !e.matches(':disabled,[aria-disabled=true]') && e.checkVisibility({opacityProperty:true,visibilityProperty:true}) &&
                              e.getBoundingClientRect().width > 0 && e.getBoundingClientRect().height > 0)
                            """)
                    else { throw Failure("No usable editor popup controls.") }
                    let summary = try await evaluate("return document.body.innerText.slice(0, 180)", in: panel)
                    record(label + " editor controls", .verified, summary)
                    record(label + " errors after page", context.errors.isEmpty ? .verified : .unavailable,
                           context.errors.isEmpty ? "None." : ExtensionDiagnostics.describe(context.errors))
                    return
                }
                let actionPage = await popup(context, tab: tab, label: label + " popup",
                                             expected: "[...document.querySelectorAll('button,input,a,h1,h2,p,img,svg')].some(e => e.getClientRects().length > 0)")
                if let web = actionPage {
                    // VANE_EXTENSIONCHECK_TEXT=<characters> reports more, e.g. an API probe's results.
                    let limit = ProcessInfo.processInfo.environment["VANE_EXTENSIONCHECK_TEXT"].flatMap(Int.init).map { max(1, $0) } ?? 300
                    let text = (try? await evaluate("return document.body.innerText.replace(/\\s+/g, ' ').slice(0, limit);", in: web, arguments: ["limit": limit])) ?? ""
                    record(label + " popup text", .verified, text)
                }
                if checksStylus {
                    guard let actionPage else { throw Failure("Stylus needs its real popup to save the fixture style.") }
                    let saved = try await evaluate("""
                        const style = {name: 'Vane fixture', enabled: true,
                                       sections: [{urls: [url], code: 'body { --vane-audit-style: applied; }'}]};
                        const reply = await chrome.runtime.sendMessage({data: {method: 'invokeAPI', path: 'styles.editSave',
                                                                                args: [style]}});
                        if (reply?.error) throw new Error(reply.error.message);
                        return Number.isInteger(reply?.data?.id) ? 'saved' : 'missing';
                        """, in: actionPage, arguments: ["url": base + "/style-check"])
                    guard saved == "saved" else { throw Failure("Stylus did not return the saved fixture style.") }
                }
                if let minimum = ProcessInfo.processInfo.environment["VANE_EXTENSIONCHECK_MIN_DYNAMIC_RULES"].flatMap(Int.init),
                   minimum > 0 {
                    guard let actionPage else { throw Failure("The dynamic rule probe needs the extension's popup.") }
                    let deadline = ContinuousClock.now + .seconds(20)
                    var count = 0
                    repeat {
                        let reply = try await evaluate("return String((await chrome.declarativeNetRequest.getDynamicRules()).length);",
                                                       in: actionPage)
                        count = Int(reply) ?? 0
                        if count >= minimum { break }
                        try await Task.sleep(for: .milliseconds(200))
                    } while ContinuousClock.now < deadline
                    guard count >= minimum else { throw Failure("WebKit loaded \(count) dynamic rules, fewer than the expected \(minimum).") }
                    record(label + " dynamic rules", .verified, "WebKit loaded \(count) dynamic rules.")
                }
                for window in NSApp.windows where window !== store.window && window.isVisible && window.styleMask.contains(.titled)
                    && window.contentView.map({ webView(in: $0, url: context.baseURL) != nil }) == true { window.close() }
                guard parts.count >= 2, let url = URL(string: parts[1].hasPrefix("/") ? base + parts[1] : parts[1]) else { return }
                // Large rule sets compile in the background after activation; a settle time
                // tells a slow compile from a failed one.
                if let settle = ProcessInfo.processInfo.environment["VANE_EXTENSIONCHECK_SETTLE"].flatMap(Double.init), settle.isFinite, settle > 0 {
                    try? await Task.sleep(for: .seconds(settle))
                }
                server?.requests = [:]
                tab.go(url)
                try await wait("content page loads", seconds: 45) { !tab.web.isLoading && tab.web.url != nil }
                if checksStylus {
                    try await waitJavaScript("Stylus applies its saved style", in: tab.web,
                                             script: "getComputedStyle(document.body).getPropertyValue('--vane-audit-style').trim() === 'applied'")
                    record(label + " style", .verified, "Saved a URL-scoped style and observed its CSS on the loopback page.")
                    _ = try await tab.web.evaluateJavaScript("history.pushState(null, '', '/style-off')")
                    try await waitJavaScript("the style stops matching after pushState", in: tab.web,
                                             script: "getComputedStyle(document.body).getPropertyValue('--vane-audit-style').trim() === ''")
                    _ = try await tab.web.evaluateJavaScript("history.replaceState(null, '', '/style-check')")
                    try await waitJavaScript("the style matches again after replaceState", in: tab.web,
                                             script: "getComputedStyle(document.body).getPropertyValue('--vane-audit-style').trim() === 'applied'")
                    record(label + " history", .verified, "URL-scoped CSS followed pushState and replaceState without a reload.")
                }
                try? await Task.sleep(for: .seconds(12))
                let origin = context.baseURL.absoluteString
                let probe = try await evaluate("""
                    const seen = [], roots = [document];
                    for (let i = 0; i < roots.length && i < 5000; i++) for (const e of roots[i].querySelectorAll('*')) {
                      if (e.shadowRoot) roots.push(e.shadowRoot);
                      for (const a of e.attributes) if (a.value.includes(origin)) seen.push(e.tagName.toLowerCase() + '[' + a.name + ']');
                      if (e.tagName === 'STYLE' && e.textContent.includes(origin)) seen.push('style');
                    }
                    const marked = selector ? roots.flatMap(r => [...r.querySelectorAll(selector)]) : [];
                    return JSON.stringify({title: document.title.slice(0, 80), shadowRoots: roots.length - 1, references: seen.slice(0, 12), count: seen.length,
                      selector, selected: marked.length, selectedVisible: marked.filter(e => e.getClientRects().length > 0).length,
                      selectedSample: marked.slice(0, 6).map(e => e.tagName.toLowerCase() + (e.id ? '#' + e.id : '') + '.' + String(e.className).slice(0, 40)),
                      fixtureAllowed: window.fixtureAllowed === true, fixtureBlocked: window.fixtureBlocked === true});
                    """, in: tab.web, arguments: ["origin": origin, "selector": parts.count == 3 ? parts[2] : ""])
                let injected = context.hasInjectedContent(for: url)
                let requests = server?.requests.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ") ?? ""
                record(label + " content page", .verified, "\(url.absoluteString): WebKit injected content=\(injected); page probe \(probe); loopback requests [\(requests)]")
                if parts[1] == "/cookie-check" {
                    try await waitJavaScript("only the cookie notice is hidden", in: tab.web, script: """
                        document.title === 'Banner fixture' && document.querySelector('main')?.checkVisibility({opacityProperty:true,visibilityProperty:true}) &&
                        document.querySelector('#cookie-notice')?.getClientRects().length === 0
                        """)
                    record(label + " cookie notice", .verified, "Banner hidden; unrelated main content remained visible.")
                }
                if parts[1] == "/ad-check" {
                    let allowed = try await tab.web.evaluateJavaScript("window.fixtureAllowed === true") as? Bool == true
                    let blocked = try await tab.web.evaluateJavaScript("window.fixtureBlocked !== true") as? Bool == true
                    let requests = server?.requests["/88/tag.min.js"] ?? 0
                    let scope = store.extensions.installed.count == 1 ? label : "Combined profile"
                    record(scope + " ad-path blocking", allowed && blocked && requests == 0 ? .verified : .failed,
                           "Control ran=\(allowed); ad script absent=\(blocked); ad requests=\(requests).")
                    // Never replace a cold miss with a later success. Compare a new
                    // web view with a reload to distinguish delayed rule activation.
                    if allowed && requests > 0, let server {
                        for fresh in [true, false] {
                            let before = server.requests["/88/tag.min.js"] ?? 0
                            let target = fresh ? store.newBlankTab() : tab
                            let path = fresh ? "fresh tab" : "original tab"
                            var probeURL = url
                            probeURL.append(queryItems: [URLQueryItem(name: "retry", value: fresh ? "new" : "original")])
                            target.go(probeURL)
                            try await waitJavaScript("ad fixture control in " + path, in: target.web,
                                                     script: "document.readyState === 'complete' && document.title === 'Vane ad fixture' && window.fixtureAllowed === true && location.search === '?\(probeURL.query ?? "")'")
                            let absent = try await target.web.evaluateJavaScript("window.fixtureBlocked !== true") as? Bool == true
                            let delta = (server.requests["/88/tag.min.js"] ?? 0) - before
                            record(scope + " ad-path " + path, absent && delta == 0 ? .verified : .failed,
                                   "Control ran; ad script absent=\(absent); ad requests=\(delta).")
                        }
                    }
                }
                record(label + " errors after page", context.errors.isEmpty ? .verified : .unavailable,
                       context.errors.isEmpty ? "None." : ExtensionDiagnostics.describe(context.errors))
            } catch { record(label, .failed, error.localizedDescription) }
        }

        /// Use a disposable document with a matching base URL, a generated silent clip,
        /// and a local preview segment. No submission, vote or remote video is needed.
        private func checkSegmentSkipping(tab: Tab, label: String) async throws {
            guard let video = server?.video else { throw Failure("Add fixtures/playback.mp4 (12 seconds, under 1 MB).") }
            var components = URLComponents(string: "https://www.youtube.com/watch?v=VaneTest001")!
            components.fragment = #"segments=[{"category":"sponsor","actionType":"skip","segment":[3,8]}]"#
            guard let url = components.url else { throw Failure("Invalid segment fixture URL.") }
            let web = tab.web
            web.loadHTMLString("""
                <!doctype html><title>Segment fixture</title>
                <div id="movie_player" class="html5-video-player">
                <div class="html5-video-container"><video class="html5-main-video video-stream" muted playsinline
                     width="480" height="270" src="data:video/mp4;base64,\(video.base64EncodedString())"></video></div>
                <div class="ytp-chrome-bottom"><div class="ytp-progress-bar" style="height:10px;width:480px"></div>
                <div class="ytp-right-controls" style="height:40px;width:240px"></div></div></div>
                <script>
                const clip = document.querySelector('video');
                window.seeks = [];
                clip.addEventListener('seeking', () => window.seeks.push(clip.currentTime));
                </script>
                """, baseURL: url)
            try await wait("segment fixture loads") { !web.isLoading && web.title == "Segment fixture" }
            try await waitJavaScript("test clip metadata", in: web, script: "document.querySelector('video').duration >= 10")
            try await waitJavaScript("segment controls", in: web,
                                     script: "!!document.querySelector('[id*=sponsorBlock i], [class*=sponsorBlock i]')")
            let result = try await evaluate("""
                const video = document.querySelector('video');
                video.muted = true;
                await video.play();
                return 'playing';
                """, in: web)
            guard result == "playing" else { throw Failure("Video failed to start.") }
            defer { web.pauseAllMediaPlayback(completionHandler: nil) }
            try await waitJavaScript("extension seeks to the segment end", in: web,
                                     script: "window.seeks.some(time => Math.abs(time - 8) < 0.3)", seconds: 7)
            record(label + " segment", .verified, "Observed a seek to 8 seconds for a local 3–8 second preview segment.")
        }

        private func popup(_ context: WKWebExtensionContext, tab: Tab, label: String, expected: String) async -> WKWebView? {
            do {
                guard let profileID, let window = store?.window, let content = window.contentView else { throw Failure("No browser anchor window.") }
                let host = ExtensionHost.host(for: profileID)
                window.makeKeyAndOrderFront(nil)
                try await wait(label + " parent foreground") {
                    if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
                    if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
                    return NSApp.isActive && window.isVisible && window.isKeyWindow
                }
                guard let action = host.action(context, for: tab),
                      let web = host.popupWebView(for: action) else { throw Failure("WebKit exposes no action popup for this context.") }
                let anchor = NSView(frame: NSRect(x: content.bounds.maxX - 48, y: content.bounds.maxY - 44, width: 28, height: 28))
                content.addSubview(anchor)
                popupAnchors.append(anchor)
                host.run(context, for: tab, from: anchor)
                try await wait(label + " presents", seconds: 15) {
                    guard let owner = host.actionPopupWindow(context, for: tab), let contents = owner.contentView else { return false }
                    return owner !== window && owner.isVisible && owner.styleMask.contains(.titled)
                        && web.window === owner && web.isDescendant(of: contents)
                }
                let owner = host.actionPopupWindow(context, for: tab)
                try await waitJavaScript(label + " usable DOM", in: web, script: expected, seconds: 20)
                guard let owner, owner.isVisible, web.window === owner else { throw Failure("The exact SDK popup lost its native presentation owner.") }
                record(label, .verified, "Production action path displayed its exact SDK popup webview in the owning native titlebar window with its expected usable DOM.")
                return web
            } catch { record(label, .unavailable, error.localizedDescription); return nil }
        }

        private func options(_ context: WKWebExtensionContext, label: String,
                             expected: String = "[...document.querySelectorAll('button,input,select,a')].some(e => e.getClientRects().length > 0 && getComputedStyle(e).visibility !== 'hidden')") async -> WKWebView? {
            guard let profileID, let url = context.optionsPageURL else {
                record(label, .unavailable, "This manifest declares no options page.")
                return nil
            }
            do {
                let host = ExtensionHost.host(for: profileID)
                try await host.webExtensionController(host.controller, openOptionsPageFor: context)
                var web: WKWebView?
                try await wait(label + " native window", seconds: 15) {
                    web = NSApp.windows.lazy.compactMap { self.webView(in: $0.contentView, url: url) }.first
                    return web != nil
                }
                guard let web else { throw Failure("The native options window contains no matching extension web view.") }
                try await waitJavaScript(label + " content", in: web, script: expected, seconds: 20)
                record(label, .verified, "Production options delegate opened the extension-origin page in its native window with the expected rendered UI.")
                return web
            } catch { record(label, .unavailable, error.localizedDescription); return nil }
        }

        private func webView(in view: NSView?, url: URL) -> WKWebView? {
            guard let view else { return nil }
            if let web = view as? WKWebView, web.url?.host == url.host,
               web.url?.path == url.path { return web }
            for child in view.subviews { if let found = webView(in: child, url: url) { return found } }
            return nil
        }

        private func wait(_ description: String, seconds: Int = 10, until predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while !predicate() {
                guard ContinuousClock.now < deadline else { throw Failure("Timed out: " + description) }
                try await Task.sleep(for: .milliseconds(50))
            }
        }

        private func waitJavaScript(_ description: String, in web: WKWebView, script: String, seconds: Int = 10) async throws {
            let deadline = ContinuousClock.now + .seconds(seconds)
            while true {
                if !web.isLoading, (try? await evaluate("return (" + script + ") === true ? 'true' : 'false';", in: web, seconds: 5)) == "true" { return }
                guard ContinuousClock.now < deadline else { throw Failure("Timed out: " + description) }
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        /// Bounded: a page that is busy, navigating or closed never completes its reply,
        /// and an unbounded wait would hold the whole run until the overall deadline.
        private func evaluate(_ script: String, in web: WKWebView, arguments: [String: Any] = [:], seconds: Double = 20) async throws -> String {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                var finished = false
                web.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .page) { result in
                    guard !finished else { return }
                    finished = true
                    switch result {
                    case .success(let value): continuation.resume(returning: value as? String ?? "")
                    case .failure(let error):
                        let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
                        continuation.resume(throwing: Failure(message ?? error.localizedDescription))
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                    guard !finished else { return }
                    finished = true
                    continuation.resume(throwing: Failure("Timed out: page JavaScript did not reply within \(Int(seconds)) seconds."))
                }
            }
        }

        func finish() -> Never {
            permissionTimer?.invalidate()
            if let profileID {
                ExtensionHooks.closeManagement(profileID)
                ExtensionHost.forget(profileID) // unload; preserve accepted installs for restart
            }
            for window in NSApp.windows where window.isVisible { window.close() }
            popupAnchors.forEach { $0.removeFromSuperview() }; popupAnchors = []
            server?.stop()
            let failed = findings.filter { $0.result == .failed }.count
            if let profileID {
                do {
                    let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    try encoder.encode(Report(profileID: profileID, findings: findings))
                        .write(to: directory.appendingPathComponent("extensioncheck-results.json"), options: .atomic)
                } catch { print("FAILED extensioncheck: could not save fixture report: " + error.localizedDescription); exit(1) }
            }
            print("extensioncheck summary: verified=\(findings.filter { $0.result == .verified }.count), unavailable=\(findings.filter { $0.result == .unavailable }.count), failed=\(failed); accepted installs retained for restart")
            fflush(stdout)
            exit(failed == 0 ? 0 : 1)
        }
    }

    /// Loopback-only bounded fixture server; it never serves user files or credentials.
    @MainActor private final class Server {
        let listener: NWListener
        let video: Data?
        var port: UInt16?
        var error: String?
        var requests: [String: Int] = [:]
        private var connections: [NWConnection] = []

        init(video: Data?) throws {
            self.video = video
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.stateUpdateHandler = { [weak self] state in MainActor.assumeIsolated {
                if case .ready = state { self?.port = self?.listener.port?.rawValue }
                if case .failed(let error) = state { self?.error = error.localizedDescription }
            } }
            listener.newConnectionHandler = { [weak self] connection in MainActor.assumeIsolated {
                guard let self else { connection.cancel(); return }
                self.connections.append(connection)
                connection.start(queue: .main)
                self.receive(connection, buffer: Data())
            } }
            listener.start(queue: .main)
        }

        func stop() { listener.cancel(); connections.forEach { $0.cancel() }; connections = [] }

        private func receive(_ connection: NWConnection, buffer: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in MainActor.assumeIsolated {
                guard let self, error == nil else { connection.cancel(); return }
                var buffer = buffer
                if let data { buffer.append(data) }
                guard buffer.count < 32768 else { connection.cancel(); return }
                guard let request = String(data: buffer, encoding: .utf8), request.contains("\r\n\r\n") else {
                    if complete { connection.cancel() } else { self.receive(connection, buffer: buffer) }
                    return
                }
                let target = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                let path = String(target.split(separator: "?", maxSplits: 1)[0])
                self.requests[path, default: 0] += 1
                let script = path.hasSuffix(".js")
                let body: String
                if path == "/allowed-by-fixture.js" { body = "window.fixtureAllowed=true;" }
                else if path == "/blocked-by-fixture.js" { body = "window.fixtureBlocked=true;" }
                else if path == "/88/tag.min.js" { body = "window.fixtureBlocked=true;" }
                else if path == "/ad-check" {
                    // `/88/tag.min.js` is a generic path rule in EasyList-derived rulesets.
                    body = "<title>Vane ad fixture</title><body><h1>Controlled ad-path check</h1><script src='/allowed-by-fixture.js'></script><script src='/88/tag.min.js'></script></body>"
                } else if path == "/block-check" {
                    body = "<title>Vane DNR fixture</title><body><h1>Controlled DNR check</h1><script src='/allowed-by-fixture.js'></script><script src='/blocked-by-fixture.js'></script></body>"
                } else if path == "/speed-check" {
                    let payload = self.video?.base64EncodedString() ?? ""
                    body = "<title>Vane playback fixture</title><body><video muted controls width='320' height='180' src='data:video/mp4;base64,\(payload)'></video></body>"
                } else if path == "/capture-check" {
                    body = "<title>Vane capture fixture</title><body><div style='height:2400px;background:linear-gradient(white,teal)'>Tall page</div><p>End of page</p></body>"
                } else if path == "/cookie-check" {
                    body = "<title>Banner fixture</title><body><main>Control</main><aside id='cookie-notice'>Cookie notice</aside></body>"
                } else if path == "/writing-check" {
                    body = """
                    <!doctype html><title>Writing fixture</title>
                    <textarea autofocus spellcheck="true" rows="12" cols="64">This are a example sentence with a mistake.</textarea>
                    """
                } else if path == "/test-form" {
                    body = """
                    <!doctype html><title>Vane test form</title>
                    <style>body{font:18px system-ui;margin:60px auto;width:520px}
                    input,label{display:block;width:100%}input,button{font:inherit;padding:12px;margin:10px 0 24px}</style>
                    <h1>Sign in</h1>
                    <form id="form" method="post" action="/test-form">
                    <label>Username<input id="username" autocomplete="username" required></label>
                    <label>Password<input id="password" type="password" autocomplete="current-password" required></label>
                    <button>Sign in</button></form>
                    <button id="clear">Clear</button> <button id="signup">Create account form</button>
                    <button id="done">Finish test</button>
                    <p id="result">Empty</p>
                    <script>
                    const field = id => document.getElementById(id);
                    field('form').onsubmit = event => {
                      event.preventDefault();
                      field('form').hidden = true;
                      field('result').textContent = 'Local success. No data sent.';
                    };
                    field('clear').onclick = () => { field('form').reset(); field('form').hidden = false; };
                    field('signup').onclick = () => {
                      const creating = field('password').autocomplete !== 'new-password';
                      field('password').autocomplete = creating ? 'new-password' : 'current-password';
                      document.querySelector('h1').textContent = document.querySelector('form button').textContent =
                        creating ? 'Create account' : 'Sign in';
                      field('signup').textContent = creating ? 'Sign in form' : 'Create account form';
                      field('clear').click();
                    };
                    field('done').onclick = () => { field('done').disabled = true; };
                    setInterval(() => {
                      if (field('form').hidden) return;
                      const user = field('username').value, pass = field('password').value;
                      const match = user === 'vane-test' && pass === 'fixture-only-42';
                      if (match) field('result').dataset.matched = 'yes';
                      field('result').textContent = match ? 'Both test values match' :
                        user && pass ? 'Both fields populated' : user || pass ? 'One field populated' : 'Empty';
                    }, 200);
                    </script>
                    """
                } else if path == "/login" {
                    body = "<title>Vane login fixture</title><body><h1>Sign in</h1><form action='/page' method='get'><label>Username <input id='username' name='username' type='text' autocomplete='username'></label> <label>Password <input id='password' name='password' type='password' autocomplete='current-password'></label> <button type='submit'>Sign in</button></form></body>"
                } else {
                    body = "<title>Vane extension fixture</title><style>body{background:#fff;color:#111;font:20px system-ui;padding:40px}</style><body><h1>Extension fixture</h1><p>A controlled white page for content-script checks.</p><a href='/page'>Fixture link</a></body>"
                }
                let data = Data(body.utf8)
                let header = "HTTP/1.1 200 OK\r\nContent-Type: \(script ? "application/javascript" : "text/html; charset=utf-8")\r\nCache-Control: no-store\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8) + data, completion: .contentProcessed { _ in connection.cancel() })
            } }
        }
    }
}
