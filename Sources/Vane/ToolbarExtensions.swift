import SwiftUI
import WebKit

extension EnvironmentValues {
    @Entry var toolbarPinsFit = false
    @Entry var toolbarDensity = ToolbarDensity.full
}

extension EnvironmentValues {
    @Entry var popoverScheme: ColorScheme? = nil
}

// The page tint controls toolbar ink, not the native popover floating above it.
private struct ToolbarPopoverSurface: ViewModifier {
    @Environment(\.popoverScheme) private var browser
    @Environment(\.colorScheme) private var inherited
    @ScreenPref(SidebarToolPreferences.glassKey) private var glass: Bool? = nil

    func body(content: Content) -> some View {
        let scheme = browser ?? inherited
        content
            .foregroundStyle(Color.primary)
            .background {
                // AppKit already blurs the page behind the popover and its arrow.
                // A toolbar tinted for the opposite scheme needs a stronger contrast guard.
                let wash = scheme == inherited ? (scheme == .dark ? 0 : 0.18) : 0.92
                Color(white: scheme == .dark ? 0.14 : 0.98)
                    .opacity((glass ?? Look.mac) ? wash : 1)
            }
            .environment(\.colorScheme, scheme)
    }
}

extension View {
    func toolbarPopoverSurface() -> some View { modifier(ToolbarPopoverSurface()) }
}

/// Popovers follow the browser, never the active page's tint or sidebar theme.
package enum ToolbarMenuInk {
    package static var detail: Color { Color.primary.opacity(0.78) }
}

/// Full-width action targets, with the same feedback in site and extension menus.
package struct ToolbarMenuActionStyle: ButtonStyle {
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    package init() {}

    package func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(.rect)
            .background(Color.primary.opacity(!enabled ? 0 : configuration.isPressed ? 0.16 : hovering ? 0.09 : 0),
                        in: .rect(cornerRadius: 7))
            .opacity(enabled ? 1 : 0.5)
            .onHover { hovering = $0 }
            .animation(Motion.reduced ? nil : Look.quick, value: hovering)
            .vaneMotionPolicy()
    }
}

/// The toolbar always has a front door to extensions, even with no pins.
struct ToolbarExtensions: View {
    @ObservedObject var store: TabStore
    let tab: Tab?
    @Environment(\.toolbarPinsFit) private var wide
    @ObservedObject private var changes = SiteChanges.shared
    @StateObject private var anchor = ActionAnchor()
    @State private var showing = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let host = ExtensionHost.host(for: store.profileID)
        let contexts = host.visible(private: store.isPrivate)
        let pins = wide ? host.pinned(private: store.isPrivate) : []
        HStack(spacing: 0) {
            ForEach(pins, id: \.uniqueIdentifier) { context in
                ExtensionGlyph(host: host, tab: tab, context: context, reduced: reduced || Motion.reduced,
                               target: MainToolbar.groupHeight).transition(.opacity)
            }
            Button { showing.toggle() } label: {
                Image(systemName: "puzzlepiece.extension")
                    .frame(width: 28, height: 28)
                    .background(Look.ink(showing ? 0.16 : 0), in: Circle())
                    .contentShape(Rectangle())
            }
            .actionAnchor(anchor)
            .accessibilityLabel("Extensions")
            .vaneTooltip("Extensions")
            .popover(isPresented: $showing.presented(when: store.profileVisible), arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Extensions", systemImage: "puzzlepiece.extension")
                        .font(.headline).padding(.horizontal, 8).padding(.top, 4)
                        .accessibilityAddTraits(.isHeader)
                    Divider()
                    if contexts.isEmpty {
                        Text(store.isPrivate ? "No extensions enabled in private windows." : "No enabled extensions.")
                            .foregroundStyle(ToolbarMenuInk.detail).padding(.horizontal, 8).padding(.vertical, 4)
                    } else {
                        ScrollView {
                            VStack(spacing: 2) {
                                ForEach(contexts, id: \.uniqueIdentifier) { context in
                                    row(host, context)
                                }
                            }
                        }.frame(height: min(320, CGFloat(contexts.count) * 34))
                    }
                    Divider()
                    Button("Manage Extensions…", systemImage: "gearshape") {
                        showing = false
                        ExtensionMenu.afterMenu {
                            guard store.profileVisible, store.extensions === host else { return }
                            ExtensionHooks.openManagement(host, nil, store)
                        }
                    }
                }
                .buttonStyle(ToolbarMenuActionStyle())
                .font(.body)
                .padding(10).frame(width: 352, alignment: .leading)
                .toolbarPopoverSurface()
            }
        }
        .padding(.horizontal, Look.mac ? 2 : 3)
        .animation(reduced || Motion.reduced ? nil : Look.quick, value: pins.map(\.uniqueIdentifier))
        .onChange(of: tab?.id) { showing = false }
        .onChange(of: store.profileVisible) { showing = false }
        .onChange(of: store.palette != nil) { if store.palette != nil { showing = false } }
    }

    private func row(_ host: ExtensionHost, _ context: WKWebExtensionContext) -> some View {
        let action = host.action(context, for: tab)
        let name = context.webExtension.displayName ?? "Extension"
        let pinned = host.isPinned(context)
        let title = pinned ? "Unpin " + name : "Pin " + name
        return HStack {
            Button {
                guard store.profileVisible, let tab, tab.profileID == store.profileID, tab.isPrivate == store.isPrivate,
                      host.visible(in: tab).contains(where: { $0 === context }) else { return }
                showing = false
                host.run(context, for: tab, from: anchor.view)
            } label: {
                HStack {
                    ActionIcon(host: host, context: context, tab: tab, badge: action.flatMap { ExtensionPins.badge($0.badgeText) })
                    Text(name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .help(name)
            .disabled(tab == nil || action?.isEnabled == false)
            .contextMenu { ExtensionMenu(host: host, context: context, tab: tab) { showing = false } }
            Button {
                guard store.profileVisible, store.extensions === host,
                      host.visible(private: store.isPrivate).contains(where: { $0 === context }) else { return }
                host.togglePin(context)
            } label: {
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .foregroundStyle(pinned ? Color.primary : ToolbarMenuInk.detail)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(CompactControlStyle(size: 28))
            .disabled(!pinned && !host.canPin)
            .accessibilityLabel(title)
            .help(!pinned && !host.canPin ? "Unpin another extension first" : title)
        }.frame(height: 32)
    }
}
