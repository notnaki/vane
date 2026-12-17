import AppKit
import SwiftUI

/// Shared chrome geometry for the live browser and the guided sample.
package struct SidebarChrome<Content: View>: View {
    @ViewBuilder var content: Content
    package init(@ViewBuilder content: () -> Content) { self.content = content() }
    package var body: some View {
        VStack(spacing: Look.inset) { content }
            .padding(.horizontal, Look.inset)
            .padding(.bottom, Look.footerInset)
            .padding(.top, Look.topInset)
    }
}

package enum BrowserPageFrame {
    package static let hiddenKey = "mainWindowHidesPageFrame"
    package static let thicknessKey = "windowBorderThickness"
    package static let opacityKey = "windowBorderOpacity"
    package static let defaultOpacity = 0.35
    package static let thicknessRange = 1.0...16.0

    /// Until the user sets an opacity or picks a border colour, the gap shows only the
    /// window's wash, as it did before borders had a colour.
    package static func opacity(stored: Double?, border: String) -> Double {
        stored ?? (border.isEmpty ? 0 : defaultOpacity)
    }

    static func gap(hidden: Bool, thickness: Double) -> CGFloat {
        hidden ? 0 : min(max(thickness, thicknessRange.lowerBound), thicknessRange.upperBound)
    }

    // Native sidebar and Library transitions need the same inset as the SwiftUI card.
    static var gap: CGFloat {
        gap(hidden: UserDefaults.vane.bool(forKey: hiddenKey),
            thickness: UserDefaults.vane.object(forKey: thicknessKey) as? Double ?? Look.cardGap)
    }
}

package struct BrowserPageSurface: ViewModifier {
    var radius: CGFloat = Look.pageRadius
    var edgeToEdge = false
    package init(radius: CGFloat = Look.pageRadius, edgeToEdge: Bool = false) {
        self.radius = radius; self.edgeToEdge = edgeToEdge
    }
    package func body(content: Content) -> some View {
        content
            .clipShape(.rect(cornerRadius: radius))
            .background {
                RoundedRectangle(cornerRadius: radius)
                    .stroke(Look.pageShadow, lineWidth: 1)
                    .blur(radius: Look.pageShadowRadius)
                    .offset(y: 1)
                    .opacity(edgeToEdge ? 0 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(Look.pageRim, lineWidth: 1)
                    .opacity(edgeToEdge ? 0 : 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

package struct BrowserPaneSurface: ViewModifier {
    @Environment(\.spaceChromeTheme) private var theme
    var active: Bool
    var enabled = true
    package init(active: Bool, enabled: Bool = true) { self.active = active; self.enabled = enabled }
    package func body(content: Content) -> some View {
        content
            .clipShape(.rect(cornerRadius: enabled ? Look.paneRadius : 0))
            .overlay {
                RoundedRectangle(cornerRadius: Look.paneRadius)
                    .strokeBorder(active && enabled ? theme.paneFrame : .clear, lineWidth: Look.paneFrameWidth)
                    .allowsHitTesting(false)
            }
    }
}
