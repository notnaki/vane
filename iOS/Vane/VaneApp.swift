import SwiftUI
import AVFoundation

@main struct VaneApp: App {
    /// Made when the app first shows something, not when iOS starts it ahead of time: after a
    /// restart that can be before the phone is unlocked, when neither files nor settings can be read.
    private var model: AppModel { .shared }
    private var browser: Browser { model.browser }
    @Environment(\.scenePhase) private var phase
    /// Vane has been in the background since it was last in front.
    @State private var away = false
    var body: some Scene {
        WindowGroup {
            RootView().environment(model.library).environment(model.browser).environment(model.sync)
                .task { await model.sync.run() }
                // ⌘= as well, as on the Mac: + is on the same key with Shift.
                .background { Button("Zoom In") { onPage { $0.stepTextSize(1) } }.keyboardShortcut("=").hidden() }
                // Links from other apps, including when Vane is the default browser,
                // a Mac backup opened from Files or AirDrop, and `vane://` links from widgets and controls.
                .onOpenURL { url in
                    if url.isFileURL { MacBackupImport.start(url, library: model.library, sync: model.sync, confirm: true); return }
                    if let link = VaneLink(url) { return model.handle(link) }
                    guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
                    model.handle(.open(url))
                }
        }
        .onChange(of: phase) { _, phase in
            if phase == .active {
                model.browser.archiveIdle()
                // Control Center, a notification or a Face ID prompt also ends here: no second
                // exchange within a minute for those, unless the last one failed. Coming back from another app always syncs.
                if away || (!model.sync.busy && model.sync.status != "Up to date") || (model.sync.lastSuccess?.timeIntervalSinceNow ?? -.infinity) < -60 { Task { await model.sync.run() } }
                away = false
            }
            // Pending tab and history writes land before the app can be suspended.
            if phase == .background { away = true; model.browser.flush(wait: true); model.library.flush(); model.sync.finishInBackground() }
        }
        // A hardware keyboard on iPad (and iPhone): the Mac's shortcuts, listed when ⌘ is held.
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Tab") { uncovered { browser.editing = .newTab } }.keyboardShortcut("t")
                Button("New Incognito Tab") { uncovered { browser.switchSpace(SpaceRow.incognito.id); browser.editing = .newTab } }.keyboardShortcut("n", modifiers: [.command, .shift])
                // Not while the search sheet is open: what you typed for a new tab would go to this one.
                Button("Open Location") { uncovered { if browser.editing == nil { browser.editing = browser.selected == nil ? .newTab : .current } } }.keyboardShortcut("l")
                // Over a page, the search sheet for a new tab is what closes, not the page behind it.
                Button("Close Tab") { uncovered { if browser.editing == .newTab { browser.editing = nil } else if let tab = browser.selected { browser.close(tab) } } }.keyboardShortcut("w")
                Button("Reopen Closed Tab") { uncovered { browser.reopenClosed() } }.keyboardShortcut("t", modifiers: [.command, .shift])
            }
            CommandMenu("Page") {
                Button("Reload") { onPage { $0.reload() } }.keyboardShortcut("r")
                Button("Back") { onPage { $0.webView.goBack() } }.keyboardShortcut("[")
                Button("Forward") { onPage { $0.webView.goForward() } }.keyboardShortcut("]")
                Button("Find on Page") { onPage { $0.find() } }.keyboardShortcut("f")
                Button("Zoom In") { onPage { $0.stepTextSize(1) } }.keyboardShortcut("+")
                Button("Zoom Out") { onPage { $0.stepTextSize(-1) } }.keyboardShortcut("-")
                Button("Actual Size") { onPage { $0.stepTextSize(nil) } }.keyboardShortcut("0")
                Button("Next Tab") { uncovered { if browser.editing == nil { browser.selectNext(1) } } }.keyboardShortcut("]", modifiers: [.command, .shift])
                Button("Previous Tab") { uncovered { if browser.editing == nil { browser.selectNext(-1) } } }.keyboardShortcut("[", modifiers: [.command, .shift])
                Button("Show All Tabs") { uncovered { browser.editing = nil; browser.select(nil) } }.keyboardShortcut("\\", modifiers: [.command, .shift])
            }
        }
    }
}

/// Not while a sheet, a question or a page filling the screen is up: a shortcut would act behind it.
@MainActor private func uncovered(_ action: () -> Void) {
    let window = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    if window?.rootViewController?.presentedViewController == nil, AppModel.shared.browser.selected?.isFullscreen != true { action() }
}

/// Nor while the search sheet covers the page: Find would open under it, Back would change the page unseen.
@MainActor private func onPage(_ action: (Tab) -> Void) {
    let browser = AppModel.shared.browser
    uncovered { if browser.editing == nil, let tab = browser.selected { action(tab) } }
}

@MainActor final class AppModel {
    /// One model for the app's scene and its App Intents, which run in the same process.
    static let shared = AppModel()
    let library: Library
    let browser = Browser()
    let sync: Sync
    private let cover: PrivacyCover
    private init() {
        // Video and audio keep playing with the screen locked or in another app, as in Safari.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        let defaults = UserDefaults.standard
        let device = defaults.string(forKey: "icloud.deviceID") ?? UUID().uuidString
        defaults.set(device, forKey: "icloud.deviceID")
        library = Library(deviceID: device)
        library.deviceName = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        sync = Sync(library: library)
        cover = PrivacyCover { [library, browser] in PrivacyCover.hides(browser, library) }
        let (library, browser, sync) = (library, browser, sync)
        ProfileStores.profile = { space in library.spaces.first { $0.id == space }?.profileID }
        library.onSpacesChanged = {
            if let first = library.spaces.first { browser.adoptTabs(keeping: Set(library.spaces.map(\.id)), fallback: first.id) }
            // Now that no tab is in it: what a deleted profile left behind, also from an earlier launch.
            // Not while no synced profile is here: removing iCloud data drops them without deleting
            // them, and they come back with the same ids.
            ProfileStores.sweep { library.profileIDs.flatMap { $0.isSubset(of: [Local.profile]) ? nil : $0 } }
        }
        library.onSpacesChanged()
        library.onEdit = { sync.soon() }
        browser.homes = { library.homes }
        browser.lockedHomes = { library.lockedHomes }
        browser.opensFreely = { url, space in library.opensFreely(url, space: space) }
        browser.archiveIdle()    // once it knows which tabs stay
        browser.lockFolders()
        // On the way back, still under the cover: what plays in a locked folder's tab plays on until then.
        NotificationCenter.default.addObserver(forName: UIScene.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { browser.lockFolders() }
        }
        browser.onVisit = { visit, space in
            if sync.enabled, let profile = library.publishingProfile(for: space) { library.addVisit(visit.url, title: visit.title, profile: profile, at: visit.at) }
        }
        library.onVisitsDeleted = { browser.forget(published: $0) }
        browser.syncedHistory = { library.syncHistory ? library.syncedHistory : [] }
        browser.onTabsChanged = { sync.soon() }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { browser.unloadHidden() }
        }
        // Flicked away in the app switcher, Vane may end without ever being in the background.
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { browser.flush(wait: true); library.flush() }
        }
        library.ownTabs = {
            browser.tabs.enumerated().compactMap { index, tab in
                guard browser.goesToOtherDevices(tab), let profile = library.publishingProfile(for: tab.spaceID) else { return nil }
                let space = library.spaces.first { $0.id == tab.spaceID && !$0.isLocal }?.id
                // The Space is part of the identity: deleting it retires the records of the tabs in it
                // for good, so a tab moved out of one needs a new record.
                return RemoteTab(id: "\(device)|\(profile)|\(space?.uuidString ?? "")|\(tab.id.uuidString)", deviceID: device, deviceName: library.deviceName,
                                 profileID: profile, spaceID: space, url: tab.url.withoutSignIn ?? tab.url, title: tab.title, position: index, at: nil)
            }
        }
    }

    /// Widgets, controls, Shortcuts and links from other apps all end up here.
    func handle(_ link: VaneLink) {
        // Recent, so the new-search sheet doesn't open over the page as Vane comes forward; it also closes open sheets.
        browser.externalOpen = .now
        MacBackupImport.share?.presentingViewController?.dismiss(animated: true)
        browser.selected?.leaveFullscreen()
        switch link {
        case .search:
            browser.editing = .newTab
        case .open(let url):
            browser.open(url)
        }
    }
}
