import AppKit
import SwiftUI

enum SpaceFooterPreferences {
    static let showIconsKey = "showSpaceIconsInFooter"
    /// How large the footer's Space icons and dots are drawn, as a multiple of the default.
    static let iconScaleKey = "spaceFooterIconScale"
    /// Capped per slot in `SpaceStripLayout`, so narrow strips keep icons inside their targets.
    static let iconScales: ClosedRange<Double> = 0.8...1.6
}

/// Where each footer Space icon is drawn, in window coordinates, per window. The command
/// bar's click-off scrim covers the sidebar and has its own hosting view, so it reads these
/// to pass a click on an icon on to that Space.
@MainActor enum SpaceFooterTargets {
    private static var frames: [ObjectIdentifier: [UUID: CGRect]] = [:]

    static func set(_ frame: CGRect?, for space: UUID, in window: NSWindow?) {
        guard let window else { return }
        frames[ObjectIdentifier(window), default: [:]][space] = frame
    }

    static func space(at point: CGPoint, in window: NSWindow) -> UUID? {
        frames[ObjectIdentifier(window)]?.first { $0.value.contains(point) }?.key
    }
}

/// Density of the footer's Space targets, within the gap between Library and Create.
struct SpaceStripLayout: Equatable {
    let count: Int
    let itemWidth: CGFloat
    let dotSize: CGFloat
    let iconSize: CGFloat
    let showsButtonBackground: Bool
    let scrolls: Bool
    let showsAllIcons: Bool
    var buttonSize: CGFloat { min(itemWidth, Look.spaceDotHit) }

    init(count: Int, availableWidth: CGFloat, showIcons: Bool = true, iconScale: Double = 1) {
        let scale = CGFloat(min(SpaceFooterPreferences.iconScales.upperBound,
                                max(SpaceFooterPreferences.iconScales.lowerBound, iconScale)))
        let count = max(0, count)
        self.count = count
        let width = max(0, availableWidth)
        showsButtonBackground = count <= 5
        // Keep ten slots once overflow begins, rather than shrinking indefinitely.
        let visibleCount = CGFloat(max(1, min(count, 10)))
        // Mac style's dock spreads its Spaces across the full width, like a tab bar's tabs.
        itemWidth = min(Look.mac ? 44 : showsButtonBackground ? 34 : 28,
                        max(showsButtonBackground ? 16 : 13, width / visibleCount))
        let compression = CGFloat(min(5, max(0, count - 5))) / 5
        // Keep a 2pt gap inside each slot so scaled markers never spill onto a neighbour
        // when many Spaces narrow the slots. At the default scale the cap never binds.
        let fit = (min(itemWidth, Look.spaceDotHit) - 2).rounded(.down)
        dotSize = min((8 - compression * 4) * scale, fit)
        iconSize = min(((showsButtonBackground ? 12 : 10) * scale).rounded(), fit)
        // At the minimum sidebar width, preserve distinct targets even if that means
        // scrolling sooner. At the standard width, all ten Spaces fit without scrolling.
        scrolls = count > 10 || itemWidth * CGFloat(count) > width + 0.5
        // Overflow changes scrolling, never the user's chosen marker appearance.
        showsAllIcons = showIcons
    }
}

/// Measure the real footer viewport in window coordinates so both sidebar navigation
/// monitors leave its scroll gestures alone, including in the floating sidebar.
struct SpaceFooterScrollAnchor: NSViewRepresentable {
    let gesture: SpaceGesture
    let enabled: Bool

    final class Anchor: NSView {
        weak var gesture: SpaceGesture?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ view: Anchor, context: Context) {
        if view.gesture !== gesture, view.gesture?.scrollingFooter === view {
            view.gesture?.scrollingFooter = nil
        }
        view.gesture = gesture
        if enabled { gesture.scrollingFooter = view }
        else if gesture.scrollingFooter === view { gesture.scrollingFooter = nil }
    }

    static func dismantleNSView(_ view: Anchor, coordinator: ()) {
        if view.gesture?.scrollingFooter === view { view.gesture?.scrollingFooter = nil }
    }
}
