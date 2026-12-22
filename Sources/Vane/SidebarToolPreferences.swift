import SwiftUI

package enum SidebarToolPreferences {
    package static let countKey = "sidebarSpaceTabCount"
    package static let sleepingKey = "sleepingTabIndicators"
    package static let arrowsKey = "commandBarActionIconsOnly"
    package static let glassKey = "glassMenusAndCommandBar"
    /// How much shows through those glass surfaces, 0...1. At 1 only the glass itself is left.
    package static let glassTransparencyKey = "glassSurfaceTransparency"
    /// The most that keeps Vane's blue verbs readable over a white page.
    package static let defaultGlassTransparency = 0.35

    @MainActor static var sleeping: Bool {
        ScreenPrefs.shared.value(for: sleepingKey, in: .vane) as? Bool ?? false
    }
}
