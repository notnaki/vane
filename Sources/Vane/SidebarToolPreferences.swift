import SwiftUI

package enum SidebarToolPreferences {
    package static let countKey = "sidebarSpaceTabCount"
    package static let sleepingKey = "sleepingTabIndicators"
    package static let arrowsKey = "commandBarActionIconsOnly"
    package static let glassKey = "glassMenusAndCommandBar"

    @MainActor static var sleeping: Bool {
        ScreenPrefs.shared.value(for: sleepingKey, in: .vane) as? Bool ?? false
    }
}
