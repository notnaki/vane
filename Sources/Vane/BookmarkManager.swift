import AppKit
import SwiftUI

/// Search, organize and edit the active profile's bookmarks in one native window.
@MainActor package enum BookmarkManager {
    package enum KeyCommand: Equatable { case previous, next, open }

    package nonisolated static func actionProfile(window: UUID?, active: UUID) -> UUID {
        window ?? active
    }

    package static var currentActionProfile: UUID {
        actionProfile(window: Windows.current?.profileID, active: ProfileManager.activeProfileID)
    }

    package static func browserWindow(for profileID: UUID) -> TabStore? {
        if profileID == Profile.incognito.id {
            return Windows.current(in: profileID, isPrivate: true) ?? Windows.open(isPrivate: true)
        }
        return Windows.current(in: profileID)
            ?? ProfileManager.shared.profiles.first(where: { $0.id == profileID }).map {
                Windows.open(profile: $0)
            }
    }

    package nonisolated static func keyboardSelection(ids: [Int64], selected: Set<Int64>,
                                               step: Int) -> Set<Int64> {
        guard !ids.isEmpty else { return [] }
        guard let selectedID = ids.first(where: selected.contains),
              let index = ids.firstIndex(of: selectedID) else { return [step < 0 ? ids.last! : ids.first!] }
        return [ids[min(max(index + step, 0), ids.count - 1)]]
    }

    package nonisolated static func keyCommand(for key: KeyEquivalent,
                                        _ modifiers: EventModifiers) -> KeyCommand? {
        guard modifiers.isEmpty else { return nil }
        if key == .upArrow { return .previous }
        if key == .downArrow { return .next }
        if key == .return { return .open }
        return nil
    }

    /// The window lives in VaneWindows.
    package static func show(profileID requested: UUID = ProfileManager.activeProfileID) {
        WindowsHooks.showBookmarks(requested)
    }

    package static func refresh(profileID requested: UUID) {
        WindowsHooks.refreshBookmarks(requested)
    }
}
