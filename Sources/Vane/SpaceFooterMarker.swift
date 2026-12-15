import SwiftUI

/// Finger progress blends brightness and size; uncovered selections keep a quick pulse.
package struct SpaceFooterMarker: View {
    let icon: String
    let layout: SpaceStripLayout
    var hovered = false
    var emphasis: Double
    var selected = false
    var reducedMotion = false
    var sizeEmphasis: Double? = nil

    /// The memberwise initializer, spelled out so VaneWindows' welcome preview can draw one.
    package init(icon: String, layout: SpaceStripLayout, hovered: Bool = false, emphasis: Double,
                 selected: Bool = false, reducedMotion: Bool = false, sizeEmphasis: Double? = nil) {
        self.icon = icon; self.layout = layout; self.hovered = hovered; self.emphasis = emphasis
        self.selected = selected; self.reducedMotion = reducedMotion; self.sizeEmphasis = sizeEmphasis
    }

    package var body: some View {
        let lit = min(1, max(0, emphasis))
        let minimumScale = layout.showsAllIcons ? 0.8 : Look.tileAppearScale
        ZStack {
            Circle().fill(hovered && !layout.showsButtonBackground ? Look.inkSecondary : Look.dotFill)
                .frame(width: layout.dotSize, height: layout.dotSize)
                .opacity(layout.showsAllIcons ? 0 : 1 - lit)
                .scaleEffect(Look.tileAppearScale + (1 - Look.tileAppearScale) * (1 - lit))
            SpaceFooterIcon(icon: icon, size: layout.iconSize, minimumScale: minimumScale,
                            selected: selected, reducedMotion: reducedMotion, sizeEmphasis: sizeEmphasis)
                .foregroundStyle(Look.inkPrimary)
                .opacity(layout.showsAllIcons ? (hovered ? 1 : 0.6 + 0.4 * lit) : lit)
        }
        .frame(width: layout.iconSize, height: layout.iconSize)
    }
}

private struct SpaceFooterIcon: View {
    let icon: String
    let size: CGFloat
    let minimumScale: CGFloat
    let selected: Bool
    let reducedMotion: Bool
    let sizeEmphasis: Double?
    @ObservedObject private var batterySaver = BatterySaver.shared
    @State private var enlarged: Bool

    init(icon: String, size: CGFloat, minimumScale: CGFloat, selected: Bool, reducedMotion: Bool,
         sizeEmphasis: Double?) {
        self.icon = icon
        self.size = size
        self.minimumScale = minimumScale
        self.selected = selected
        self.reducedMotion = reducedMotion
        self.sizeEmphasis = sizeEmphasis
        _enlarged = State(initialValue: selected)
    }

    var body: some View {
        SpaceIcon(icon, filledCloud: true)
            .font(.system(size: size))
            .scaleEffect(scale)
            // Replacing only the glyph cancels an in-flight presentation animation
            // even when its selected endpoint is already the current state value.
            .id(reducedMotion || (sizeEmphasis == nil && batterySaver.isActive))
            .onChange(of: selected) { updateSize() }
            .onChange(of: reducedMotion) { if reducedMotion { updateSize() } }
            .onChange(of: batterySaver.isActive) { if batterySaver.isActive { updateSize() } }
    }

    private var scale: CGFloat {
        if reducedMotion { return selected ? 1 : minimumScale }
        if let sizeEmphasis {
            return minimumScale + (1 - minimumScale) * CGFloat(min(1, max(0, sizeEmphasis)))
        }
        return enlarged ? 1 : minimumScale
    }

    private func updateSize() {
        // Page selection and native progress arrive in instant handoff transactions.
        // Only this local size change gets its own 150 ms animation; finger samples
        // never retarget it or stretch its duration to match the sidebar's travel.
        let reduced = reducedMotion || Motion.reduced
        var transaction = Transaction(animation: reduced ? nil : Look.quick)
        transaction.disablesAnimations = reduced
        withTransaction(transaction) { enlarged = selected }
    }
}
