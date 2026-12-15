import AppKit
import WebKit

/// WebKit defaults, not a stylesheet override: sites can still specify their own fonts.
@MainActor package enum WebFont: CaseIterable {
    case standard, monospace

    package var title: String { self == .standard ? "Default" : "Monospace" }
    package var familyKey: String { self == .standard ? "standardFontFamily" : "fixedPitchFontFamily" }
    package var sizeKey: String { self == .standard ? "defaultFontSize" : "defaultFixedPitchFontSize" }
    package static let sizes = 6...96

    private static let defaults = WKPreferences()

    package var defaultFamily: String {
        if Self.defaults.responds(to: NSSelectorFromString("_" + familyKey)),
           let family = Self.defaults.value(forKey: familyKey) as? String { return family }
        return self == .standard ? "Times" : "Courier"
    }

    package var defaultSize: Int {
        if Self.defaults.responds(to: NSSelectorFromString("_" + sizeKey)),
           let size = Self.defaults.value(forKey: sizeKey) as? Int { return size }
        return self == .standard ? 16 : 13
    }

    // These WebKit setters are optional. Never send an unknown key to KVC.
    private static func apply(_ value: Any, key: String, to preferences: WKPreferences) {
        let setter = "_set" + key.prefix(1).uppercased() + key.dropFirst() + ":"
        guard preferences.responds(to: NSSelectorFromString(setter)) else { return }
        preferences.setValue(value, forKey: key)
    }

    static func applySaved(to preferences: WKPreferences) {
        for font in allCases {
            if let family = UserDefaults.vane.string(forKey: font.familyKey), !family.isEmpty {
                apply(family, key: font.familyKey, to: preferences)
            }
            let size = UserDefaults.vane.integer(forKey: font.sizeKey)
            if sizes.contains(size) { apply(size, key: font.sizeKey, to: preferences) }
        }
    }

    package static func updateOpenTabs(_ value: Any, key: String) {
        for store in TabStore.all {
            for tab in store.everyTab {
                if let web = tab.existingWeb { apply(value, key: key, to: web.configuration.preferences) }
            }
        }
    }
}
