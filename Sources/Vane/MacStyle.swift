import SwiftUI

// Interface style › Mac (`Look.mac`): Vane's chrome dressed the way macOS's own apps are.
// The sidebar's buttons sit on Liquid Glass in the round and capsule groups Safari uses,
// in a roomier top row; folders take Finder's symbol in the sidebar's ink; and a
// frameless page meets the sidebar at a hairline. Switches live, like Streamlined,
// whose density it shares; browser windows re-seat their traffic lights on the change.
//
// Kept in this file so the shared views only gain a modifier or a branch each.

/// The shape a glass group takes: one button is a circle, a run of them a capsule.
enum MacGlassShape {
    case circle
    case capsule
    /// Already inside a glass group: no glass of its own.
    case none
}

private struct MacGlassGroup: ViewModifier {
    let shape: MacGlassShape
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    func body(content: Content) -> some View {
        if Look.mac {
            // The glass's own press response is motion too: Reduce Motion and Battery
            // Saver keep the glass and drop the response. No padding at a capsule's ends —
            // the 32pt targets already clear its curve, and `SidebarChromeLayout` counts
            // the targets alone.
            let glass = Glass.regular.interactive(!(reduceMotion || batterySaver.isActive))
            switch shape {
            case .circle: content.glassEffect(glass, in: .circle)
            case .capsule: content.glassEffect(glass, in: .capsule)
            case .none: content
            }
        } else {
            content
        }
    }
}

extension View {
    /// Seat this button, or this row of buttons, on Liquid Glass in Mac style.
    func chromeGlass(_ shape: MacGlassShape) -> some View {
        modifier(MacGlassGroup(shape: shape))
    }
}

/// The hover fill under a chrome glyph follows the glass's round shape in Mac style,
/// rather than the flat button's rounded square.
struct ChromeGlassHoverShape: Shape {
    var round: Bool
    func path(in rect: CGRect) -> Path {
        round ? Circle().path(in: rect) : RoundedRectangle(cornerRadius: Look.cardRadius).path(in: rect)
    }
}

/// A folder row's icon in Mac style: Finder's folder, drawn to the full favicon slot like
/// the symbols in a Finder sidebar, in the sidebar's own ink — the accent colour Finder
/// uses fights the Space's colour.
package struct MacFolderIcon: View {
    package init() {}

    package var body: some View {
        Image(systemName: "folder")
            .resizable()
            .scaledToFit()
            .fontWeight(.medium)
            .foregroundStyle(Look.inkSecondary)
            .accessibilityHidden(true)
    }
}

/// The hairline between the docked sidebar and a frameless page.
struct MacSidebarSeparator: View {
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1 / max(displayScale, 1))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - Floating surfaces

extension View {
    /// Mac's Liquid Glass supplies its own rim and blur. Surfaces with a glass preference
    /// pass it explicitly and draw their non-glass material in the fallback.
    @ViewBuilder package func floatingSurface<S: Shape, Arc: View>(
        _ shape: S, macGlass: Bool = true, @ViewBuilder arc: (Self) -> Arc
    ) -> some View {
        if Look.mac && macGlass { glassEffect(.regular, in: shape) } else { arc(self) }
    }
}

/// Liquid Glass under a wash of the surface's own fill, as strong as the Transparency setting
/// leaves it. A wash rather than a glass tint: over a white page a tint alone leaves mid-grey,
/// where white ink and blue verbs disappear.
struct GlassGround<S: Shape>: View {
    let shape: S
    let fill: Color
    @ScreenPref(SidebarToolPreferences.glassTransparencyKey) var transparency = SidebarToolPreferences.defaultGlassTransparency

    var body: some View {
        // Never quite clear: SwiftUI lets clicks through a clear fill, onto the page.
        shape.fill(fill.opacity(max(1 - transparency, 0.01)))
            .background { Color.clear.glassEffect(.regular, in: shape) }
    }
}

/// The ground of a floating surface outside Mac style: flat, or Liquid Glass when the glass
/// preference is on. Only the ground branches, so switching
/// live keeps the surface's own state: a find bar's query and focus.
private struct FloatingGround<S: Shape>: ViewModifier {
    let shape: S
    let fill: Color
    let tint: Color
    @ScreenPref(SidebarToolPreferences.glassKey) var glass: Bool? = nil

    func body(content: Content) -> some View {
        content.background {
            if glass ?? false {
                // The ink on these surfaces is white in every appearance, so the glass stays dark.
                GlassGround(shape: shape, fill: fill).environment(\.colorScheme, .dark)
            } else {
                ZStack {
                    shape.fill(Look.barMaterial)
                    shape.fill(tint)
                    shape.fill(fill)
                }
            }
        }
    }
}

extension View {
    /// For `floatingSurface`'s `arc` closure. `tint` washes the flat ground only.
    package func floatingGround<S: Shape>(_ shape: S, fill: Color, tint: Color = .clear) -> some View {
        modifier(FloatingGround(shape: shape, fill: fill, tint: tint))
    }

    /// A popup card over the page: `Look.panelFill`, or glass when the glass preference is on.
    /// The ink on these follows the appearance.
    func panelGround(radius: CGFloat) -> some View { modifier(PanelGround(radius: radius)) }
}

private struct PanelGround: ViewModifier {
    let radius: CGFloat
    @ScreenPref(SidebarToolPreferences.glassKey) var glass: Bool? = nil

    func body(content: Content) -> some View {
        content.background {
            if glass ?? Look.mac {
                GlassGround(shape: .rect(cornerRadius: radius), fill: Look.panelFill)
            } else {
                RoundedRectangle(cornerRadius: radius).fill(Look.panelFill)
            }
        }
    }
}

/// Mac style's command bar and chrome menus: the system's popover material and label
/// colours, which follow Light and Dark Mode, with the accent colour for the selected row,
/// as Safari's address suggestions and AppKit's menus draw theirs.
enum MacSurface {
    static var controlInk: Color { Look.mac ? Look.inkPrimary : Look.inkSecondary }
    /// Thin enough over `Look.barMaterial` that the blur, not a flat ground, is the surface.
    static let fill = Color(nsColor: .windowBackgroundColor).opacity(0.55)
    static let hovered = Color(nsColor: .labelColor).opacity(0.06)
}

/// The command bar's ink. Arc's is white alphas on a ground that is always dark; Mac
/// style's is the system's label colours on the system material, and white on the accent.
enum BarInk {
    static var text: Color { Look.mac ? Color(nsColor: .labelColor) : Look.barText }
    static var placeholder: Color { Look.mac ? Color(nsColor: .placeholderTextColor) : Look.barPlaceholder }
    static var trailing: Color { Look.mac ? Color(nsColor: .secondaryLabelColor) : Look.barTrailing }
    static var glyph: Color { Look.mac ? Color(nsColor: .secondaryLabelColor) : Look.barGlyph }
    static var chipFill: Color { Look.mac ? Color(nsColor: .labelColor).opacity(0.07) : Look.chipFill }
    static var stroke: Color { Look.mac ? Color(nsColor: .separatorColor) : Look.barStroke }
    static var shadow: Color { Look.mac ? Color.black.opacity(0.22) : Look.barShadow }
    /// The selected row's title: white on Arc's grey or on the accent alike.
    static var selectedText: Color { Look.barSelectedText }

    /// Secondary ink on a row: on the accent it goes to white, as a selected menu item's does.
    static func trailing(selected: Bool) -> Color { selected && Look.mac ? .white.opacity(0.85) : trailing }
    static func glyph(selected: Bool) -> Color { selected && Look.mac ? .white : glyph }
}

extension View {
    /// Arc's floating surfaces are dark whatever the appearance; Mac style's follow it.
    @ViewBuilder func barColorScheme() -> some View {
        if Look.mac { self } else { environment(\.colorScheme, .dark) }
    }
}

// MARK: - Sidebar rows

/// The selected sidebar row in Mac style: a capsule of Liquid Glass, as Safari's sidebar
/// marks its current tab. Static glass: the row itself answers the pointer, so the glass
/// takes no press response, and nothing about it moves under Reduce Motion.
struct MacRowGlass: View {
    let radius: CGFloat

    var body: some View {
        Color.clear
            .glassEffect(.regular, in: .rect(cornerRadius: radius, style: .continuous))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - Space dock

/// The glass behind Mac style's footer: the Space icons gathered into one capsule of Liquid
/// Glass, centred, like the tab bars of Apple's own apps. Static glass: the icons over it
/// are the buttons, so the capsule takes no press response of its own.
struct MacDockGlass: View {
    var body: some View {
        Color.clear
            .glassEffect(.regular, in: .capsule)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The bubble behind the current Space's icon in Mac style's dock: a step lighter than the
/// glass around it, as the selected tab in a tab bar is. One view that slides from Space to
/// Space under the dots.
@MainActor final class MacSpaceBubbleView: NSView {
    static let inset: CGFloat = 3

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.16 : 0.55).cgColor
        layer?.cornerRadius = bounds.height / 2
        layer?.cornerCurve = .circular
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Address field

/// The quiet ground of the favourite tiles in Mac style: a pale wash of the sidebar with a
/// faint hairline. Not Liquid Glass — its bright rims, repeated on every tile, drew the eye
/// from the buttons and the tabs.
private struct MacQuietFill<S: InsettableShape>: View {
    let shape: S
    var selected = false
    let hovering: Bool
    @Environment(\.colorScheme) private var colorScheme

    private var wash: Double {
        let dark = colorScheme == .dark
        if selected { return dark ? 0.24 : 0.7 }
        if hovering { return dark ? 0.15 : 0.5 }
        return dark ? 0.1 : 0.35
    }

    var body: some View {
        shape
            .fill(Color.white.opacity(wash))
            .overlay {
                shape.strokeBorder(Color(nsColor: .labelColor).opacity(0.07), lineWidth: 0.5)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The sidebar's address pill in Mac style: a capsule of Liquid Glass, as Safari's field is,
/// a shade lighter under the pointer.
struct MacAddressFill: View {
    let hovering: Bool

    var body: some View {
        Capsule().fill(Color(nsColor: .labelColor).opacity(hovering ? 0.05 : 0))
            .glassEffect(.regular, in: .capsule)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - Create

/// Create (+) outside the footer, following the one store value it draws: the Space whose
/// editor hangs off it.
struct MacCreateButton: View {
    let store: TabStore
    let placement: NewSpaceButton.Placement
    @State private var editingSpace: UUID?

    var body: some View {
        NewSpaceButton(store: store, editingSpace: editingSpace, placement: placement)
            .onReceive(store.$editingSpace) { if editingSpace != $0 { editingSpace = $0 } }
    }
}

/// Mac style: Create sits beside the address when the top row has no room for it, or has
/// handed its buttons to the toolbar, and the footer is left to the Spaces.
struct MacCreateBeside: ViewModifier {
    let store: TabStore
    /// The top row is showing its buttons, so Create can stand among them.
    let headerHasRoom: Bool

    func body(content: Content) -> some View {
        if Look.mac, !store.isPrivate {
            MacCreateBesideRow(store: store, headerHasRoom: headerHasRoom, pill: content)
        } else {
            content
        }
    }
}

/// Split out so only Mac style follows the sidebar's width here. The pill keeps its identity
/// as the sidebar is dragged across the width where Create moves.
private struct MacCreateBesideRow<Pill: View>: View {
    let store: TabStore
    let headerHasRoom: Bool
    let pill: Pill
    @WindowSidebarWidth private var sidebarWidth

    var body: some View {
        HStack(spacing: Look.inset) {
            pill
            if !headerHasRoom || !SidebarChromeLayout(width: sidebarWidth).plusInHeader {
                MacCreateButton(store: store, placement: .header)
            }
        }
    }
}

// MARK: - Favourites

/// A favourite tile in Mac style: a quiet ground, and the open one a step
/// lighter, like the selected Space in the dock, rather than Arc's dark fill and
/// favicon-coloured outline.
struct MacFavoriteTile: View {
    let selected: Bool
    let hovering: Bool

    var body: some View {
        MacQuietFill(shape: RoundedRectangle(cornerRadius: Look.pillRadius, style: .continuous),
                     selected: selected, hovering: hovering)
    }
}
