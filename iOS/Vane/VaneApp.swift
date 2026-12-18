import SwiftUI
import AVFoundation

@main struct VaneApp: App {
    @State private var model = AppModel.shared
    @Environment(\.scenePhase) private var phase
    var body: some Scene {
        WindowGroup {
            RootView().environment(model.library).environment(model.browser).environment(model.sync)
                .task { await model.sync.run() }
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
            if phase == .active { model.browser.archiveIdle(); Task { await model.sync.run() } }
            // Pending tab and history writes land before the app can be suspended.
            if phase == .background { model.browser.flush(wait: true) }
        }
        // A hardware keyboard on iPad (and iPhone): the Mac's shortcuts, listed when ⌘ is held.
        .commands {
            let browser = model.browser
            CommandGroup(replacing: .newItem) {
                Button("New Tab") { browser.editing = .newTab }.keyboardShortcut("t")
                Button("Open Location") { browser.editing = browser.selected == nil ? .newTab : .current }.keyboardShortcut("l")
                Button("Close Tab") { if let tab = browser.selected { browser.close(tab) } }.keyboardShortcut("w")
                Button("Reopen Closed Tab") { browser.reopenClosed() }.keyboardShortcut("t", modifiers: [.command, .shift])
            }
            CommandMenu("Page") {
                Button("Reload") { browser.selected?.webView.reload() }.keyboardShortcut("r")
                Button("Back") { browser.selected?.webView.goBack() }.keyboardShortcut("[")
                Button("Forward") { browser.selected?.webView.goForward() }.keyboardShortcut("]")
                Button("Find on Page") { browser.selected?.webView.findInteraction?.presentFindNavigator(showingReplace: false) }.keyboardShortcut("f")
                Button("Show All Tabs") { browser.editing = nil; browser.select(nil) }.keyboardShortcut("\\", modifiers: [.command, .shift])
            }
        }
    }
}

@MainActor final class AppModel {
    /// One model for the app's scene and its App Intents, which run in the same process.
    static let shared = AppModel()
    let library: Library
    let browser = Browser()
    let sync: Sync
    private init() {
        // Video and audio keep playing with the screen locked or in another app, as in Safari.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        let defaults = UserDefaults.standard
        let device = defaults.string(forKey: "icloud.deviceID") ?? UUID().uuidString
        defaults.set(device, forKey: "icloud.deviceID")
        library = Library(deviceID: device)
        library.deviceName = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        sync = Sync(library: library)
        let (library, browser, sync) = (library, browser, sync)
        library.onSpacesChanged = {
            if let first = library.spaces.first { browser.adoptTabs(keeping: Set(library.spaces.map(\.id)), fallback: first.id) }
        }
        library.onSpacesChanged()
        library.onEdit = { sync.soon() }
        browser.onVisit = { tab in
            if let profile = library.publishingProfile(for: tab.spaceID) { library.addVisit(tab.url, title: tab.title, profile: profile) }
        }
        browser.syncedHistory = { library.syncHistory ? library.syncedHistory : [] }
        browser.onTabsChanged = { sync.soon() }
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { browser.unloadHidden() }
        }
        library.ownTabs = {
            browser.tabs.enumerated().compactMap { index, tab in
                guard ["http", "https"].contains(tab.url.scheme ?? ""), let profile = library.publishingProfile(for: tab.spaceID) else { return nil }
                let space = library.spaces.first { $0.id == tab.spaceID && !$0.isLocal }?.id
                return RemoteTab(id: "\(device)|\(profile)|\(tab.id.uuidString)", deviceID: device, deviceName: library.deviceName,
                                 profileID: profile, spaceID: space, url: tab.url, title: tab.title, position: index, at: nil)
            }
        }
    }

    /// Widgets, controls, Shortcuts and links from other apps all end up here.
    func handle(_ link: VaneLink) {
        switch link {
        case .search:
            browser.editing = .newTab
        case .open(let url):
            // Recent, so the new-search sheet doesn't open over the page as Vane comes forward.
            browser.externalOpen = .now
            browser.open(url)
        }
    }
}
