import SwiftUI
import WebKit

/// Keep page actions separate from extension pins, even when the pins change.
struct ToolbarLinkPill: View {
    let store: TabStore
    @ObservedObject var tab: Tab
    let copied: Bool
    let copyLink: () -> Void
    @StateObject private var shareAnchor = HoldMenu()
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let size = MainToolbar.groupHeight
        HStack(spacing: 0) {
            if !store.isPrivate {
                let saved = tab.kind == .favourite
                let title = saved ? "Unfavourite Tab" : "Favourite Tab"
                Button { store.toggleFavourite(tab.id) } label: {
                    Image(systemName: saved ? "star.fill" : "star")
                        .contentTransition(.symbolEffect(.replace))
                        .animation(reduced || Motion.reduced ? nil : Look.quick, value: saved)
                        .frame(width: size, height: size).contentShape(.rect)
                }
                .disabled(store.isTabLocked(tab.id))
                .vaneTooltip(title, shortcut: Keybindings.binding(for: .favouriteTab).display)
                .accessibilityLabel(title)
            }
            Button {
                guard let url = tab.currentURL else { return }
                shareAnchor.share(CleanLink.shareURL(for: url))
            } label: {
                CopyLinkGlyph(copied: copied, symbol: "square.and.arrow.up")
                    .frame(width: size, height: size).contentShape(.rect)
            }
            .overlay {
                SecondaryClickAnchor(holder: shareAnchor) { _ in copyLink() }
            }
            .disabled(tab.currentURL == nil)
            .vaneTooltip(copied ? "Link Copied" : "Share", hint: "Right-click to copy the link.")
            .accessibilityLabel("Share")
            .accessibilityAction(named: "Copy Link", copyLink)
        }
        .chromeGlass(.capsule)
    }
}

/// Page commands stay outside the address button's tap and accessibility targets.
/// The menu belongs to this pane, never to whichever window became key meanwhile.
struct ToolbarPageMenu: View {
    let store: TabStore
    @ObservedObject var tab: Tab
    let url: URL
    @ObservedObject private var reader = ReaderState.shared
    @ObservedObject private var translation = PageTranslation.shared
    @ObservedObject private var changes = SiteChanges.shared
    @State private var settings = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var muted: Bool { TabAudio.isMuted(tab) }

    func run(_ action: () -> Void) {
        guard store.profileVisible, tab.currentURL == url,
              store.tabs.contains(where: { $0 === tab }) else { return }
        if store.active !== tab {
            guard store.activeSplit?.contains(tab.id) == true else { return }
            store.focusPane(tab.id)
        }
        action()
    }

    var body: some View {
        Menu {
            audio
            Button { run { PictureInPicture.toggle(tab) } } label: {
                Label(tab.pictureInPicture ? "Exit Picture in Picture" : "Enter Picture in Picture",
                      systemImage: tab.pictureInPicture ? "pip.exit" : "pip.enter")
            }
            Divider()
            reading
            translate
            Divider()
            Button { run { WebApps.installPage(tab) } } label: {
                Label("Install This Site as an App…", systemImage: "desktopcomputer.and.arrow.down")
            }.disabled(tab.isPrivate || tab.existingWeb == nil || !["http", "https"].contains(url.scheme?.lowercased() ?? ""))
            Divider()
            zoom
            Button { run { settings = true } } label: {
                Label("Website Settings", systemImage: "gearshape")
            }
        } label: {
            Image(systemName: "rectangle.bottomthird.inset.filled")
                .frame(width: 28, height: 28)
                .overlay(alignment: .bottomTrailing) {
                    if muted || tab.audible {
                        Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true).transition(.opacity)
                    }
                }
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .animation(reduced || Motion.reduced ? nil : Look.quick, value: muted || tab.audible)
        .accessibilityLabel("Page Menu")
        .accessibilityValue(muted ? "Muted" : tab.audible ? "Playing audio" : "")
        .vaneTooltip("Page Menu", hint: "Audio, reading, translation, zoom and website settings")
        .popover(isPresented: $settings.presented(when: store.profileVisible), arrowEdge: .bottom) {
            SpaceToolsHooks.siteControls(tab).toolbarPopoverSurface()
        }
        .onChange(of: tab.id) { settings = false }
        .onChange(of: url) { settings = false }
        .onChange(of: store.palette != nil) { if store.palette != nil { settings = false } }
    }

    private var audio: some View {
        Menu {
            Button(muted ? "Unmute This Tab" : "Mute This Tab") { run { TabAudio.toggleMute(tab) } }
            Button("Mute Other Playing Tabs") {
                run {
                    for other in store.tabs where other !== tab && other.audible && other.existingWeb != nil {
                        TabAudio.setMuted(other, true)
                    }
                }
            }
            .disabled(!store.tabs.contains { $0 !== tab && $0.audible && $0.existingWeb != nil })
        } label: {
            Label(muted ? "Unmute Audio" : "Mute Audio", systemImage: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        }
    }

    private var reading: some View {
        Menu {
            Button(Reader.isOn(tab) ? "Exit Reader" : "Enter Reader") { run { Reader.toggle(tab) } }
                .disabled(!tab.readerAvailable && !Reader.isOn(tab))
            ReaderPreferencesMenu(tab: tab)
        } label: { Label("Reader Mode", systemImage: "doc.plaintext") }
    }

    private var translate: some View {
        Menu {
            Button(PageTranslation.title(for: tab)) { run { PageTranslation.toggle(tab, in: store) } }
            if !tab.isPrivate, let host = PageTranslation.site(of: tab) {
                Toggle("Offer to Translate", isOn: Binding(get: {
                    !PageTranslation.neverListed(host, in: PageTranslation.neverTranslated(profileID: tab.profileID))
                }, set: { on in
                    run { PageTranslation.setOffers(on, host: host, tab: tab); SiteChanges.shared.bump() }
                }))
            }
        } label: { Label("Translate", systemImage: "translate") }
    }

    private var zoom: some View {
        Menu {
            Button("Zoom In") { run { Zoom.zoomIn(tab) } }.disabled(Zoom.stepUp(from: tab.zoom) == tab.zoom)
            Button("Zoom Out") { run { Zoom.zoomOut(tab) } }.disabled(Zoom.stepDown(from: tab.zoom) == tab.zoom)
            Button("Actual Size") { run { Zoom.reset(tab) } }.disabled(tab.zoom == 1)
        } label: { Label("Zoom — \(Int((tab.zoom * 100).rounded()))%", systemImage: "plus.magnifyingglass") }
    }
}
