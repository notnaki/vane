import SwiftUI

/// Appearance › Mac style: Vane's chrome dressed the way macOS's own apps are. The sidebar's
/// buttons sit on Liquid Glass in the round and capsule groups Safari uses, folders take
/// Finder's symbol in the system accent colour, and the sidebar is spaced like a source
/// list. One app-wide setting; off keeps Vane's original look.
///
/// Kept in this file so the shared views only gain a modifier or a branch each.
enum MacStyle {
    static let key = "macStyle"
}

/// The shape a glass group takes: one button is a circle, a run of them a capsule.
enum MacGlassShape {
    case circle
    case capsule
}

private struct MacGlassGroup: ViewModifier {
    @AppStorage(MacStyle.key, store: .vane) private var macStyle = false
    let shape: MacGlassShape

    func body(content: Content) -> some View {
        if macStyle {
            GlassEffectContainer {
                switch shape {
                case .circle:
                    content.glassEffect(.regular.interactive(), in: .circle)
                case .capsule:
                    content
                        .padding(.horizontal, MacStyleMetrics.capsulePadding)
                        .glassEffect(.regular.interactive(), in: .capsule)
                }
            }
        } else {
            content
        }
    }
}

enum MacStyleMetrics {
    /// Breathing room at a capsule's round ends, so the first and last glyphs are not
    /// pressed against the curve.
    static let capsulePadding: CGFloat = 2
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

/// A folder row's icon in Mac style: Finder's folder, outlined in the system accent
/// colour and drawn to the full favicon slot, like the symbols in a Finder sidebar.
struct MacFolderIcon: View {
    var body: some View {
        Image(systemName: "folder")
            .resizable()
            .scaledToFit()
            .fontWeight(.medium)
            .foregroundStyle(Color.accentColor)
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
