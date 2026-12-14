import SwiftUI

// Interface style › Mac (`Look.mac`): Vane's chrome dressed the way macOS's own apps are.
// The sidebar's buttons sit on Liquid Glass in the round and capsule groups Safari uses,
// in a roomier top row; folders take Finder's symbol in the system accent colour; and a
// frameless page meets the sidebar at a hairline. Read once at launch, like Streamlined,
// whose density it shares: the top row's height places the traffic lights.
//
// Kept in this file so the shared views only gain a modifier or a branch each.

/// The shape a glass group takes: one button is a circle, a run of them a capsule.
enum MacGlassShape {
    case circle
    case capsule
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
