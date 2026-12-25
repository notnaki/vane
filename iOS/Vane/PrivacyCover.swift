import UIKit

/// The app switcher's picture of an Incognito page or a locked folder would outlive it, as Safari
/// knows. While a scene isn't active and shows one, a plain window lies over everything in it:
/// the page, and also the sheets, alerts, share sheets and previews a view of the page can't cover.
@MainActor final class PrivacyCover: NSObject {
    /// Never the key window, so the keyboard and the focused field stay as they were.
    private final class Window: UIWindow { override var canBecomeKey: Bool { false } }
    /// Locked folders open on screen, by the view showing each.
    static var openFolders: Set<UUID> = []
    private var covers: [String: Window] = [:]
    private let hides: () -> Bool

    init(hides: @escaping () -> Bool) {
        self.hides = hides
        super.init()
        // UIKit's notes come while the scene is still on screen, before its picture is taken. The second
        // look, in the background, is for what was opened after the scene stopped being active.
        for name in [UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(cover(_:)), name: name, object: nil)
        }
        for name in [UIScene.didActivateNotification, UIScene.didDisconnectNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(uncover(_:)), name: name, object: nil)
        }
    }

    /// Whether what's on screen stays out of the app switcher: Incognito, an open locked folder, or
    /// a Space with a tab from one, whose picture is on the Spaces home and in the bar's tab stack.
    static func hides(_ browser: Browser, _ library: Library) -> Bool {
        if browser.selected?.isPrivate == true || browser.spaceID == SpaceRow.incognito.id || !openFolders.isEmpty { return true }
        let locked = library.lockedHomes
        return !locked.isEmpty && browser.spaceTabs.contains { ($0.home ?? $0.folder).map(locked.contains) == true }
    }

    @objc private func cover(_ note: Notification) {
        guard let scene = note.object as? UIWindowScene, hides() else { return }
        let id = scene.session.persistentIdentifier
        guard covers[id] == nil else { return }
        let window = Window(windowScene: scene)
        window.windowLevel = .alert + 1
        window.overrideUserInterfaceStyle = scene.keyWindow?.overrideUserInterfaceStyle ?? .unspecified
        let plain = UIViewController()
        plain.view.backgroundColor = .systemBackground
        window.rootViewController = plain
        window.isHidden = false
        covers[id] = window
    }
    @objc private func uncover(_ note: Notification) {
        guard let scene = note.object as? UIWindowScene, let window = covers.removeValue(forKey: scene.session.persistentIdentifier) else { return }
        window.isHidden = true
        window.windowScene = nil
    }
}
