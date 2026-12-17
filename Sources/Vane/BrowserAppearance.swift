import AppKit
import SwiftUI

package enum BrowserAppearance: String, CaseIterable {
    case system, light, dark
    package static let key = "browserAppearance"

    @MainActor package static func restore() {
        let saved = UserDefaults.vane.string(forKey: key) ?? ""
        (Self(rawValue: saved) ?? .system).apply()
    }

    @MainActor package func apply() {
        // Windows with an explicit Space appearance (including private windows)
        // keep their own override; all other windows inherit the app appearance.
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}
