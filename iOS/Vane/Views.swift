import AVFoundation
import Combine
import SwiftUI
import LocalAuthentication

/// Laid out like Arc Search: the page takes the screen, a short bar at its foot holds the tab
/// stack, + and the page menu; + (and coming back to Vane) opens search with the keyboard up.
/// With no page open, the Space's tabs sit side by side on its colours.
struct RootView: View {
    @Environment(Library.self) private var library
    @Environment(Browser.self) private var browser
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var still
    @State private var settings = false
    @State private var noArticle = false
    @State private var mac = false
    @State private var archive = false
    @State private var themeDemo = false
    @State private var switcherDemo = false
    /// Where the Spaces home's Space pill is, so a tap on it through the search backdrop still opens the Spaces.
    @State private var spacePill: CGRect = .null
    @State private var menu = false
    @State private var away: Date?
    @AppStorage("onboarded") private var onboarded = false
    /// Drives the onboarding cover. A binding computed from `onboarded` left the cover up after Skip setup or Start browsing until relaunch.
    @State private var onboarding = !UserDefaults.standard.bool(forKey: "onboarded")

    private var space: SpaceRow? { library.space(browser.spaceID) }
    /// How far the keyboard reaches above the bottom safe area.
    @State private var keyboard: CGFloat = 0
    /// The keyboard on screen is for a field in the page, not the search sheet.
    @State private var pageKeyboard = false
    /// The search sheet is in place, below the screen until `raised` (see onChange of `browser.editing`).
    @State private var searching = false
    @State private var raised = false
    /// Counts closes, so a close that was overtaken by reopening and closing again doesn't
    /// take the sheet away in the middle of the later one.
    @State private var closes = 0

    var body: some View {
        ZStack(alignment: .bottom) {
            if let tab = browser.selected {
                // The Space's colours behind everything; the page sits on them as a card.
                Wash(space: space, full: true)
                // The page is a card on the Space's colours, as on the Mac: it ends above the bar with
                // rounded corners (so its own fixed bars stay in view), and runs to the foot while reading.
                // An opaque layer where the page sits: a page fading in, or one not yet painted under
                // the status bar, shows the page's colour here, never the Space.
                UnevenRoundedRectangle(bottomLeadingRadius: tab.collapsed ? 0 : Look.pageRadius,
                                       bottomTrailingRadius: tab.collapsed ? 0 : Look.pageRadius, style: .continuous)
                    .fill(Color(uiColor: tab.pageColor ?? .systemBackground))
                    .padding(.bottom, tab.collapsed ? 0 : Look.barRoom)
                    .ignoresSafeArea(edges: tab.collapsed ? [.top, .bottom] : .top)
                    .animation(.smooth(duration: 0.3), value: tab.collapsed)
                WebContainer(tab: tab).id("\(tab.id) \(tab.profileChanges)")
                    // Under the status bar while a page loads: the page's colour (or a plain one), never the Space's grain.
                    .background(Color(uiColor: tab.pageColor ?? .systemBackground))
                    .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: tab.collapsed ? 0 : Look.pageRadius,
                                                      bottomTrailingRadius: tab.collapsed ? 0 : Look.pageRadius, style: .continuous))
                    .padding(.bottom, tab.collapsed ? 0 : Look.barRoom)
                    .ignoresSafeArea(edges: tab.collapsed ? [.top, .bottom] : .top)
                    // Pulled down at the top: the page slides down below the pull actions, so they never
                    // cover it. Drawn shifted only (applied out here, so the page's frame and its
                    // status-bar inset stay put), and masked where it always ends, so it slides under
                    // its own foot and never over the bar.
                    .visualEffect { [depth = tab.pull?.depth ?? 0] content, _ in content.offset(y: depth) }
                    .mask {
                        UnevenRoundedRectangle(bottomLeadingRadius: tab.collapsed ? 0 : Look.pageRadius,
                                               bottomTrailingRadius: tab.collapsed ? 0 : Look.pageRadius, style: .continuous)
                            .padding(.bottom, tab.collapsed ? 0 : Look.barRoom)
                            .ignoresSafeArea(edges: tab.collapsed ? [.top, .bottom] : .top)
                    }
                    .animation(.smooth(duration: 0.3), value: tab.collapsed)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    // Covered by Reader, the page menu or the raised search sheet: VoiceOver mustn't wander into the page beneath.
                    .accessibilityHidden(tab.reading != nil || menu || raised)
                // Loading: a short rounded pill at the top of the screen, filling as the page loads.
                // Always there, so it can fade and grow in as a load starts and fade out as it ends
                // (progress drops back to 0 once the page has loaded).
                let loading = tab.progress > 0
                LoadPill(progress: tab.progress, colors: space?.palette.compactMap { Color(hex: $0) } ?? [], sweeping: loading)
                    .opacity(loading ? 1 : 0)
                    .scaleEffect(loading ? 1 : 0.7, anchor: .top)
                    .animation(.smooth(duration: 0.35), value: loading)
                    .accessibilityHidden(!loading || menu || raised)
                    .frame(maxHeight: .infinity, alignment: .top)
                if let pull = tab.pull {
                    PullActions(pull: pull, color: tab.pageColor).frame(maxHeight: .infinity, alignment: .top)
                }
                // Reader is a mode of the tab: the article takes the page's place, under the same bar.
                if let article = tab.reading {
                    // Its own per tab: another tab's article opens at its top, not at the scroll of the one before.
                    ReaderView(article: article).id(tab.id).padding(.bottom, Look.barRoom).transition(.opacity)
                        .accessibilityElement(children: .contain)
                        .accessibilityAction(.escape) { tab.reading = nil }
                        .accessibilityHidden(menu || raised)
                }
            } else {
                ZStack {
                    Wash(space: space, full: true)
                    TabSwitcher(openArchive: { archive = true }, pillFrame: $spacePill)
                        .padding(.bottom, Look.barRoom)
                        .dropDestination(for: URL.self) { urls, _ in
                            let web = urls.filter { ["http", "https"].contains($0.scheme ?? "") }
                            web.forEach { browser.open($0) }
                            return !web.isEmpty
                        }
                        .modifier(OnWash(space: space))
                }
                .accessibilityHidden(raised)
                .transition(.opacity.combined(with: .scale(scale: 1.04)))
            }
            DownloadPill().padding(.bottom, Look.barRoom + 8)
                .accessibilityHidden(menu || raised)
            if menu, let tab = browser.selected, let space = space ?? library.spaces.first {
                Color.black.opacity(0.25).ignoresSafeArea()
                    .onTapGesture { menu = false }
                    .transition(.opacity)
                PageMenu(tab: tab, space: space, close: { menu = false }, noArticle: $noArticle)
                    .padding(.horizontal, 10).padding(.bottom, Look.barRoom + 6)
                    .transition(.scale(scale: 0.85, anchor: .bottomTrailing).combined(with: .opacity))
            }
            BottomBar(space: space, menu: $menu, openSettings: { settings = true }, openMac: { mac = true })
                .modifier(OnWash(space: space))
                // Out of the way while typing into a page; the keyboard's own bar takes its place.
                .opacity(pageKeyboard ? 0 : 1)
                .accessibilityHidden(pageKeyboard || raised)
            if searching {
                // The page or Space stays in view above the sheet, dimmed; a tap there cancels.
                Color.black.opacity(raised ? browser.selected == nil ? 0.08 : 0.3 : 0).ignoresSafeArea()
                    // The Space pill stays in view above the sheet: a tap on it closes the search and opens the Spaces.
                    .onTapGesture(coordinateSpace: .global) { point in
                        browser.editing = nil
                        if browser.selected == nil, spacePill.contains(point) { switcherDemo = true }
                    }
                    .allowsHitTesting(raised)
                    // VoiceOver can scrub the sheet away; Switch Control and Voice Control need something to press.
                    .accessibilityElement().accessibilityLabel("Cancel").accessibilityAddTraits(.isButton)
                    .accessibilityAction { browser.editing = nil }
                    .accessibilityAction(.escape) { browser.editing = nil }
                    // After the sheet, whose field comes first.
                    .accessibilitySortPriority(-1)
                    .accessibilityHidden(!raised)
                // The sheet runs to the foot behind the keyboard, so only its list's inset follows the
                // keyboard; it rises when the keyboard does, on the keyboard's curve, so the two move as one.
                SearchSheet(space: space, keyboard: keyboard)
                    // Not .isModal, which would take Cancel (above) away too: what is under the sheet is hidden instead.
                    .accessibilityElement(children: .contain)
                    .accessibilityAction(.escape) { browser.editing = nil }
                    .accessibilityHidden(!raised).allowsHitTesting(raised)
                    .visualEffect { [raised] content, proxy in content.offset(y: raised ? 0 : proxy.size.height + 60) }
            }
        }
        // Reduce Motion: every change in here lands at once, whichever animation it asked for.
        .transaction { if still { $0.animation = nil; $0.disablesAnimations = true } }
        // A page's keyboard covers the bar, as in Safari, instead of lifting the bar and squeezing
        // the page; WebKit scrolls the focused field into view itself. Only the search sheet rides it.
        .ignoresSafeArea(.keyboard)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            guard let screen = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
                  let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
            // The frame is in screen space; an iPad window in Stage Manager or Split View isn't at its origin.
            let frame = window.convert(screen, from: window.screen.coordinateSpace)
            let cover = window.bounds.intersection(frame)
            // Only a keyboard along the bottom counts (iOS 27 insets its bar a little); a floating iPad one covers nothing here.
            let docked = !cover.isNull && cover.maxY >= window.bounds.maxY - 48 && cover.width >= window.bounds.width * 0.8
            let height = docked ? max(0, cover.height - window.safeAreaInsets.bottom) : 0
            // A keyboard that comes up while no search sheet is open belongs to the page.
            pageKeyboard = height > 0 && (browser.editing == nil || pageKeyboard)
            // Already up (no keyboard came in time, or it's changing size): the list's inset follows it smoothly.
            if raised { withAnimation(Look.keyboard) { keyboard = height } } else { keyboard = height }
            // A turn later: UIKit finishes setting the keyboard up after this note, and an animation started
            // now would lose its first frames to that.
            if height > 0, searching, browser.editing != nil, !raised { Task { raise() } }
        }
        .animation(.smooth(duration: 0.3), value: browser.selectedID)
        .animation(.smooth(duration: 0.25), value: menu)
        .animation(.smooth(duration: 0.3), value: browser.selected?.progress ?? 0 > 0)
        .animation(.easeInOut(duration: 0.25), value: browser.selected?.reading)
        .onChange(of: browser.selectedID) {
            menu = false
            // Another page, or the tabs, now fill the screen: VoiceOver starts there, not where the old one's focus was.
            // Under the search sheet (its Incognito switch changes the page too) it stays in the sheet.
            if browser.editing == nil, !raised { UIAccessibility.post(notification: .screenChanged, argument: nil) }
            Task { focusPage() }
        }
        // The sheet is down, and what was hidden under it is back.
        .onChange(of: raised) { if !raised { UIAccessibility.post(notification: .screenChanged, argument: nil) } }
        // Initial: a control or a shortcut that launches Vane asks for a search before this view is there.
        .onChange(of: browser.editing, initial: true) { old, _ in
            if browser.editing != nil {
                // The card's picture is taken now, before the keyboard covers part of the page.
                menu = false; browser.selected?.takeSnapshot()
                // The sheet goes in below the screen and its field takes focus; it rises with the keyboard
                // (above), so the keyboard's start-up cost lands before the motion rather than in it.
                // Without a keyboard (a hardware one, a floating iPad one) it rises on its own.
                searching = true
                Task { try? await Task.sleep(for: .milliseconds(250)); raise() }
                return
            }
            guard old != nil else { return }
            // The keyboard leaves first and the sheet goes down with it: removed while its field still
            // had focus, the sheet used to vanish at once and the keyboard linger over the page after it.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            closes += 1
            let close = closes
            Task {
                withAnimation(Look.keyboard) { raised = false } completion: { if browser.editing == nil, close == closes { searching = false } }
                focusPage()
            }
        }
        .blur(radius: Frost.shared.sheets > 0 ? 18 : 0)
        .animation(.easeOut(duration: 0.3), value: Frost.shared.sheets > 0)
        .sheet(isPresented: $settings) { SettingsView().frostsBehind() }
        .sheet(isPresented: $mac) { MacView().frostsBehind() }
        .sheet(isPresented: $archive) { ArchiveView().frostsBehind() }
        .sheet(isPresented: $themeDemo) { if let space { ThemeEditor(space: space) } }
        .sheet(isPresented: $switcherDemo) { SpaceSwitcher() }
        .alert("Reader isn't available for this page", isPresented: $noArticle) {}
        .modifier(PageTranslationHost())
        .fullScreenCover(isPresented: $onboarding) { Onboarding { onboarded = true; onboarding = false } }
        .preferredColorScheme(space?.appearance == "dark" ? .dark : space?.appearance == "light" ? .light : nil)
        .tint(.primary)
        // Arc Search opens on a new search: at launch, and when you come back after a while.
        .onChange(of: phase) { _, phase in
            if phase == .background { away = .now }
            if phase == .active, let left = away {
                // Spent: Control Centre over the page later isn't coming back to Vane.
                away = nil
                if Date.now.timeIntervalSince(left) > 5 * 60, onboarded { search() }
            }
        }
        // A link from another app shows its page, not a sheet left open over it.
        .onChange(of: browser.externalOpen) { settings = false; mac = false; archive = false; themeDemo = false; switcherDemo = false }
        .task { if onboarded { search() }; demo() }
        .userActivity(NSUserActivityTypeBrowsingWeb, isActive: browser.selected.map { browser.goesToOtherDevices($0) } ?? false) { activity in
            // Checked again: this can run once another tab is in front, and an address that isn't
            // a web page's would end the app here.
            guard let tab = browser.selected, browser.goesToOtherDevices(tab) else { return }
            activity.webpageURL = tab.url.withoutSignIn
            activity.title = tab.title
        }
        .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
            // As a link from another app: the search sheet stays away while Vane comes forward.
            if let url = activity.webpageURL, ["http", "https"].contains(url.scheme ?? "") { browser.editing = nil; AppModel.shared.handle(.open(url)) }
        }
    }

    private func raise() {
        guard searching, browser.editing != nil, !raised else { return }
        withAnimation(Look.keyboard) { raised = true }
    }

    /// As in Safari on an iPad with a keyboard: the space bar and arrows scroll the page you just came to,
    /// and its own field takes what you type, with no click on the page first. WebKit brings up no
    /// on-screen keyboard for this. A turn after the change: the search field has let go, and the page is in.
    private func focusPage() {
        guard UIDevice.current.userInterfaceIdiom == .pad, browser.editing == nil, !presenting,
              let tab = browser.selected, tab.reading == nil else { return }
        tab.webView.becomeFirstResponder()
    }

    /// Any sheet or dialog is up.
    private var presenting: Bool {
        UIApplication.shared.connectedScenes.contains {
            ($0 as? UIWindowScene)?.keyWindow?.rootViewController?.presentedViewController != nil
        }
    }

    private func search() {
        // Not over a link that just came in from another app, an open menu, or any sheet or dialog.
        guard browser.editing == nil, !menu, !presenting, browser.selected?.isFullscreen != true,
              Date.now.timeIntervalSince(browser.externalOpen ?? .distantPast) > 3 else { return }
        browser.editing = .newTab
    }

    /// Debug-only launch arguments for screenshots, e.g. `-demoPanel spaces -demoOpen https://…`.
    private func demo() {
        #if DEBUG
        let defaults = UserDefaults.standard
        if defaults.bool(forKey: "demoSeed"), let space = library.spaces.first {
            for site in ["https://www.apple.com", "https://github.com", "https://en.wikipedia.org", "https://developer.mozilla.org", "https://www.youtube.com", "https://news.ycombinator.com"] {
                library.addFavourite(URL(string: site)!, profile: space.profileID)
            }
            library.addPinned(URL(string: "https://developer.apple.com")!, title: "Apple Developer", space: space)
            library.addPinned(URL(string: "https://www.swift.org")!, title: "Swift.org", space: space)
            var themed = space; themed.colors = ["#6CBAD9", "#C5C6E5", "#F29BBB"]; themed.icon = "sparkles"; themed.grain = 0.4
            library.setTheme(themed)
            library.addSpace("Work", profile: space.profileID)
            browser.open(URL(string: "https://en.wikipedia.org/wiki/Weather_vane")!)
            browser.open(URL(string: "https://www.swift.org/about/")!)
            browser.select(nil)
        }
        if defaults.bool(forKey: "demoIncognito") { browser.switchSpace(SpaceRow.incognito.id) }
        if let raw = defaults.string(forKey: "demoOpen"), let url = URL(string: raw) { browser.editing = nil; browser.open(url) }
        if let dx = defaults.object(forKey: "demoPull") as? String, let value = Double(dx) {
            Task { try? await Task.sleep(for: .seconds(5)); browser.selected?.pull = .init(progress: 1, choice: value < -45 ? .newTab : value > 45 ? .close : .reload, dx: value) }
        }
        if defaults.bool(forKey: "demoCollapsed") {
            Task { try? await Task.sleep(for: .seconds(5)); withAnimation { browser.selected?.collapsed = true } }
        }
        if defaults.string(forKey: "demoPanel").map({ ["settings", "archive", "switcher", "theme", "reader", "translate"].contains($0) }) == true { browser.editing = nil }
        switch defaults.string(forKey: "demoPanel") {
        case "reader": Task { try? await Task.sleep(for: .seconds(4)); if let tab = browser.selected { tab.reading = await tab.article() } }
        case "translate": Task { try? await Task.sleep(for: .seconds(4)); if let tab = browser.selected { PageTranslator.shared.toggle(tab) } }
        case "spaces": browser.editing = nil; browser.select(nil)
        case "tabs": browser.editing = nil; Task { try? await Task.sleep(for: .seconds(8)); browser.select(nil) }
        case "settings": settings = true
        case "address": browser.editing = .current
        case "search": browser.editing = .newTab
        case "searchLoop":
            // Opens and closes search over and over, for recording its motion.
            Task { while true { try? await Task.sleep(for: .seconds(2.5)); browser.editing = browser.editing == nil ? .newTab : nil } }
        case "menu": browser.editing = nil; Task { try? await Task.sleep(for: .seconds(3)); menu = true }
        case "archive": browser.editing = nil; archive = true
        case "theme": themeDemo = true
        case "switcher": browser.select(nil); switcherDemo = true
        default: break
        }
        #endif
    }
}

/// The page's load progress as a short capsule: a faint track, filled in the Space's colours with
/// a soft glow, and a light sweeping across the fill so a slow page still looks alive.
struct LoadPill: View {
    let progress: Double
    let colors: [Color]
    /// Off while hidden, so the sweep doesn't run when nothing is loading.
    var sweeping = true
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        let ink = colors.isEmpty ? [Look.vane, Look.vane.mix(with: .white, by: 0.35)] : colors.count == 1 ? [colors[0], colors[0].mix(with: .white, by: 0.35)] : colors
        Capsule().fill(.primary.opacity(0.1))
            .frame(width: 120, height: 5)
            .overlay(alignment: .leading) {
                Capsule().fill(LinearGradient(colors: ink, startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(5, 120 * progress))
                    .shadow(color: ink[0].opacity(0.6), radius: 4)
                    .overlay {
                        // ponytail: one repeating sweep; stop it when nothing loads if it ever shows in a profile.
                        if sweeping, !still { PhaseAnimator([false, true]) { on in
                            LinearGradient(colors: [.clear, .white.opacity(0.55), .clear], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 30).offset(x: on ? 120 : -30)
                        } animation: { on in on ? .easeInOut(duration: 1.1) : nil }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .clipShape(Capsule()) }
                    }
            }
            .padding(.top, 4)
            .animation(.smooth(duration: 0.3), value: progress)
            .allowsHitTesting(false)
            .accessibilityElement().accessibilityLabel("Loading").accessibilityValue("\(Int(progress * 100))%")
            .accessibilityAddTraits(.updatesFrequently)
    }
}

/// Arc Search's bar: the last two tabs as a little stack on the left, + in the middle, the
/// page menu's chevron on the right, on the Space's colours. While reading it shrinks to the
/// site's name. With no page open: your Mac's tabs, + and Settings.
struct BottomBar: View {
    @Environment(Library.self) private var library
    @Environment(Browser.self) private var browser
    let space: SpaceRow?
    @Binding var menu: Bool
    let openSettings: () -> Void
    let openMac: () -> Void
    @State private var sharing = false

    var body: some View {
        Group {
            if let tab = browser.selected, tab.collapsed, !menu {
                reading(tab)
            } else {
                bar.transition(.opacity.combined(with: .offset(y: 12)))
            }
        }
        .onChange(of: browser.externalOpen) { sharing = false }
        // The page being shared left the screen: closed itself, or its folder locked while Vane was away.
        .onChange(of: browser.selectedID) { sharing = false; MacBackupImport.share?.presentingViewController?.dismiss(animated: true) }
        .sheet(isPresented: $sharing) { if let url = browser.selected?.url { ShareSheet(items: browser.selected.map(shareItems) ?? [url]).presentationDetents([.medium, .large]) } }
    }

    /// Reading: just the site, small, down in the home-indicator strip. A tap brings the bar back.
    private func reading(_ tab: Tab) -> some View {
        Button { withAnimation(.smooth(duration: 0.3)) { tab.collapsed = false } } label: {
            HStack(spacing: 6) {
                SiteIcon(url: tab.url, size: 12)
                Text(URL.shownHost(tab.url.host() ?? "")).font(.caption.weight(.semibold)).lineLimit(1).truncationMode(.head)
            }
            .padding(.horizontal, 12).room(height: 28)
            .glassEffect(.regular.interactive(), in: Capsule())
            .reach(y: 8)
        }
        // Out of the way while you read, so it grows only a little; held, it shows large.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1).accessibilityShowsLargeContentViewer()
        .buttonStyle(.plain)
        .padding(.bottom, -18)
        .accessibilityLabel("Show controls, \(tab.url.host() ?? "")")
        // Voice Control goes by the words on screen.
        .accessibilityInputLabels([URL.shownHost(tab.url.host() ?? ""), "Show controls"])
        .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
    }

    private var bar: some View {
        let tab = browser.selected
        return HStack {
            Group {
                // Over a page only the colours tell which Space it is in, or that it is Incognito.
                if let tab { TabStack(tab: tab, previous: browser.previous).accessibilityValue(space?.name ?? "") } else {
                    round("desktopcomputer", label: "Your Mac", action: openMac)
                        .disabled(library.remoteTabs.isEmpty && library.bookmarks(profile: library.publishingProfile(for: browser.spaceID) ?? Local.profile).isEmpty)
                }
            }
            .frame(width: 52, alignment: .leading)
            Spacer()
            Button { browser.editing = .newTab } label: {
                Image(systemName: "plus").font(.system(size: 17, weight: .medium))
                    .frame(width: 72, height: 34).glassEffect(.clear.interactive(), in: Capsule()).reach(x: 5, y: 5)
            }
            .accessibilityLabel("New Search")
            // Held: tabs closed lately, newest first, as Safari's + does.
            .contextMenu {
                if !browser.closed.isEmpty {
                    Section("Recently Closed") {
                        ForEach(browser.closed.suffix(8).reversed(), id: \.saved.id) { item in
                            Button(item.saved.title.isEmpty ? URL.shownHost(item.saved.url.host() ?? "") : item.saved.title) {
                                withAnimation(.smooth(duration: 0.3)) { browser.reopenClosed(item.saved.id) }
                            }
                        }
                    }
                }
                Button("New Incognito Tab", systemImage: "eyeglasses") { browser.switchSpace(SpaceRow.incognito.id); browser.editing = .newTab }
            }
            .accessibilityActions {
                if !browser.closed.isEmpty { Button("Reopen Closed Tab") { browser.reopenClosed() } }
                Button("New Incognito Tab") { browser.switchSpace(SpaceRow.incognito.id); browser.editing = .newTab }
            }
            Spacer()
            Group {
                if tab != nil {
                    Image(systemName: "chevron.up").font(.system(size: 13, weight: .semibold))
                        .rotationEffect(.degrees(menu ? 180 : 0))
                        .frame(width: 34, height: 34)
                        .glassEffect(menu ? .regular.tint(Color(.systemBackground)).interactive() : .clear.interactive(), in: Circle())
                        .reach(x: 5, y: 5)
                        .onTapGesture { menu.toggle() }
                        // Holding the chevron goes straight to Share, as in Arc Search.
                        .onLongPressGesture { UIImpactFeedbackGenerator(style: .medium).impactOccurred(); menu = false; sharing = true }
                        .accessibilityElement().accessibilityLabel("Page Menu").accessibilityAddTraits(.isButton)
                        .accessibilityValue(menu ? "Expanded" : "Collapsed")
                        .accessibilityAction { menu.toggle() }
                        .accessibilityAction(named: "Share") { sharing = true }
                } else {
                    round("gearshape", label: "Settings", action: openSettings)
                }
            }
            .frame(width: 52, alignment: .trailing)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 26)
        .frame(height: Look.barHeight)
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
        .padding(.bottom, -Look.barSink)
        // The bar sits straight on the Space's colours, drawn behind the page and the tab view.
    }

    private func round(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                .frame(width: 34, height: 34).glassEffect(.clear.interactive(), in: Circle()).reach(x: 5, y: 5)
        }
        .accessibilityLabel(label)
        // The bar's symbols keep their size, as in Safari: held at the accessibility text sizes, one shows large.
        .accessibilityShowsLargeContentViewer { Label(label, systemImage: symbol) }
    }
}

/// The bar's tab button: this tab and the one before it as two small cards. A tap opens the
/// tab switcher; a flick up swaps to the previous tab.
struct TabStack: View {
    @Environment(Browser.self) private var browser
    let tab: Tab
    let previous: Tab?
    @State private var lift: CGFloat = 0

    var body: some View {
        ZStack {
            if let previous { card(previous).rotationEffect(.degrees(-12)).offset(x: -6, y: 2) }
            card(tab).rotationEffect(.degrees(6)).offset(x: 5, y: lift)
        }
        .frame(width: 44, height: Look.barHeight)
        .reach(y: 1)
        .onTapGesture { tab.takeSnapshot(); browser.select(nil) }
        .gesture(DragGesture(minimumDistance: 8).onChanged { value in
            lift = max(-14, min(0, value.translation.height * 0.4))
        }.onEnded { value in
            if value.translation.height < -24 || value.predictedEndTranslation.height < -60, let previous {
                UISelectionFeedbackGenerator().selectionChanged()
                browser.select(previous)
            }
            withAnimation(.spring(duration: 0.3, bounce: 0.35)) { lift = 0 }
        })
        .accessibilityElement()
        .accessibilityLabel("Tabs, \(browser.spaceTabs.count) open")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { tab.takeSnapshot(); browser.select(nil) }
        .accessibilityActions { if let previous { Button("Previous Tab") { browser.select(previous) } } }
        .accessibilityInputLabels(["Tabs"])
        .accessibilityShowsLargeContentViewer { Label("Tabs", systemImage: "square.on.square") }
    }

    private func card(_ tab: Tab) -> some View {
        Group {
            if let snapshot = tab.snapshot {
                Image(uiImage: snapshot).resizable().scaledToFill().frame(width: 19, height: 26, alignment: .top)
            } else {
                SiteIcon(url: tab.url, size: 11).frame(width: 19, height: 26)
            }
        }
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.primary.opacity(0.15), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
    }
}

/// The chevron's menu, above the bar: the address (tap to edit, or copy it), Back, Forward,
/// Reload and Share as tiles, then the page's own actions.
struct PageMenu: View {
    @Environment(Library.self) private var library
    @Environment(Browser.self) private var browser
    let tab: Tab
    let space: SpaceRow
    let close: () -> Void
    @Binding var noArticle: Bool
    @AccessibilityFocusState private var onAddress: Bool
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        Group {
            // The top stays while the actions scroll, but at the accessibility sizes it fills a phone on its side by itself.
            if type.isAccessibilitySize {
                fitted(VStack(spacing: 10) { top; rows })
            } else {
                VStack(spacing: 10) { top; fitted(rows) }
            }
        }
        .buttonStyle(.plain)
        .padding(10)
        .frame(maxWidth: type.isAccessibilitySize ? 560 : 420)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 18, y: 6)
        // Not .isModal: the chevron under it closes it, for Switch Control and Voice Control too. The page is hidden instead.
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape, close)
        .onAppear { onAddress = true }
        // Over the chevron, which on a wide screen is at the end of the bar (560 at most), not of the screen.
        .frame(maxWidth: 560, alignment: .trailing)
    }

    /// Sideways an iPhone has no room for it all, and with large text not upright either.
    private func fitted(_ content: some View) -> some View {
        ViewThatFits(in: .vertical) {
            content
            // Without the material's own text colours, which come out almost invisible inside a scroll view.
            ScrollView { content }.environment(\.backgroundMaterial, nil).scrollIndicatorsFlash(onAppear: true)
        }
    }

    @ViewBuilder private var top: some View {
        HStack(spacing: 10) {
            Button { close(); browser.editing = .current } label: {
                HStack(spacing: 8) {
                    SiteIcon(url: tab.url, size: 16)
                    // The site first and never cut from its end (that is where the real
                    // domain is); the path gives way before it.
                    let parts = URL.shownParts(tab.url.absoluteString)
                    HStack(spacing: 0) {
                        Text(parts.site).lineLimit(1).truncationMode(.head).layoutPriority(1)
                            // At the accessibility sizes it has the row alone, and shrinks before it is cut.
                            .minimumScaleFactor(type.isAccessibilitySize ? 0.5 : 1)
                        if !type.isAccessibilitySize { Text(parts.rest).lineLimit(1).truncationMode(.tail) }
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .reach(y: 13)
            }
            .accessibilityLabel("Edit Address, \(tab.url.host() ?? "")")
            .accessibilityInputLabels(["Edit Address", URL.shownHost(tab.url.host() ?? "")])
            .accessibilityFocused($onAddress)
            Button { UIPasteboard.general.url = tab.url; UINotificationFeedbackGenerator().notificationOccurred(.success); close() } label: {
                Image(systemName: "doc.on.doc").font(.subheadline).reach(x: 10, y: 13).dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
            .accessibilityLabel("Copy Address")
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 12).room(height: 40)
        .background(GroundFill(strength: 1.4), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        // Two by two at the accessibility sizes, where a quarter of the width doesn't hold "Forward".
        if type.isAccessibilitySize {
            HStack(spacing: 8) { moves }
            HStack(spacing: 8) { sends }
        } else {
            HStack(spacing: 8) {
                moves
                sends
            }
        }
    }

    private var rows: some View {
        VStack(spacing: 0) {
            if !space.isIncognito, Library.canKeep(tab.url) {
                // Each way to keep the page, filled when it already is one; tapping again undoes it.
                let favourite = library.favourites(profile: space.profileID).first { $0.url == tab.url }
                let pin = library.pin(tab.url, space: space.id)
                item(favourite == nil ? "Add to Favourites" : "Remove from Favourites", favourite == nil ? "star" : "star.fill") {
                    if let favourite { library.remove(favourite.id); browser.release(favourite.url) }
                    else { library.addFavourite(tab.url, profile: space.profileID); browser.keep(tab); Self.confirm() }
                }
                item(pin == nil ? "Pin to \(space.name)" : "Unpin", pin == nil ? "pin" : "pin.fill") {
                    if let pin { library.remove(pin.id); browser.release(pin.url) }
                    else { library.addPinned(tab.url, title: tab.title, space: space); browser.keep(tab); Self.confirm() }
                }
            }
            item(tab.reading == nil ? "Reader" : "Close Reader", tab.reading == nil ? "doc.plaintext" : "doc.plaintext.fill") {
                if tab.reading != nil { tab.reading = nil } else {
                    let url = tab.url
                    // Left for another page or tab while the article was read: that one's Reader isn't this one's.
                    Task { let article = await tab.article(); guard tab.url == url else { return }; tab.reading = article; noArticle = article == nil && browser.selectedID == tab.id }
                }
            }
            item(tab.translation == nil ? "Translate Page" : "Show Original", "translate") { PageTranslator.shared.toggle(tab) }
            textSize
            let desktop = tab.desktop ?? SitePrefs.desktop(tab.url) ?? SitePrefs.desktopByDefault(tab.webView)
            item(desktop ? "Request Mobile Site" : "Request Desktop Site", desktop ? "iphone" : "desktopcomputer") {
                // Incognito remembers it for this tab only.
                if tab.isPrivate { tab.desktop = !desktop } else { SitePrefs.setDesktop(!desktop, for: tab.url) }
                tab.reload()
            }
            item("Find on Page", "text.magnifyingglass") { tab.find() }
            item("Close Tab", "xmark", role: .destructive) { withAnimation(.smooth(duration: 0.3)) { browser.close(tab) } }
        }
    }

    @ViewBuilder private var moves: some View {
        tile("Back", "chevron.backward") { tab.webView.goBack() }.disabled(!tab.canGoBack)
        tile("Forward", "chevron.forward") { tab.webView.goForward() }.disabled(!tab.canGoForward)
    }
    @ViewBuilder private var sends: some View {
        tile("Reload", "arrow.clockwise") { tab.reload(); close() }
        tile("Share", "square.and.arrow.up") { close(); MacBackupImport.present(UIActivityViewController(activityItems: shareItems(tab), applicationActivities: nil)) }
    }
    private func tile(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { tileLabel(title, symbol) }
    }
    /// The menu closes on tap, so a kept page confirms with a success tap instead.
    static func confirm() { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    /// Reader's own size, for every article, as in Safari; the menu sets it while Reader is on.
    @AppStorage("readerSize") private var readerSize = 1.0
    private var textSize: some View {
        let current = tab.reading != nil ? CGFloat(readerSize) : tab.textSize
        let index = SitePrefs.zoomSteps.firstIndex { $0 >= current - 0.001 } ?? 3
        let percent = "\(Int((current * 100).rounded()))%"
        let steps = Group {
            Button { tab.stepTextSize(-1) } label: { step("textformat.size.smaller") }
                .disabled(index == 0).accessibilityLabel("Smaller Text").accessibilityValue(percent)
            Text(percent).monospacedDigit().font(.subheadline).frame(minWidth: 44)
                .accessibilityHidden(true)
            Button { tab.stepTextSize(1) } label: { step("textformat.size.larger") }
                .disabled(index == SitePrefs.zoomSteps.count - 1).accessibilityLabel("Larger Text").accessibilityValue(percent)
        }
        return Group {
            if type.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Text Size")
                    HStack { steps }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack {
                    Text("Text Size")
                    Spacer()
                    steps
                }
            }
        }
        .padding(.leading, 12).padding(.trailing, 4).room(height: 44)
        .overlay(alignment: .top) { Color.primary.opacity(0.04).frame(height: 0.5).padding(.horizontal, 12) }
    }
    private func step(_ symbol: String) -> some View {
        Image(systemName: symbol).room(width: 36, height: 36).reach(x: 4, y: 4).dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
    private func tileLabel(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium)).accessibilityHidden(true)
                // Tiles that grow with their text stay as tall as each other, whatever their symbol.
                .frame(height: type > .large ? 22 : nil)
            Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity).room(height: 52)
        .background(GroundFill(strength: 1.4), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
    }
    private func item(_ title: String, _ symbol: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role) { action(); close() } label: {
            HStack {
                Text(title)
                Spacer()
                Image(systemName: symbol).iconColumn().accessibilityHidden(true)
            }
            .foregroundStyle(role == .destructive ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
            .padding(.horizontal, 12).room(height: 44)
            .contentShape(Rectangle())
        }
        .overlay(alignment: .top) { Color.primary.opacity(0.04).frame(height: 0.5).padding(.horizontal, 12) }
    }
}

/// The system share sheet, for a long press on the chevron.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Arc Search's tab view: the Space's tabs as cards side by side on its colours, oldest on
/// the left. Swipe a card up to close it. The Space's name and dots sit on top, its favourites
/// under them, and the archive past the oldest card.
struct TabSwitcher: View {
    @Environment(Library.self) private var library
    @Environment(Browser.self) private var browser
    let openArchive: () -> Void
    @Binding var pillFrame: CGRect
    @State private var switching = false
    @State private var theming = false
    @State private var renaming = false
    @State private var deleting = false
    @State private var creating = false
    @State private var name = ""
    @State private var naming: LinkRow?
    @Environment(\.dynamicTypeSize) private var type
    /// The height of a line of a card's title.
    @ScaledMetric(relativeTo: .caption) private var titleLine: CGFloat = 16

    var body: some View {
        let space = library.space(browser.spaceID)
        let tabs = browser.spaceTabs
        VStack(spacing: 0) {
            header(space)
            if let space, !space.isIncognito { favourites(space) }
            if tabs.isEmpty {
                ViewThatFits(in: .vertical) {
                    empty(space)
                    ScrollView { empty(space).frame(maxWidth: .infinity) }
                }
                .frame(maxHeight: .infinity)
            } else {
                carousel(tabs)
            }
        }
        .onChange(of: browser.externalOpen) { switching = false; theming = false }
        .sheet(isPresented: $switching) { SpaceSwitcher() }
        .sheet(isPresented: $theming) { if let space { ThemeEditor(space: space) } }
        .alert("Rename", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField(naming?.url.host() ?? "Name", text: $name)
            Button("Rename") { if let naming { library.setCustomName(naming.id, to: name) } }
            Button("Use Page Title") { if let naming { library.setCustomName(naming.id, to: nil) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename Space", isPresented: $renaming) {
            TextField("Name", text: $name)
            Button("Rename") { if let space, !name.isEmpty { library.renameSpace(space, to: name) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("New Space", isPresented: $creating) {
            TextField("Name", text: $name)
            Button("Create") {
                guard !name.allSatisfy(\.isWhitespace) else { return }
                browser.switchSpace(library.addSpace(name, profile: space.flatMap { $0.isIncognito ? nil : $0.profileID } ?? Local.profile))
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete \(space?.name ?? "this Space")?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Delete Space", role: .destructive) {
                guard let space else { return }
                browser.closeTabs(in: space.id)
                library.deleteSpace(space)
                if let first = library.spaces.first { browser.switchSpace(first.id) }
            }
        } message: {
            Text(space?.isLocal == true ? "Its tabs and pinned tabs are removed." : "Its pinned tabs are also removed from your other synced devices.")
        }
    }

    /// The Space's name (tap to pick another) with its options, and a dot per Space.
    private func header(_ space: SpaceRow?) -> some View {
        let pages = library.spaces + [.incognito]
        return VStack(spacing: 8) {
            // One glass pill: a tap picks another Space, a hold opens this one's options.
            let pill = HStack(spacing: 7) {
                if let space { SpaceMark(space: space, size: 15) }
                Text(space?.name ?? "Vane").font(.headline).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16).room(height: 38)
            .glassEffect(.clear.interactive(), in: Capsule())
            .reach(y: 3)
            Group {
                if let space, !space.isIncognito {
                    Menu {
                        Button("Edit Theme and Icon", systemImage: "paintpalette") { theming = true }
                        Button("Rename", systemImage: "pencil") { name = space.name; renaming = true }
                        Button("New Space", systemImage: "plus") { name = ""; creating = true }
                        if library.spaces.count > 1 { Button("Delete Space", systemImage: "trash", role: .destructive) { deleting = true } }
                    } label: { pill } primaryAction: { switching = true }
                } else {
                    Button { switching = true } label: { pill }
                }
            }
            .accessibilityLabel("Space, \(space?.name ?? ""). Switch Space")
            .accessibilityInputLabels([space?.name ?? "Vane", "Switch Space"])
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { pillFrame = $0 }
            .accessibilityActions {
                if let space, !space.isIncognito {
                    Button("Edit Theme and Icon") { theming = true }
                    Button("Rename") { name = space.name; renaming = true }
                    Button("New Space") { name = ""; creating = true }
                    if library.spaces.count > 1 { Button("Delete Space") { deleting = true } }
                }
            }
            HStack(spacing: 0) {
                ForEach(pages) { page in
                    let here = page.id == browser.spaceID
                    Button { withAnimation(.smooth) { browser.switchSpace(page.id) } } label: {
                        Circle().fill(.primary.opacity(here ? 0.85 : 0.25)).frame(width: 6, height: 6).frame(width: 24, height: 30).reach(y: 5)
                    }
                    .accessibilityLabel(page.name)
                    .accessibilityAddTraits(here ? .isSelected : [])
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.top, 8)
        // Swipe sideways on the name to move between Spaces.
        .gesture(DragGesture(minimumDistance: 20).onEnded { value in
            let ids = pages.map(\.id)
            guard abs(value.translation.width) > 50, let index = ids.firstIndex(of: browser.spaceID) else { return }
            let next = index + (value.translation.width < 0 ? 1 : -1)
            guard ids.indices.contains(next) else { return }
            UISelectionFeedbackGenerator().selectionChanged()
            withAnimation(.smooth) { browser.switchSpace(ids[next]) }
        })
    }

    private func favourites(_ space: SpaceRow) -> some View {
        let links = library.favourites(profile: space.profileID)
        // One row, scrolling sideways when there are more, so the tab cards keep the room.
        return ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(links) { link in
                    Button { browser.open(link.url, home: link.url, shared: library.spaceIDs(profile: space.profileID)) } label: {
                        SiteIcon(url: link.url, size: 26).frame(width: 48, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(PressFill())
                    .accessibilityLabel(link.title)
                    .draggable(link.url)
                    .contextMenu {
                        Text(link.title)
                        edits(link)
                    }
                    .accessibilityActions { edits(link) }
                }
            }
        }
        .scrollIndicators(.hidden)
        .contentMargins(.horizontal, 18, for: .scrollContent)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        // Icons fade out at the sides rather than being cut off there.
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.07),
                                     .init(color: .black, location: 0.93), .init(color: .clear, location: 1)],
                             startPoint: .leading, endPoint: .trailing))
        .padding(.top, 10)
        .frame(maxWidth: 520)
    }

    /// A favourite's options, held for or in VoiceOver's actions.
    @ViewBuilder private func edits(_ link: LinkRow) -> some View {
        Button("Rename", systemImage: "pencil") { name = link.title; naming = link }
        Button("Remove Favourite", systemImage: "star.slash", role: .destructive) { library.remove(link.id); browser.release(link.url) }
    }

    private func carousel(_ tabs: [Tab]) -> some View {
        GeometryReader { geo in
            let width = min(geo.size.width * 0.6, 300)
            // A card's title takes a second line at the accessibility sizes, unless the screen is too low for it.
            let lines = type.isAccessibilitySize && geo.size.height > 320 ? 2 : 1
            let height = min(geo.size.height - (lines == 1 ? 70 : 54 + 2 * titleLine), width * 1.85)
            let archived = browser.archived.contains { $0.spaceID == browser.spaceID }
            ScrollViewReader { cards in
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .center, spacing: 14) {
                        if archived {
                            Button(action: openArchive) {
                                VStack(spacing: 6) {
                                    Image(systemName: "archivebox").font(.system(size: 18, weight: .medium)).accessibilityHidden(true)
                                    Text("Archive").font(.caption2.weight(.medium))
                                }
                                .room(width: 64, height: 88).glassEffect(.clear.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                        ForEach(tabs) { tab in
                            TabCard(tab: tab, width: width, height: height, lines: lines)
                                .transition(.asymmetric(insertion: .opacity, removal: .move(edge: .top).combined(with: .opacity)))
                        }
                    }
                    .scrollTargetLayout()
                    .frame(maxHeight: .infinity)
                }
                .scrollIndicators(.hidden)
                .scrollTargetBehavior(.viewAligned)
                .contentMargins(.horizontal, (geo.size.width - width) / 2, for: .scrollContent)
                .defaultScrollAnchor(.trailing)
                .scrollClipDisabled()
                // At the page you were on, as in Safari: an older one's card could be many swipes from the newest.
                .onChange(of: browser.spaceID, initial: true) {
                    if let last = tabs.max(by: { $0.active < $1.active }) { cards.scrollTo(last.id, anchor: .center) }
                }
            }
        }
        .padding(.top, 8)
    }

    private func empty(_ space: SpaceRow?) -> some View {
        VStack(spacing: 10) {
            Text(space?.isIncognito == true ? "You're browsing Incognito" : "No open tabs").font(.headline)
                .multilineTextAlignment(type.isAccessibilitySize ? .center : .leading)
            Text(space?.isIncognito == true ? "Nothing here is saved or synced. Close the last tab and it's gone." : "Tap + to search or open a page.")
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if browser.archived.contains(where: { $0.spaceID == browser.spaceID }) {
                Button("Archived Tabs", systemImage: "archivebox", action: openArchive).font(.subheadline.weight(.medium)).padding(.top, 6)
            }
        }
        .padding(.horizontal, 40)
    }
}

/// An open tab in the switcher: its site and title above, the page as it last looked below.
/// Swipe it up to close it.
struct TabCard: View {
    @Environment(Library.self) private var library
    @Environment(Browser.self) private var browser
    let tab: Tab
    let width: CGFloat
    let height: CGFloat
    /// The title's, one or two.
    let lines: Int
    @State private var lift: CGFloat = 0
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        let space = library.space(tab.spaceID)
        let keeps = space.map { !$0.isIncognito } ?? false
        let pin = keeps ? library.pin(tab.url, space: tab.spaceID) : nil
        let favourite = keeps ? space.flatMap { s in library.favourites(profile: s.profileID).first { $0.url == tab.url } } : nil
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                SiteIcon(url: tab.url, size: 14)
                // Both lines' height, whether it needs them or not: the cards stay level.
                Text(tab.title).font(.caption.weight(.semibold)).lineLimit(lines, reservesSpace: lines > 1)
                // Marks a tab that is kept, so pinning from the menu shows up here.
                if pin != nil || favourite != nil {
                    Image(systemName: pin != nil ? "pin.fill" : "star.fill").font(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel(pin != nil ? "Pinned" : "Favourite")
                }
            }
            .padding(.leading, 4)
            .opacity(1 - Double(min(1, -lift / 120)))
            Group {
                if let snapshot = tab.snapshot {
                    Image(uiImage: snapshot).resizable().scaledToFill()
                        .frame(width: width, height: height, alignment: .top)
                } else {
                    // Not seen since launch: the site's icon and name on a soft ground, not a blank page.
                    VStack(spacing: 10) {
                        SiteIcon(url: tab.url, size: 52).shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                        Text(URL.shownHost(tab.url.host() ?? "")).font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                            // The card is as wide at every text size: the name shrinks to it before it breaks.
                            .lineLimit(type.isAccessibilitySize ? 1 : nil).minimumScaleFactor(type.isAccessibilitySize ? 0.4 : 1)
                            .padding(.horizontal, type.isAccessibilitySize ? 12 : 0)
                    }
                    .frame(width: width, height: height)
                    .background(GroundFill(strength: 0.6))
                }
            }
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .onTapGesture { browser.select(tab) }
            .contextMenu {
                if let space, keeps { keeping(space, pin: pin, favourite: favourite) }
                Button("Close Tab", systemImage: "xmark", role: .destructive) { close() }
            }
        }
        .frame(width: width)
        .offset(y: lift)
        .opacity(1 - Double(min(0.6, -lift / 400)))
        // Up closes, like the app switcher. A UIKit pan that only starts on an upward drag, so
        // sideways drags always reach the carousel's scroll (a SwiftUI drag here swallows some).
        .gesture(UpwardPan { pan in
            let dy = pan.translation(in: pan.view).y
            switch pan.state {
            case .began, .changed: lift = min(0, dy)
            default:
                if pan.state == .ended, lift < -120 || (lift < -20 && pan.velocity(in: pan.view).y < -600) {
                    withAnimation(.easeOut(duration: 0.2)) { lift = -height } completion: { close() }
                } else {
                    withAnimation(.spring(duration: 0.35, bounce: 0.3)) { lift = 0 }
                }
            }
        })
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tab.title)
        // The label above replaces the combined children, so the pin/star mark is said here.
        .accessibilityValue(pin != nil ? "Pinned" : favourite != nil ? "Favourite" : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { browser.select(tab) }
        .accessibilityAction(named: "Close Tab") { close() }
        .accessibilityActions { if let space, keeps { keeping(space, pin: pin, favourite: favourite) } }
    }

    /// Each way to keep the tab, held for or in VoiceOver's actions.
    @ViewBuilder private func keeping(_ space: SpaceRow, pin: LinkRow?, favourite: LinkRow?) -> some View {
        if Library.canKeep(tab.url) {
            if let favourite {
                Button("Remove from Favourites", systemImage: "star.slash") { library.remove(favourite.id); browser.release(favourite.url) }
            } else {
                Button("Add to Favourites", systemImage: "star") { library.addFavourite(tab.url, profile: space.profileID); browser.keep(tab) }
            }
            if let pin {
                Button("Unpin", systemImage: "pin.slash") { library.remove(pin.id); browser.release(pin.url) }
            } else {
                Button("Pin to \(space.name)", systemImage: "pin") { library.addPinned(tab.url, title: tab.title, space: space); browser.keep(tab) }
            }
        }
    }

    private func close() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.smooth(duration: 0.3)) { browser.close(tab) }
    }
}

/// What the Paste button takes: text, or a link copied as nothing but a link.
private struct Pasted: Transferable {
    let text: String
    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { (text: String) in Pasted(text: text) })
        ProxyRepresentation(importing: { (url: URL) in Pasted(text: url.absoluteString) })
    }
}

/// Searching, as Arc Search does it: a sheet up from the bottom with the field on top and the
/// keyboard already up; the Space's favourites and pinned tabs wait between them.
struct SearchSheet: View {
    @Environment(Library.self) private var library
    @Environment(Browser.self) private var browser
    let space: SpaceRow?
    let keyboard: CGFloat
    @State private var selection: TextSelection?
    @FocusState private var focused: Bool
    @State private var scanning = false
    /// You just said no to the camera: the button goes, as it does at the next launch.
    @State private var refusedCamera = false
    /// The engine's completions for what's typed (Settings → Search Suggestions).
    @State private var completions: [String] = []
    /// The match a hardware keyboard's arrows are on; Return opens it.
    @State private var picked: Match?
    @State private var field: UITextField?
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.scenePhase) private var phase
    private var text: String { browser.query }

    var body: some View {
        // The accessibility text sizes: what isn't needed beside the field leaves its width to what you type.
        let large = type.isAccessibilitySize
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    if !large { Image(systemName: "magnifyingglass").font(.subheadline.weight(.medium)).opacity(0.5).accessibilityHidden(true) }
                    TextField("Search…", text: Binding(get: { browser.query }, set: { browser.query = $0 }), selection: $selection)
                        .focused($focused).keyboardType(.webSearch).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.go).onSubmit { submit() }
                        .onKeyPress(.downArrow) { move(1) }
                        .onKeyPress(.upArrow) { move(-1) }
                        .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) { field = $0.object as? UITextField }
                    if !text.isEmpty {
                        Button { browser.query = "" } label: { Image(systemName: "xmark.circle.fill").opacity(0.4).reach(x: 8, y: 12) }
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                            .accessibilityLabel("Clear")
                    } else if QRScanner.available, !refusedCamera {
                        Button { Task { scanning = await AVCaptureDevice.requestAccess(for: .video); refusedCamera = !scanning } } label: { Image(systemName: "qrcode.viewfinder").opacity(0.55).reach(x: 8, y: 12) }
                            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                            .accessibilityLabel("Scan QR Code")
                    }
                }
                .padding(.horizontal, 12).room(height: 44)
                .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                if browser.editing == .newTab {
                    // Arc Search's Incognito switch, beside the field; just its glasses once you type.
                    let on = space?.isIncognito == true
                    Button {
                        let back = browser.beforeIncognito.flatMap { id in library.spaces.first { $0.id == id }?.id }
                        browser.switchSpace(on ? back ?? library.spaces.first?.id ?? Local.space : SpaceRow.incognito.id)
                    } label: {
                        HStack(spacing: 5) {
                            if text.isEmpty, !large { Text("Incognito").font(.subheadline.weight(.medium)).transition(.opacity) }
                            Image(systemName: on ? "eyeglasses.slash" : "eyeglasses")
                        }
                        .padding(.horizontal, text.isEmpty || large ? 12 : 0).frame(minWidth: 44).room(height: 44)
                        // As tall as the field beside it.
                        .frame(maxHeight: large ? .infinity : nil)
                        .background(on ? AnyShapeStyle(Color.primary.opacity(0.85)) : AnyShapeStyle(Color(.systemBackground)),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .foregroundStyle(on ? AnyShapeStyle(Color(.systemBackground)) : AnyShapeStyle(.primary))
                    }
                    .buttonStyle(.plain)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .accessibilityLabel("Incognito").accessibilityAddTraits(on ? .isSelected : [])
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .trailing)))
                }
            }
            .fixedSize(horizontal: false, vertical: large)
            .padding(.horizontal, 12).padding(.top, 14).padding(.bottom, 6)
            .animation(.smooth(duration: 0.2), value: text.isEmpty)
            .fullScreenCover(isPresented: $scanning) {
                QRScanner { code in
                    scanning = false
                    browser.scanned(code)
                }
                .ignoresSafeArea()
                .overlay(alignment: .topTrailing) {
                    Button { scanning = false } label: { Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44) }
                        .buttonStyle(.glass).padding(20).accessibilityLabel("Close")
                }
            }
            ScrollViewReader { list in
                ScrollView {
                    Group { if idle { start } else { matches } }
                        .padding(.horizontal, 12).padding(.bottom, 16)
                }
                .scrollDismissesKeyboard(.interactively)
                .contentMargins(.bottom, keyboard, for: .scrollContent)
                .contentMargins(.bottom, keyboard, for: .scrollIndicators)
                // The focus stays in the field, so VoiceOver has to be told which row Return now opens.
                .onChange(of: picked) {
                    guard let picked else { return }
                    list.scrollTo(picked)
                    AccessibilityNotification.Announcement(title(picked)).post()
                }
            }
        }
        .frame(maxWidth: 600)
        .background(Color(.secondarySystemBackground), in: UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26, style: .continuous))
        .background(Color(.secondarySystemBackground).ignoresSafeArea(edges: .bottom).padding(.top, 26))
        .padding(.top, browser.selected == nil ? 110 : 70)
        // Escape. A shortcut works wherever the focus is; the text field keeps the key while it is composing.
        .background { Button("Close") { if !composing { browser.editing = nil } }.keyboardShortcut(.cancelAction).hidden() }
        .onAppear(perform: begin)
        .onChange(of: browser.editing) { begin() }
        // A widget's New Search with this one already open starts over too; a link has closed it by now.
        .onChange(of: browser.externalOpen) { scanning = false; begin() }
        .onChange(of: text) { picked = nil }
        // Taking focus puts the caret at the end, undoing the select-all set before it: select the
        // address again once the field has focus, or typing a new one tacked it onto the old.
        .onChange(of: focused) {
            guard focused, browser.editing == .current, let address = browser.selected?.url.absoluteString, browser.query == address else { return }
            Task { selection = TextSelection(range: address.startIndex..<address.endIndex) }
        }
        // A new keystroke cancels the last one's wait, so a fast typist's middle letters never leave the phone.
        .task(id: text) {
            guard SearchEngine.suggests, space?.isIncognito != true, !idle, text != browser.unsent, SearchEngine.mayAsk(text) else { completions = []; return }
            try? await Task.sleep(for: .milliseconds(150))
            // Switched to Incognito (or suggestions off) during the wait: nothing leaves.
            guard !Task.isCancelled, SearchEngine.suggests, browser.spaceID != SpaceRow.incognito.id else { return }
            let found = await browser.engine.suggestions(for: text)
            if !Task.isCancelled { completions = found }
        }
    }

    private func begin() {
        guard let editing = browser.editing else { return }
        // Editing the page you're on starts from its address, all selected so typing replaces it.
        let query = editing == .newTab ? "" : browser.selected?.url.absoluteString ?? ""
        browser.query = query
        selection = TextSelection(range: query.startIndex..<query.endIndex)
        focused = true
    }

    /// What is listed while typing, in order: what you typed itself, the engine's completions, then history.
    private enum Match: Hashable { case typed, phrase(String), visit(Visit) }
    private var phrases: [String] { completions.filter { $0.caseInsensitiveCompare(text) != .orderedSame } }
    private var rows: [Match] {
        let words = phrases.map { Match.phrase($0) }, visits = browser.matches(for: text).map { Match.visit($0) }
        return (blank ? [] : [Match.typed]) + words + visits
    }
    private var blank: Bool { text.allSatisfy(\.isWhitespace) }
    private func title(_ match: Match) -> String {
        switch match {
        case .typed: text
        case .phrase(let phrase): phrase
        case .visit(let visit): visit.title
        }
    }
    private func open(_ match: Match) {
        switch match {
        case .typed: browser.go(typed: text)
        case .phrase(let phrase): browser.go(browser.engine.url(for: phrase))
        case .visit(let visit): browser.go(visit.url)
        }
    }
    /// A Japanese or Chinese keyboard is choosing characters: the arrows and Escape are its own.
    private var composing: Bool { field?.markedTextRange != nil }
    private func submit() {
        // The list may have changed under the arrows' choice: only what still shows opens.
        if let picked, rows.contains(picked) { return open(picked) }
        // Return takes the field's focus, and with nothing to open that left typing and Escape dead.
        // On iPhone, Go puts the keyboard away.
        guard !blank else {
            if UIDevice.current.userInterfaceIdiom == .pad { Task { focused = true } }
            return
        }
        open(.typed)
    }
    private func move(_ step: Int) -> KeyPress.Result {
        guard !idle, !composing, picked != nil || step > 0 else { return .ignored }
        let rows = rows, next = (picked.flatMap { rows.firstIndex(of: $0) } ?? -1) + step
        guard !rows.isEmpty else { return .ignored }
        picked = next < 0 ? nil : rows[min(next, rows.count - 1)]
        return .handled
    }

    /// Nothing typed yet (or only the page's own address).
    private var idle: Bool { text.isEmpty || text == browser.selected?.url.absoluteString }

    /// Before typing: the Space's favourites and pinned tabs, then where you've been lately.
    @ViewBuilder private var start: some View {
        let keeps = space.map { !$0.isIncognito } ?? false
        let favourites = keeps ? library.favourites(profile: space!.profileID) : []
        let pinned = keeps ? library.pinned(space: space!.id) : []
        let folders = keeps ? library.folders(space: space!.id) : []
        let today = folders.filter(\.today)
        let recent = space?.isIncognito == true ? [] : browser.recentPages(6)
        VStack(alignment: .leading, spacing: 8) {
            // Read, so that this is asked again when you come back with something copied in another app.
            let _ = phase
            if UIPasteboard.general.hasStrings || UIPasteboard.general.hasURLs {
                // The system's paste button reads the clipboard without the paste prompt; it goes straight there.
                PasteButton(payloadType: Pasted.self) { pasted in
                    Task { @MainActor in browser.go(typed: pasted.first?.text ?? "") }
                }
                .buttonBorderShape(.capsule).labelStyle(.titleAndIcon).tint(.secondary)
                .padding(.top, 6)
            }
            if !favourites.isEmpty {
                section("Favourites")
                let large = type.isAccessibilitySize
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: large ? 2 : 4), spacing: 12) {
                    ForEach(favourites.prefix(12)) { link in
                        Button { browser.open(link.url, home: link.url, shared: library.spaceIDs(profile: space!.profileID)) } label: {
                            VStack(spacing: 5) {
                                SiteIcon(url: link.url, size: 24)
                                    .frame(maxWidth: .infinity).frame(height: 52)
                                    .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    .accessibilityHidden(true)
                                Text(link.title).font(.caption2).lineLimit(large ? 2 : 1, reservesSpace: large).multilineTextAlignment(large ? .center : .leading)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !pinned.isEmpty || folders.contains(where: { !$0.today }), let space {
                section("Pinned · \(space.name)")
                VStack(spacing: 2) { PinnedRows(space: space.id) { link in browser.open(link.url, home: link.url) } }
            }
            if !today.isEmpty {
                section("Today")
                VStack(spacing: 2) { ForEach(today) { FolderView(folder: $0) { link in browser.open(link.url, home: link.url) } } }
            }
            if !recent.isEmpty {
                section("Recently Visited")
                VStack(spacing: 2) {
                    ForEach(recent, id: \.self) { visit in
                        Row(title: visit.title, detail: host(visit.url), icon: AnyView(SiteIcon(url: visit.url, size: 18))) { browser.go(visit.url) }
                    }
                }
            }
            if space?.isIncognito == true {
                Text("You're browsing Incognito").font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.top, 60)
            }
        }
    }

    private func section(_ title: String) -> some View {
        Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 4).padding(.top, 14)
            .accessibilityAddTraits(.isHeader)
    }

    /// While typing: the search (or address) first, the engine's completions when they're on, then history matches.
    private var matches: some View {
        VStack(spacing: 2) {
            if let destination = Browser.otherApp(text) ?? browser.destination(for: text) {
                let search = destination == browser.engine.url(for: text.trimmingCharacters(in: .whitespacesAndNewlines))
                Row(title: search ? "Search for \u{201C}\(text)\u{201D}" : destination.absoluteString, selected: picked == .typed,
                    icon: AnyView(Image(systemName: search ? "magnifyingglass" : "arrow.up.right"))) { open(.typed) }
                    .id(Match.typed)
            }
            ForEach(phrases, id: \.self) { phrase in
                Row(title: phrase, selected: picked == .phrase(phrase), icon: AnyView(Image(systemName: "magnifyingglass").opacity(0.5))) { open(.phrase(phrase)) } trailing: {
                    // Safari's arrow: the phrase into the field, to keep typing from it.
                    Button { browser.query = phrase + " "; selection = nil } label: {
                        Image(systemName: "arrow.up.left").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                            .room(width: 36, height: 36).reach(x: 4, y: 4).dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    }
                    .buttonStyle(.plain).accessibilityHidden(true)
                }
                // A button inside the row's own button: one element, with the arrow as an action on it.
                .accessibilityAction(named: "Use \(phrase)") { browser.query = phrase + " "; selection = nil }
                .id(Match.phrase(phrase))
            }
            ForEach(browser.matches(for: text), id: \.self) { visit in
                Row(title: visit.title, detail: host(visit.url), selected: picked == .visit(visit), icon: AnyView(SiteIcon(url: visit.url, size: 18))) { open(.visit(visit)) }
                .id(Match.visit(visit))
            }
        }
        .padding(.top, 4)
    }

    private func host(_ url: URL) -> String { URL.shownHost(url.host() ?? "") }
}

/// Your Mac: its open tabs (and other devices'), and the bookmarks synced from it.
struct MacView: View {
    @Environment(Library.self) private var library
    @Environment(Sync.self) private var sync
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        let profile = library.publishingProfile(for: browser.spaceID) ?? Local.profile
        NavigationStack {
            List {
                if !library.bookmarks(profile: profile).isEmpty {
                    NavigationLink { BookmarksView(onOpen: { dismiss() }) } label: { Label("Bookmarks", systemImage: "book") }
                }
                ForEach(library.remoteTabs, id: \.device) { group in
                    Section(group.device) {
                        ForEach(group.tabs) { tab in
                            Button { browser.open(tab.url); dismiss() } label: {
                                HStack(spacing: 12) {
                                    SiteIcon(url: tab.url, size: 20).accessibilityHidden(true)
                                    VStack(alignment: .leading) {
                                        Text(tab.title.isEmpty ? tab.url.absoluteString : tab.title).titleLines()
                                        Text(URL.shownHost(tab.url.host() ?? "")).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .overlay { if library.remoteTabs.isEmpty && library.bookmarks(profile: profile).isEmpty { ContentUnavailableView("Nothing from your Mac yet", systemImage: "desktopcomputer", description: Text("Turn on iCloud sync in Settings on both devices.")) } }
            .navigationTitle("Your Mac").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        // Vane left in front has asked for nothing since it was opened: the Mac's tabs as they are now.
        // Not `.task`, which would stop the exchange half-way when the sheet closes.
        .onAppear { Task { await sync.run() } }
    }
}

/// Tabs archived after sitting unopened, newest first, with how long tabs may sit.
struct ArchiveView: View {
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var type
    @State private var query = ""
    var body: some View {
        // Over the list the empty note would run into the footer at the accessibility text sizes: there it is the first row.
        let note = ContentUnavailableView("No archived tabs", systemImage: "archivebox"), inList = type.isAccessibilitySize
        @Bindable var browser = browser
        let words = Browser.words(query)
        let items = browser.archived.filter { $0.spaceID == browser.spaceID && Browser.has(words, $0.url, $0.title) }
        let calendar = Calendar.current
        let groups: [(String, [Archived])] = [
            ("Today", items.filter { calendar.isDateInToday($0.at) }),
            ("Yesterday", items.filter { calendar.isDateInYesterday($0.at) }),
            ("Earlier", items.filter { !calendar.isDateInToday($0.at) && !calendar.isDateInYesterday($0.at) }),
        ].filter { !$0.1.isEmpty }
        NavigationStack {
            List {
                if inList, items.isEmpty, query.isEmpty { note.listRowBackground(Color.clear) }
                ForEach(groups, id: \.0) { title, rows in
                    Section(title) {
                        ForEach(rows) { item in
                            Button { browser.unarchive(item); dismiss() } label: {
                                HStack(spacing: 12) {
                                    SiteIcon(url: item.url, size: 20).accessibilityHidden(true)
                                    VStack(alignment: .leading) {
                                        Text(item.title).titleLines()
                                        Text(URL.shownHost(item.url.host() ?? "")).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                Section {
                    ArchivePicker(value: $browser.archiveAfter)
                } footer: { Text("Tabs you haven't opened in this long move here. Tabs opened from a favourite or pinned tab stay.") }
            }
            .searchable(text: $query, prompt: "Search archive")
            .overlay { if !inList, items.isEmpty, query.isEmpty { note } }
            .navigationTitle("Archived Tabs").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

struct ArchivePicker: View {
    @Binding var value: Double
    /// In Settings, the row's tile colour; elsewhere just the title.
    var glyph: Color?
    var body: some View {
        Picker(selection: $value) {
            Text("After 12 hours").tag(43_200.0)
            Text("After 1 day").tag(86_400.0)
            Text("After 7 days").tag(604_800.0)
            Text("After 30 days").tag(2_592_000.0)
            Text("Never").tag(0.0)
        } label: {
            if let glyph { Label("Archive Tabs", systemImage: "archivebox.fill").labelStyle(Glyph(color: glyph)) } else { Text("Archive tabs") }
        }
    }
}

/// The Settings app's look: a white glyph on a small coloured tile.
struct Glyph: LabelStyle {
    let color: Color
    @ScaledMetric(relativeTo: .body) private var scaled = 28
    func makeBody(configuration: Configuration) -> some View {
        // A picture beside its row's title, which needs the width more at the largest text sizes.
        let size = min(scaled, 46)
        Label {
            configuration.title
        } icon: {
            configuration.icon.font(.system(size: size / 2, weight: .semibold)).foregroundStyle(.white)
                .frame(width: size, height: size).background(color.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }
}

/// Pinned tabs and their folders. Folders locked on the Mac open only after Face ID or the passcode.
struct PinnedRows: View {
    @Environment(Library.self) private var library
    let space: UUID
    let open: (LinkRow) -> Void
    var body: some View {
        ForEach(library.folders(space: space).filter { !$0.today }) { FolderView(folder: $0, open: open) }
        ForEach(library.pinned(space: space)) { LinkButton(link: $0, open: open) }
    }
}

struct LinkButton: View {
    @Environment(Library.self) private var library
    @Environment(Browser.self) private var browser
    let link: LinkRow
    let open: (LinkRow) -> Void
    @State private var renaming = false
    @State private var name = ""
    var body: some View {
        Row(title: link.title, selected: browser.selected?.home == link.url, icon: AnyView(SiteIcon(url: link.url, size: 18))) { open(link) }
            .draggable(link.url)
            .contextMenu { edits }
            .accessibilityActions { edits }
            .alert("Rename", isPresented: $renaming) {
                TextField(link.url.host() ?? "Name", text: $name)
                Button("Rename") { library.setCustomName(link.id, to: name) }
                Button("Use Page Title") { library.setCustomName(link.id, to: nil) }
                Button("Cancel", role: .cancel) {}
            }
    }
    @ViewBuilder private var edits: some View {
        Button("Rename", systemImage: "pencil") { name = link.title; renaming = true }
        Button("Unpin", systemImage: "pin.slash", role: .destructive) { library.remove(link.id); browser.release(link.url) }
    }
}

struct FolderView: View {
    let folder: FolderRow
    let open: (LinkRow) -> Void
    @State private var expanded = false
    @State private var unlocked = false
    @State private var noPasscode = false
    @Environment(\.scenePhase) private var phase
    /// This view's name in `PrivacyCover.openFolders`: a folder can be on the home and in search at once.
    @State private var shown = UUID()
    var body: some View {
        VStack(spacing: 2) {
            Row(title: folder.name, icon: glyph) { toggle() } trailing: {
                if folder.live != nil {
                    Text("Live").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2).background(.quaternary, in: Capsule())
                        // Marks beside the folder's name, which needs the width more.
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).opacity(0.5)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .accessibilityHidden(true)
            }
            // The chevron's turn is the only sign it is open, and the lock glyph that it is locked.
            .accessibilityValue(expanded ? "Expanded" : folder.locked && !unlocked ? "Locked" : "Collapsed")
            if expanded {
                VStack(spacing: 2) {
                    ForEach(folder.folders) { FolderView(folder: $0, open: open) }
                    ForEach(folder.links) { LinkButton(link: $0, open: open) }
                    if let live = folder.live {
                        Text(folder.links.isEmpty ? "Your Mac fills this folder from GitHub (\(live)). Pull requests appear here after it refreshes."
                                                  : "GitHub · \(live). Your Mac keeps this folder up to date.")
                            .font(.footnote).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 6)
                    } else if folder.today && folder.links.isEmpty && folder.folders.isEmpty {
                        Text("A Today folder: its tabs stay on your Mac.").font(.footnote).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 6)
                    }
                }
                .padding(.leading, 18)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .clipped()
        // Vane left the screen: whoever holds the phone next is asked again.
        .onChange(of: phase) { _, now in
            guard now == .background, folder.locked else { return }
            unlocked = false; expanded = false
        }
        .onAppear { cover(folder.locked && expanded) }
        .onChange(of: folder.locked && expanded) { _, open in cover(open) }
        .onDisappear { cover(false) }
        .alert("Set a passcode to open this folder", isPresented: $noPasscode) {} message: {
            Text("It opens with Face ID, Touch ID or this device's passcode. Turn one on in the Settings app.")
        }
    }
    /// What an open locked folder holds stays out of the app switcher.
    private func cover(_ open: Bool) {
        if open { PrivacyCover.openFolders.insert(shown) } else { PrivacyCover.openFolders.remove(shown) }
    }
    /// The Mac's glyph: an SF Symbol name, or an emoji (never ASCII), as `Folder.iconIsEmoji` decides.
    private var glyph: AnyView {
        if folder.locked && !unlocked { return AnyView(Image(systemName: "lock.fill")) }
        if !folder.icon.allSatisfy(\.isASCII) { return AnyView(Text(folder.icon).font(.body)) }
        return AnyView(Image(systemName: expanded && folder.icon == "folder" ? "folder.fill" : folder.icon))
    }
    private func toggle() {
        guard !expanded, folder.locked, !unlocked else { return withAnimation(.smooth(duration: 0.25)) { expanded.toggle() } }
        Task {
            do {
                guard try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Open \(folder.name)") else { return }
                unlocked = true
                withAnimation(.smooth(duration: 0.25)) { expanded = true }
            } catch LAError.passcodeNotSet { noPasscode = true } catch {}
        }
    }
}


struct ReaderView: View {
    let article: Article
    @AppStorage("readerSize") private var size = 1.0
    /// Body text a little larger than the system's, as a book sets it; follows Dynamic Type.
    @ScaledMetric(relativeTo: .body) private var bodySize = 19
    @ScaledMetric(relativeTo: .title2) private var headingSize = 24
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize = 32
    @AccessibilityFocusState private var onTitle: Bool
    @Environment(\.dynamicTypeSize) private var type
    var body: some View {
        let words = article.blocks.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        // ponytail: 230 words a minute, an adult's usual pace.
        let length = Text("\(max(1, words / 230)) min read")
        ScrollView {
            // Lazy: an article can run to thousands of blocks. Selection is per block either way.
            LazyVStack(alignment: .leading, spacing: 16 * size) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        SiteIcon(url: URL(string: "https://" + article.site) ?? URL(string: "https://example.com")!, size: 14).accessibilityHidden(true)
                        Text(URL.shownHost(article.site))
                        if !type.isAccessibilitySize {
                            Text("·").accessibilityHidden(true)
                            length
                        }
                    }
                    // Both don't fit side by side.
                    if type.isAccessibilitySize { length }
                }
                .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                .padding(.top, 8)
                .accessibilityElement(children: .combine)
                Text(article.title).font(.system(size: titleSize * size, weight: .bold, design: .serif))
                    .lineSpacing(2).padding(.bottom, 6)
                    .accessibilityAddTraits(.isHeader).accessibilityFocused($onTitle)
                // The page's own h1 is usually the title again; it shows once.
                let blocks = article.blocks.first.map { $0.heading && $0.text == article.title } == true ? Array(article.blocks.dropFirst()) : article.blocks
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    Text(block.text)
                        .font(block.heading ? .system(size: headingSize * size, weight: .semibold, design: .serif) : .system(size: bodySize * size, design: .serif))
                        .lineSpacing(block.heading ? 2 : 7 * size).textSelection(.enabled)
                        .padding(.top, block.heading ? 14 : 0)
                        .accessibilityAddTraits(block.heading ? .isHeader : [])
                }
            }
            .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, Look.barHeight + 40)
            .frame(maxWidth: 680, alignment: .leading).frame(maxWidth: .infinity)
            // The app itself is left to right, and Text lines up with that, not with its script.
            .environment(\.layoutDirection, article.rtl ? .rightToLeft : .leftToRight)
        }
        // Text scrolls away under an opaque strip instead of running through the clock.
        .scrollEdgeEffectStyle(.hard, for: .top)
        .background(Color(.systemBackground).ignoresSafeArea())
        // The article takes the page's place without a new screen: VoiceOver goes to its title.
        .onAppear { onTitle = true }
    }
}

struct BookmarksView: View {
    @Environment(Library.self) private var library
    @Environment(Browser.self) private var browser
    let onOpen: () -> Void
    var body: some View {
        let profile = library.publishingProfile(for: browser.spaceID) ?? Local.profile
        let groups = library.bookmarks(profile: profile)
            List {
                // By a row, not the folder name: two Mac folders may share a name. Every group has a row.
                ForEach(groups, id: \.links.first?.id) { group in
                    Section(group.folder ?? "Bookmarks") {
                        ForEach(group.links) { link in
                            Button { browser.open(link.url); onOpen() } label: {
                                HStack(spacing: 12) {
                                    SiteIcon(url: link.url, size: 20).accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(link.title).titleLines()
                                        Text(URL.shownHost(link.url.host() ?? "")).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .foregroundStyle(.primary)
                            .swipeActions { Button("Delete", role: .destructive) { library.remove(link.id) } }
                        }
                    }
                }
            }

            .overlay { if groups.isEmpty { ContentUnavailableView("No Bookmarks", systemImage: "book", description: Text("Bookmarks you save in Vane on your Mac show up here.")) } }
            .navigationTitle("Bookmarks").navigationBarTitleDisplayMode(.inline)
    }
}

/// Imports a Mac backup, asking for its password when it has one. The prompts are UIKit
/// alerts on the topmost screen, so they show over Settings, any other sheet or onboarding,
/// and nothing is left waiting when one is cancelled.
@MainActor enum MacBackupImport {
    /// `confirm`: the file arrived from outside (AirDrop, Files, another app), so say what it
    /// will do before anything is added, and through sync, to every device.
    static func start(_ url: URL, library: Library, sync: Sync, confirm: Bool = false) {
        if confirm {
            let ask = UIAlertController(title: "Import “\(url.deletingPathExtension().lastPathComponent)”?",
                message: "Its Spaces, favourites, pinned tabs and folders are added to Vane\(sync.enabled ? " and your other devices" : "").",
                preferredStyle: .alert)
            ask.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in MainActor.assumeIsolated { discardInboxCopy(url) } })
            ask.addAction(UIAlertAction(title: "Import", style: .default) { _ in
                MainActor.assumeIsolated { start(url, library: library, sync: sync) }
            })
            return present(ask)
        }
        // Off the main thread: a coordinated read waits for an iCloud Drive file to download.
        Task {
            do { run(try await Task.detached { try MacBackup.read(url) }.value, password: nil, library: library, sync: sync, file: url) }
            catch { discardInboxCopy(url); show(error.localizedDescription) }
        }
    }
    /// AirDrop hands the app a copy in Documents/Inbox, which Files shows; once imported or
    /// declined it goes, and so does one that can't be read at all. One that read but didn't
    /// import (sync not ready, an error) stays, so "try again" has a file to try. A file opened in place elsewhere is never touched.
    private static func discardInboxCopy(_ url: URL) {
        let inbox = URL.documentsDirectory.appending(path: "Inbox").resolvingSymlinksInPath().path + "/"
        guard url.resolvingSymlinksInPath().path.hasPrefix(inbox) else { return }
        try? FileManager.default.removeItem(at: url)
    }
    private static func run(_ data: Data, password: String?, library: Library, sync: Sync, file: URL? = nil) {
        Task {
            do {
                // Unlocking runs 600,000 PBKDF2 rounds; keep it off the main thread.
                let records = try await Task.detached { try MacBackup.records(data, password: password) }.value
                // With sync on, catch up first: a record the Mac changed since this backup is then
                // already here and skipped, instead of the backup's older copy competing with it.
                if sync.enabled, sync.available {
                    guard await sync.runFresh() else { return show("Nothing was imported: iCloud needs to sync first (\(sync.status)). Try again once it's up to date.") }
                }
                show(summary(library.importBackup(records, known: try await sync.knownKeys())))
                if let file { discardInboxCopy(file) }
            } catch BackupError.passwordRequired {
                ask(data, wrong: false, library: library, sync: sync, file: file)
            } catch BackupError.unlockFailed {
                ask(data, wrong: true, library: library, sync: sync, file: file)
            } catch {
                show(error.localizedDescription)
            }
        }
    }
    private static func summary(_ added: [ICloudItem]) -> String {
        func count(_ category: ICloudCategory, _ one: String, _ many: String) -> String? {
            let n = added.filter { $0.category == category && !$0.isSpaceOrder }.count
            return n == 0 ? nil : "\(n) \(n == 1 ? one : many)"
        }
        let parts = [count(.spaces, "Space", "Spaces"), count(.pinnedTabs, "pinned tab", "pinned tabs"),
                     count(.sidebarFolders, "folder", "folders"), count(.favourites, "favourite", "favourites")].compactMap { $0 }
        guard !parts.isEmpty else { return "Nothing new: this \(UIDevice.current.model) already has everything in this backup." }
        return "Added " + ListFormatter.localizedString(byJoining: parts) + ". What was already here is unchanged."
    }
    private static func ask(_ data: Data, wrong: Bool, library: Library, sync: Sync, file: URL?) {
        let alert = UIAlertController(title: "Backup Password", message: wrong ? BackupError.unlockFailed.localizedDescription
                                      : "Enter the password this backup was exported with.", preferredStyle: .alert)
        alert.addTextField { $0.isSecureTextEntry = true; $0.placeholder = "Password" }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in MainActor.assumeIsolated { if let file { discardInboxCopy(file) } } })
        alert.addAction(UIAlertAction(title: "Import", style: .default) { [weak alert] _ in
            run(data, password: alert?.textFields?.first?.text ?? "", library: library, sync: sync, file: file)
        })
        present(alert)
    }
    private static func show(_ message: String) {
        let alert = UIAlertController(title: "Import from Mac Backup", message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert)
    }
    /// A share sheet, or Wallet's, that `present` put up: SwiftUI knows nothing of it, so a link from another app closes it here.
    private(set) static weak var share: UIViewController?
    /// On the topmost screen still showing; after one that is coming or going has settled.
    static func present(_ alert: UIViewController, tries: Int = 10) {
        if !(alert is UIAlertController) { share = alert }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        // Opened from Files on a cold launch, the window may not be key (or there) yet: wait for it.
        guard var top = (scenes.compactMap(\.keyWindow).first ?? scenes.first { $0.activationState == .foregroundActive }?.windows.first)?.rootViewController else {
            if tries > 0 { Task { try? await Task.sleep(for: .milliseconds(300)); present(alert, tries: tries - 1) } }
            return
        }
        while let next = top.presentedViewController, !next.isBeingDismissed, !(next is UIDocumentPickerViewController) { top = next }
        if let transition = top.transitionCoordinator {
            transition.animate(alongsideTransition: nil) { _ in present(alert) }
        } else {
            if let popover = alert.popoverPresentationController, popover.sourceView == nil {
                popover.sourceView = top.view
                popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 80, width: 1, height: 1)
            }
            top.present(alert, animated: true)
        }
    }
}

struct SettingsView: View {
    @Environment(Sync.self) private var sync
    @Environment(Browser.self) private var browser
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false
    @State private var styleChanged = false
    @State private var appIcon = UIApplication.shared.alternateIconName
    @AppStorage("searchSuggestions") private var suggestions = false
    /// A row with its glyph on a coloured tile, as in the Settings app.
    private static func row(_ title: String, _ symbol: String, _ color: Color) -> some View {
        Label(title, systemImage: symbol).labelStyle(Glyph(color: color))
    }
    @State private var choosing = false
    var body: some View {
        @Bindable var sync = sync
        @Bindable var browser = browser
        @Bindable var library = library
        NavigationStack {
            Form {
                Section {
                    Toggle(isOn: $sync.enabled) { Self.row("Sync with iCloud", "icloud.fill", .blue) }.disabled(!sync.available)
                    Toggle(isOn: $library.syncHistory) { Self.row("Include History", "clock.fill", .indigo) }.disabled(!sync.enabled)
                    // Spoken when it's done, or stopped by a problem: the row only says so to whoever is looking at it.
                    Button { Task { await sync.syncEverything(); UIAccessibility.post(notification: .announcement, argument: sync.status) } } label: {
                        LabeledContent {
                            // Problems always show; "Up to date" becomes when.
                            Text(sync.busy ? "Syncing…" : sync.status == "Up to date" ? sync.lastSuccess.map { "Synced \($0.formatted(date: .omitted, time: .shortened))" } ?? sync.status : sync.status)
                        } label: { Self.row("Sync Now", "arrow.triangle.2.circlepath", .teal).opacity(sync.enabled ? 1 : 0.45) }
                    }
                    .disabled(!sync.enabled || sync.busy)
                } header: { Text("iCloud") } footer: {
                    Text("Spaces, favourites, pinned tabs and folders, bookmarks and open tabs sync with Vane on your Mac through your private iCloud database. Nothing is sent to Vane.")
                }
                Section {
                    Button { choosing = true } label: { Self.row("Import from Mac Backup…", "square.and.arrow.down.fill", .cyan) }
                } footer: {
                    Text("Adds the Spaces, favourites, pinned tabs and folders from a backup exported in Vane on your Mac that this \(UIDevice.current.model) doesn't have yet. Nothing already here is changed.")
                }
                Section {
                    NavigationLink {
                        Form { AppIconPicker(current: $appIcon) }.navigationTitle("App Icon").navigationBarTitleDisplayMode(.inline)
                    } label: {
                        LabeledContent {
                            Text(AppIconPicker.icons.first { $0.name == appIcon }?.title ?? "Vane")
                        } label: {
                            Label { Text("App Icon") } icon: {
                                Image("Preview-" + (appIcon ?? "AppIcon")).resizable().frame(width: 28, height: 28)
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                        }
                    }
                    Toggle(isOn: Binding(
                        get: { UserDefaults.standard.string(forKey: "interfaceStyle") == "streamlined" },
                        set: { UserDefaults.standard.set($0 ? "streamlined" : nil, forKey: "interfaceStyle"); styleChanged = true })) {
                        Self.row("Streamlined", "rectangle.compress.vertical", .orange)
                    }
                } header: { Text("Look") } footer: {
                    Text(styleChanged ? "Streamlined applies the next time Vane opens." : "Denser rows, as on the Mac. To set a Space's colours and icon, touch and hold its name above its tabs.")
                }
                Section {
                    Picker(selection: $browser.engine) { ForEach(SearchEngine.allCases) { Text($0.name).tag($0) } } label: { Self.row("Search Engine", "magnifyingglass", .green) }
                    Toggle(isOn: $suggestions) { Self.row("Search Suggestions", "text.bubble.fill", .blue) }
                } header: { Text("Search") } footer: {
                    Text("Suggestions send what you type to \(browser.engine.name) as you type. Never in Incognito, and never for addresses.")
                }
                Section("Browsing") {
                    ArchivePicker(value: $browser.archiveAfter, glyph: .brown)
                    Toggle(isOn: $browser.blocksAds) { Self.row("Block Ads and Trackers", "shield.lefthalf.filled", .mint) }
                    Button {
                        try? FileManager.default.createDirectory(at: Downloads.folder, withIntermediateDirectories: true)
                        if let url = URL(string: "shareddocuments://" + Downloads.folder.path(percentEncoded: true)) { UIApplication.shared.open(url) }
                    } label: { Self.row("Downloads", "arrow.down.circle.fill", .blue) }
                    if Look.canBeDefaultBrowser {
                        Button {
                            if let url = URL(string: UIApplication.openDefaultApplicationsSettingsURLString) { UIApplication.shared.open(url) }
                        } label: { Self.row("Default Browser", "globe", .blue) }
                    }
                }
                Section {
                    NavigationLink { HistoryView(onOpen: { dismiss() }) } label: { Self.row("History", "clock.arrow.circlepath", .purple) }
                    Button(role: .destructive) { confirmClear = true } label: { Self.row("Clear History and Website Data", "trash.fill", .red) }
                }
                Section {
                    Link(destination: URL(string: "https://github.com/notnaki/vane/blob/main/PRIVACY.md")!) { Self.row("Privacy Policy", "hand.raised.fill", .gray) }
                } footer: {
                    Text("Vane \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                        .frame(maxWidth: .infinity).padding(.top, 8)
                }
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.vaneBackup]) {
                if let url = try? $0.get() { MacBackupImport.start(url, library: library, sync: sync) }
            }
            .confirmationDialog("Clear history, archived tabs, cookies and website data on this device?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear", role: .destructive) {
                    browser.clearHistory()
                    if sync.enabled, library.syncHistory { library.clearSyncedHistory() }
                    else {
                        // Records synced while history sync was on are still on this phone. With
                        // iCloud off nothing goes to other devices now, nor when it is on again.
                        Task { if await sync.forgetHistoryHere() { library.forgetSyncedHistoryHere() } }
                    }
                }
            } message: {
                if sync.enabled, library.syncHistory { Text("Synced history is also cleared on your other devices.") }
            }
        }
    }
}

struct HistoryView: View {
    /// Closes the sheet it is in, whose first page is Settings.
    let onOpen: () -> Void
    @Environment(Browser.self) private var browser
    @Environment(Library.self) private var library
    @Environment(\.dynamicTypeSize) private var type
    @State private var query = ""
    /// Read in the body so the sections are named again at midnight, when "Today" becomes "Yesterday".
    @State private var today = Calendar.current.startOfDay(for: .now)
    var body: some View {
        let _ = today
        let visits = Browser.words(query).isEmpty ? Array(browser.allHistory.prefix(500)) : browser.suggestions(for: query, limit: 200)
        // By day, newest first, as Safari lists it.
        // Only this device's own visits can go one by one; synced ones clear from Settings.
        // With history sync on, a page deleted here would stay on the other devices: Clear History covers those.
        let own = !library.syncHistory   // and then no synced ones are listed
        let days = Dictionary(grouping: visits) { Calendar.current.startOfDay(for: $0.at) }.sorted { $0.key > $1.key }
        List {
            ForEach(days, id: \.key) { day, visits in
                Section(Calendar.current.isDateInToday(day) ? "Today" : Calendar.current.isDateInYesterday(day) ? "Yesterday"
                        : Calendar.current.isDate(day, equalTo: .now, toGranularity: .year) ? day.formatted(.dateTime.weekday(.wide).day().month(.wide))
                        : day.formatted(.dateTime.weekday(.wide).day().month(.wide).year())) {
                    ForEach(visits, id: \.self) { visit in
                        let time = Text(visit.at.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.tertiary)
                        Button { browser.open(visit.url); onOpen() } label: {
                            HStack(spacing: 12) {
                                SiteIcon(url: visit.url, size: 20).accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(visit.title.isEmpty ? visit.url.absoluteString : visit.title).titleLines()
                                    Text(URL.shownHost(visit.url.host() ?? "")).font(.caption).foregroundStyle(.secondary)
                                    if type.isAccessibilitySize { time }
                                }
                                if !type.isAccessibilitySize {
                                    Spacer()
                                    time
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                        .swipeActions { if own { Button("Delete", role: .destructive) { browser.forget(visit) } } }
                    }
                }
            }
        }
        .searchable(text: $query)
        .overlay { if browser.history.isEmpty, browser.syncedHistory().isEmpty { ContentUnavailableView("No History", systemImage: "clock") } }
        .navigationTitle("History")
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: RunLoop.main)) { _ in
            today = Calendar.current.startOfDay(for: .now)
        }
    }
}

/// Chrome's pull-down actions over the top of the page: three icons in a row; a filled circle
/// follows the finger sideways, stretching toward it like a drop, and snaps to the nearest
/// action with its name underneath. Let go to do it.
struct PullActions: View {
    let pull: Tab.Pull
    /// The page's colour; the strip continues it, with icons that read on it.
    let color: UIColor?
    @Environment(\.colorScheme) private var scheme
    private let spacing: CGFloat = 96
    /// Dark when the colour is, so the icons flip to white on it.
    static func dark(_ color: UIColor?) -> ColorScheme? {
        guard let color else { return nil }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a), a > 0.5 else { return nil }
        return 0.2126 * r + 0.7152 * g + 0.0722 * b < 0.5 ? .dark : .light
    }
    private let choices: [(Tab.PullChoice, String, String)] = [
        (.newTab, "plus", "New Tab"), (.reload, "arrow.clockwise", "Reload"), (.close, "xmark", "Close Tab"),
    ]
    var body: some View {
        let armed = pull.progress >= 1
        let snapped = CGFloat(pull.choice.rawValue) * spacing
        // The drop leans from its action toward the finger, a little, then lets go.
        let lean = max(-30, min(30, (max(-spacing, min(spacing, pull.dx)) - snapped) * 0.4))
        ZStack(alignment: .top) {
            Capsule().fill(.primary.opacity(0.26))
                .frame(width: 52 + abs(lean), height: 52 - abs(lean) * 0.12)
                .offset(x: snapped + lean / 2)
                // Shows the choice from early in the pull, faint until it's armed.
                .opacity(armed ? 1 : Double(pull.progress) * 0.45)
                .scaleEffect(armed ? 1 : 0.6 + 0.3 * pull.progress)
            HStack(spacing: 0) {
                ForEach(choices, id: \.0) { choice, symbol, title in
                    let on = pull.choice == choice
                    VStack(spacing: 6) {
                        Image(systemName: symbol)
                            .font(.system(size: 18, weight: .semibold))
                            .rotationEffect(.degrees(choice == .reload ? Double(pull.progress) * 200 : 0))
                            .frame(width: 52, height: 52)
                        Text(title).font(.caption2.weight(.medium))
                            .opacity(on && armed ? 1 : 0)
                    }
                    .frame(width: spacing)
                    .opacity(on ? 1 : 0.4)
                }
            }
        }
        // The springs move the icons only: the strip's height below follows the page exactly,
        // or a fast pull would open a gap between them for the Space to show through.
        .animation(.spring(duration: 0.3, bounce: 0.35), value: pull.choice)
        .animation(.spring(duration: 0.3, bounce: 0.35), value: armed)
        // The strip is only as deep as the pull.
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .padding(.top, 4)
        .opacity(Double(min(1, pull.progress * 1.6)))
        // Fades with the strip's height too, so as it folds away no sliver of an icon is left at its edge.
        .opacity(Double(max(0, min(1, (pull.depth - 12) / 40))))
        .offset(y: -20 * (1 - pull.progress))
        // The browser's own strip over the gap the page leaves as it's pulled down; the icons are
        // clipped to exactly the gap, so none of them peeks out once it has folded.
        .frame(maxWidth: .infinity)
        .frame(height: max(0, pull.depth), alignment: .center)
        .clipped()
        // Its colour reaches one point over the page's top edge: both edges land between pixels as
        // they move, and a reloading page's top row is see-through, so a bare seam would flash the Space.
        .padding(.bottom, 1)
        // The page's own colour, so the gap reads as more of the page rather than a black bar.
        .background(Color(color ?? .systemBackground).ignoresSafeArea(edges: .top))
        .environment(\.colorScheme, Self.dark(color) ?? scheme)
        .allowsHitTesting(false)
        // Pictures of the drag, nothing to press; the strip also stays, folded, while the page reloads. The bar and its menu do all three.
        .accessibilityHidden(true)
    }
}

/// Every Space, grouped under its profile as on the Mac, with Incognito and New Space below.
struct SpaceSwitcher: View {
    @Environment(Library.self) private var library
    @Environment(Browser.self) private var browser
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false
    @State private var name = ""
    var body: some View {
        let groups = Dictionary(grouping: library.spaces, by: \.profileID)
        let order = library.spaces.map(\.profileID).reduce(into: [UUID]()) { if !$0.contains($1) { $0.append($1) } }
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(order, id: \.self) { profile in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile == Local.profile ? "On This \(UIDevice.current.model)" : library.profileName(profile) ?? "Profile")
                                .font(.footnote.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.bottom, 4)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(groups[profile] ?? []) { space in row(space) }
                        }
                    }
                    VStack(spacing: 2) {
                        row(.incognito)
                        Row(title: "New Space", icon: AnyView(Image(systemName: "plus").fontWeight(.medium))) { name = ""; creating = true }
                    }
                }
                .padding(Look.inset)
            }
            .navigationTitle("Spaces").navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() }.fontWeight(.semibold) }
        }
        .presentationDetents([.medium, .large])
        .frostsBehind()
        .alert("New Space", isPresented: $creating) {
            TextField("Name", text: $name)
            Button("Create") {
                guard !name.allSatisfy(\.isWhitespace) else { return }
                let profile = library.space(browser.spaceID).flatMap { $0.isIncognito ? nil : $0.profileID } ?? Local.profile
                browser.switchSpace(library.addSpace(name, profile: profile)); dismiss()
            }
            Button("Cancel", role: .cancel) {}
        }
    }
    private func row(_ space: SpaceRow) -> some View {
        Row(title: space.name, selected: space.id == browser.spaceID, icon: AnyView(SpaceMark(space: space, size: 17))) {
            withAnimation(.smooth) { browser.switchSpace(space.id) }
            dismiss()
        } trailing: {
            if space.id == browser.spaceID { Image(systemName: "checkmark").font(.footnote.weight(.semibold)).accessibilityHidden(true) }
        }
    }
}

/// A pan that begins only when the drag starts out upward, leaving every other drag to the scroll view.
struct UpwardPan: UIGestureRecognizerRepresentable {
    let changed: (UIPanGestureRecognizer) -> Void
    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        return pan
    }
    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) { changed(pan) }
    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
            guard let pan = g as? UIPanGestureRecognizer else { return false }
            let v = pan.velocity(in: pan.view)
            return v.y < 0 && abs(v.y) > abs(v.x) * 1.5
        }
    }
}
