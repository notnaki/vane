import Combine
import SwiftUI

/// Shared mutations of the settled sidebar and its captured Space previews.
/// Each @Published source skips its own initial value; the protection subject
/// has no initial value and must revoke snapshots on the sending turn.
extension TabStore {
    var sidebarSnapshotChanges: AnyPublisher<Void, Never> {
        Publishers.MergeMany([sidebarChange($pins), sidebarSnapshotChangesExceptPins]).eraseToAnyPublisher()
    }

    fileprivate var sidebarSnapshotChangesExceptPins: AnyPublisher<Void, Never> {
        Publishers.MergeMany([
            sidebarChange($tabs), sidebarChange($todayShape),
            sidebarChange($splits), sidebarChange($current), sidebarChange($selection),
            sidebarChange($collapsedPinnedSpaces), sidebarChange($currentSpaceID),
            sidebarChange($spaceRevision), sidebarChange($previewSpace),
            sidebarChange($profileVisible), sidebarPreviewInvalidated.eraseToAnyPublisher()
        ]).eraseToAnyPublisher()
    }
}

private func sidebarChange<P: Publisher>(_ publisher: P) -> AnyPublisher<Void, Never> where P.Failure == Never {
    publisher.dropFirst().map { _ in () }.eraseToAnyPublisher()
}

/// Sidebar rows draw a small part of the window's state. Keeping this boundary
/// separate prevents search and page-chrome publications from rebuilding every row.
@MainActor final class SidebarObservation: @MainActor ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    /// Every change above but a folder folding or unfolding, which only the Pinned rows and
    /// the folder's own row draw. See `SidebarMembershipObserved`.
    let membership = Membership()
    final class Membership: ObservableObject { let objectWillChange = ObservableObjectPublisher() }
    private var subscription: AnyCancellable?
    private var pinsSubscription: AnyCancellable?
    private var mutationDepth = 0
    private var pendingChange = false
    private var pendingMembership = false
    private var unfoldedPins: [Pins.Entry] = []

    /// This object is a rendering bridge, not the store's model publisher. A close
    /// changes several model properties; invalidate its hosting roots once with the
    /// completed state, before returning to the caller. Sending at the first write
    /// lets another hosting root flush and retain an intermediate outline instead.
    /// The original model and snapshot/protection publishers still send immediately.
    var isMutating: Bool { mutationDepth > 0 }
    private weak var store: TabStore?

    func withCompletedChanges<T>(_ body: () throws -> T) rethrows -> T {
        mutationDepth += 1
        defer {
            mutationDepth -= 1
            if mutationDepth == 0 { store?.refreshRowOutlines() }
            if mutationDepth == 0, pendingChange {
                pendingChange = false
                objectWillChange.send()
                if pendingMembership { pendingMembership = false; membership.objectWillChange.send() }
            }
        }
        return try body()
    }

    private func changed(membership changesMembership: Bool = true) {
        if mutationDepth > 0 {
            pendingChange = true
            pendingMembership = pendingMembership || changesMembership
        } else {
            objectWillChange.send()
            if changesMembership { membership.objectWillChange.send() }
        }
    }

    /// The outline with every folder open: what is left of a `pins` change once its folding is.
    private static func unfolded(_ pins: Pins) -> [Pins.Entry] {
        pins.entries.map { entry in
            guard var folder = entry.folder, folder.collapsed else { return entry }
            folder.collapsed = false
            var open = entry
            open.row = .folder(folder)
            return open
        }
    }

    init(store: TabStore) {
        self.store = store
        unfoldedPins = Self.unfolded(store.pins)
        pinsSubscription = store.$pins.dropFirst().sink { [weak self] pins in
            guard let self else { return }
            let unfolded = Self.unfolded(pins)
            let moved = unfolded != unfoldedPins
            unfoldedPins = unfolded
            changed(membership: moved)
        }
        subscription = Publishers.MergeMany([
            store.sidebarSnapshotChangesExceptPins,
            // Live controls redraw for these changes; captured previews do not.
            sidebarChange(store.$renamingTab), sidebarChange(store.$renamingFolder),
            sidebarChange(store.$renamingSpace), sidebarChange(store.$announcing),
            sidebarChange(store.$creatingSpace)
        ]).sink { [weak self] _ in self?.changed() }
    }
}

/// Observe sidebar state while keeping the original store as the action target.
/// Explicit ownership also works in native drag and swipe preview hosting trees.
@MainActor @propertyWrapper struct SidebarObserved: DynamicProperty {
    private let target: TabStore
    @ObservedObject private var observation: SidebarObservation

    init(wrappedValue: TabStore) {
        target = wrappedValue
        _observation = ObservedObject(wrappedValue: wrappedValue.sidebarObservation)
    }

    var wrappedValue: TabStore { target }
}

/// `SidebarObserved`, deaf to folders folding: for views that draw no folded rows.
@MainActor @propertyWrapper struct SidebarMembershipObserved: DynamicProperty {
    private let target: TabStore
    @ObservedObject private var observation: SidebarObservation.Membership

    init(wrappedValue: TabStore) {
        target = wrappedValue
        _observation = ObservedObject(wrappedValue: wrappedValue.sidebarObservation.membership)
    }

    var wrappedValue: TabStore { target }
}
