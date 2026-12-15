import Foundation
import os

/// Speeds are read at the next interaction, including by native completion clocks.
/// Keep this independent of the main actor: Look also serves headless checks.
package enum UIAnimation: String, CaseIterable, Identifiable, Sendable {
    case sidebar, tabList, tabClosing, surfaces, feedback, status

    package var id: String { rawValue }
    package var key: String { "uiAnimationSpeed." + rawValue }
    package static let speeds: [Double] = [0.25, 0.5, 0.75, 1, 1.5, 2, 3, 4]

    package var title: String {
        switch self {
        case .sidebar: "Sidebar"
        case .tabList: "Tabs and folders"
        case .tabClosing: "Closing tabs"
        case .surfaces: "Floating panels"
        case .feedback: "Hover and selection"
        case .status: "Link status"
        }
    }

    package var detail: String {
        switch self {
        case .sidebar: "Show, hide, and reveal the floating sidebar."
        case .tabList: "Move tabs, expand folders, and rearrange lists."
        case .tabClosing: "Fade out closed tabs, including bulk tab removal."
        case .surfaces: "Show and dismiss search, Peek, tooltips, and Library."
        case .feedback: "Highlight buttons, menus, and selected items."
        case .status: "Fade the hovered link’s address in and out."
        }
    }

    package static func normalized(_ speed: Double) -> Double {
        speeds.contains(speed) ? speed : 1
    }

    /// Slider positions are evenly spaced; the speed multipliers are not.
    package static func step(for speed: Double) -> Double {
        Double(speeds.firstIndex(of: normalized(speed)) ?? 0)
    }

    package static func speed(atStep step: Double) -> Double {
        guard step.isFinite else { return 1 }
        let index = min(max(step.rounded(), 0), Double(speeds.count - 1))
        return speeds[Int(index)]
    }

    func speed(in defaults: UserDefaults = .vane) -> Double {
        Self.normalized(defaults.double(forKey: key))
    }

    func duration(_ seconds: Double) -> Double { seconds / Self.cachedSpeed(self) }

    /// `speed()` for the app's own defaults, kept until any of them changes. Each read went
    /// to CFPreferences, delivering every pending change first: about 2 ms of a folder
    /// toggle, through `Look.quick` and `Look.appear` in the bodies it redraws.
    private static let cache = OSAllocatedUnfairLock<[UIAnimation: Double]?>(initialState: nil)
    private static func cachedSpeed(_ animation: UIAnimation) -> Double {
        if let speed = cache.withLock({ $0?[animation] }) { return speed }
        _ = invalidation
        let speed = animation.speed()
        cache.withLock { $0 = ($0 ?? [:]).merging([animation: speed]) { $1 } }
        return speed
    }
    private static let invalidation: Void = {
        _ = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                                   queue: nil) { note in
            // Not for `vaneState`, which a folder folding or a tab opening writes, and
            // which never holds these keys.
            guard (note.object as AnyObject?) !== UserDefaults.vaneState else { return }
            cache.withLock { $0 = nil }
        }
    }()

    package func reset(in defaults: UserDefaults = .vane) { defaults.removeObject(forKey: key) }

    package static func resetAll(in defaults: UserDefaults = .vane) {
        for animation in allCases { animation.reset(in: defaults) }
    }

    package static func search(_ query: String) -> [Self] {
        let words = query.split(whereSeparator: { $0.isWhitespace })
        return allCases.filter { animation in
            let text = animation.title + " " + animation.detail
            return words.allSatisfy { text.localizedStandardContains($0) }
        }
    }

    package static func speedLabel(_ speed: Double) -> String {
        let value = speed.formatted(.number.precision(.fractionLength(0...2))) + "×"
        return speed == 1 ? value + " (Default)" : value
    }
}
