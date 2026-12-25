import AppKit
import vane

/// Where a link from another app goes once bootstrap is done, and asking to be the default
/// browser. Moved out of vane's URLHandling.swift and AirTraffic.swift: vane keeps the
/// Apple Event handler, `URLHandling.open` (the bootstrap gate) and `normalize`, and hands
/// the batch here through `LinksHooks.openURLs` — once per external open, never per frame.
extension URLHandling {
    package static func openReady(_ urls: [URL]) {
        // A local file only if Vane can draw it. A GetURL/odoc event is attacker-reachable
        // and Launch Services is not the only thing that can send one, so `open -a Vane
        // archive.zip` must not reach a tab — WebKit would treat an unrenderable file as a
        // download and copy it into ~/Downloads.
        // Filtered in place rather than partitioned, because the order of the batch is the
        // order the links were sent in and the loop below relies on it.
        let openable = Set(Files.opens(urls))
        let urls = urls.filter { !$0.isFileURL || openable.contains($0) }
        guard !urls.isEmpty else { return }
        // A loop, not `filter`: `hand` opens windows, and `filter`'s order of evaluation is
        // not the batch's order to rely on for side effects. Three links from one message
        // must arrive in the order they were sent.
        var rest: [URL] = []
        for url in urls where !AirTraffic.hand(url) { rest.append(url) }
        // `hasWindow` is read after the rules have run: a rule that just opened the first
        // window is exactly why the link under it should become a tab in it.
        if !rest.isEmpty {
            // Never a private window, as in `AirTraffic.target`.
            let window = Windows.main.flatMap { $0.isPrivate ? nil : $0 }
                ?? Windows.current(in: ProfileManager.activeProfileID)
            switch LittleArc.route(preferLittle: Prefs.openLinksInLittleArc, hasWindow: window != nil) {
            case .little:    rest.forEach { LittleArc.open($0) }
            case .tab:
                rest.forEach { window?.newTab($0) }
                // Behind a private window, it would look like nothing happened.
                if window?.window?.isMiniaturized == true { window?.window?.deminiaturize(nil) }
                // Always raised: even the front browser window can sit behind Settings, History
                // or a Little Vane, which `activate` would bring back as the key window.
                window?.window?.makeKeyAndOrderFront(nil)
            case .newWindow: Windows.open(urls: rest)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Default browser

    /// LaunchServices answers for a concrete url, not a scheme; https is the one that
    /// decides whether the OS thinks you are a browser.
    package static var isDefaultBrowser: Bool {
        guard let me = Bundle.main.bundleIdentifier,
              let app = NSWorkspace.shared.urlForApplication(toOpen: URL(string: "https://example.com")!),
              let handlerID = Bundle(url: app)?.bundleIdentifier
        else { return false }
        return handlerID == me
    }

    /// macOS 12+ API, so no LSSetDefaultHandlerForURLScheme fallback is reachable at our
    /// 26.0 deployment target. macOS puts up its own "Use Vane as your default browser?"
    /// confirmation; a refusal there comes back as an error, not a silent no-op.
    /// `answered` runs once macOS has the user's answer, whatever it was.
    package static func makeDefaultBrowser(answered: @escaping @MainActor () -> Void = {}) {
        let me = Bundle.main.bundleURL
        // https alone is what puts up macOS's one "default web browser?" question. Asking
        // for http in the same breath made a second request race that dialog and fail at
        // once with "The file couldn't be opened" — an alert over a question the user had
        // not answered yet. So http follows only once https has been answered, and a
        // refusal in the system's own dialog is not an error worth a second dialog.
        NSWorkspace.shared.setDefaultApplication(at: me, toOpenURLsWithScheme: "https") { error in
            // Only Sendable pieces cross to the main actor; NSError is not.
            let reason = error?.localizedDescription
            let refused = (error as NSError?).map {
                $0.domain == NSCocoaErrorDomain && $0.code == NSUserCancelledError
            } ?? false
            Task { @MainActor in
                answered()
                if reason == nil || isDefaultBrowser {
                    NSWorkspace.shared.setDefaultApplication(at: me, toOpenURLsWithScheme: "http") { _ in }
                    return
                }
                guard !refused, let reason else { return }
                let alert = NSAlert()
                alert.messageText = "Couldn’t make Vane the default browser"
                alert.informativeText = reason
                    + "\n\nYou can set it by hand in System Settings → Desktop & Dock → Default web browser."
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    private static let askedKey = "askedToBeDefaultBrowser"

    /// The packager opts stable signed releases in. Missing metadata is a test build,
    /// including bare executables and temporary browsercheck bundles.
    static func defaultBrowserPromptAllowed(in bundle: Bundle) -> Bool {
        bundle.bundleIdentifier == "io.github.notnaki.vane"
            && bundle.object(forInfoDictionaryKey: "VaneDefaultBrowserPromptEnabled") as? Bool == true
    }

    /// Asked exactly once, ever. A browser that renews this question every launch is a
    /// browser people uninstall.
    package static func promptIfNotDefaultOnce() {
        guard defaultBrowserPromptAllowed(in: .main) else { return }
        let defaults = UserDefaults.vane
        guard !defaults.bool(forKey: askedKey), !isDefaultBrowser else { return }
        defaults.set(true, forKey: askedKey)

        let alert = NSAlert()
        alert.messageText = "Make Vane your default browser?"
        alert.informativeText = "Links from other apps will open in Vane. You’ll only be asked once."
        alert.addButton(withTitle: "Make Default")
        alert.addButton(withTitle: "Not Now").keyEquivalent = "\u{1b}"
        if alert.runModal() == .alertFirstButtonReturn { makeDefaultBrowser() }
    }
}

extension AirTraffic {
    // MARK: - Doing it

    /// `URLHandling.open`'s first question about every incoming link. True when a rule took
    /// it, so the caller leaves it alone.
    package static func hand(_ url: URL) -> Bool {
        let profile = ProfileManager.shared.active
        let spaces = ProfileManager.shared.spaces(for: profile.id)
        // A rule may name a Space of any profile: an Arc import brings one rule list for all.
        let everywhere = ProfileManager.shared.profiles.flatMap { ProfileManager.shared.spaces(for: $0.id) }
        guard let destination = route(url: url, rules: rules, spaces: everywhere) else { return false }
        switch destination {
        case .littleArc:
            LittleArc.open(url)
        case .space(let id):
            open(url, in: everywhere.first { $0.id == id })
        case .mostRecentSpace:
            // "Most recent" means the Space the user is *looking at*, and only failing that
            // the one the profile was last left in — the same order `LittleArc.spaceMenu`
            // ticks a row in. Reading the persisted id first would drag the frontmost
            // window off the Space it is showing to a Space it was in yesterday, tearing
            // its strip down on the way; asking the live window first makes `switchTo` the
            // no-op it should be.
            let last = target(in: profile.id)?.currentSpaceID
                ?? TabStore.lastSpaceID(for: profile.id)
            open(url, in: Spaces.pick(asked: nil, last: last, from: spaces))
        }
        return true
    }

    /// The window a rule may put a tab in: an ordinary one, never a Little Arc and never a
    /// Private Window — which is spaceless by design, so `switchTo` refuses on one and a
    /// link routed there would land in whatever that window was showing with the rule
    /// looking ignored. Exactly what `Windows.current(in:isPrivate:)` answers by default.
    private static func target(in profileID: UUID) -> TabStore? {
        Windows.current(in: profileID)
    }

    /// A link into a named Space: a Today tab in a window showing that Space, switching one
    /// over if it is showing another, and opening one if the profile has none up. `nil`
    /// cannot happen through `route` — it filters deleted Spaces out — but "Most Recent
    /// Space" for a profile with no Spaces at all reaches here, and doing nothing would eat
    /// the link, so it falls back to a plain window.
    private static func open(_ url: URL, in space: Space?) {
        // A window already showing the Space takes the tab, rather than the front one being
        // switched over to it (as `ControlMethods.storeShowing` does).
        let showing = TabStore.all.filter {
            $0.profileID == space?.profileID && $0.currentSpaceID == space?.id
                && !$0.isLittle && !$0.isParked && !$0.isPrivate && $0.window != nil
        }
        guard let space, let window = Windows.front(showing) ?? target(in: space.profileID) else {
            Windows.open(urls: [url], space: space)
            return
        }
        if window.currentSpaceID != space.id { window.switchTo(space: space) }
        window.newTab(url)
        if window.window?.isMiniaturized == true { window.window?.deminiaturize(nil) }
        window.window?.makeKeyAndOrderFront(nil)
    }
}
