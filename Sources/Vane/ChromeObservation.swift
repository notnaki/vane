import Combine
import SwiftUI

/// Everything the window publishes except which tab is selected or ticked. Most of the
/// window's chrome draws neither, and switching tabs is the most frequent publication of
/// all: a view that observes this instead of the store sits out every tab switch.
@MainActor final class ChromeObservation: @MainActor ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private var subscription: AnyCancellable?

    init(store: TabStore) {
        subscription = store.objectWillChange.sink { [weak self, weak store] in
            guard let self, let store, store.selectionPublications == 0 else { return }
            self.objectWillChange.send()
        }
    }
}

/// Observe the window's chrome state while keeping the original store as the action
/// target. Only for a view that reads nothing derived from `current` or `selection` —
/// `active`, `activeSplit`, `onScreenTabs` and the locked-page state included; hand those
/// to a small view of their own that observes the store itself.
@MainActor @propertyWrapper struct ChromeObserved: DynamicProperty {
    private let target: TabStore
    @ObservedObject private var observation: ChromeObservation

    init(wrappedValue: TabStore) {
        target = wrappedValue
        _observation = ObservedObject(wrappedValue: wrappedValue.chromeObservation)
    }

    var wrappedValue: TabStore { target }
    /// Bindings into the store, as `@EnvironmentObject` and `@ObservedObject` offer them.
    var projectedValue: ObservedObject<TabStore>.Wrapper { ObservedObject(wrappedValue: target).projectedValue }
}

/// A few published values of a store, for a view that draws only those: `ChromeObserved`
/// re-runs on every publication, and two of its users sit at the top of the window.
/// `BrowserWindowContent` and `Sidebar` re-ran, with everything under them, for each tab
/// opened, folder toggled or Space switched: about 5 ms of each one's first frame.
@MainActor final class StoreSlice: @MainActor ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    private var subscription: AnyCancellable?

    init(_ changes: [AnyPublisher<Void, Never>]) {
        subscription = Publishers.MergeMany(changes).sink { [weak self] _ in self?.objectWillChange.send() }
    }

    static func change<P: Publisher>(_ publisher: P) -> AnyPublisher<Void, Never> where P.Failure == Never {
        publisher.dropFirst().map { _ in () }.eraseToAnyPublisher()
    }

    /// Only a write that changes the value. A Space switch writes `splits` twice even when
    /// both Spaces have none, and each write redrew every row of every kept Space.
    static func distinct<P: Publisher>(_ publisher: P) -> AnyPublisher<Void, Never>
    where P.Failure == Never, P.Output: Equatable {
        publisher.removeDuplicates().dropFirst().map { _ in () }.eraseToAnyPublisher()
    }
}

extension TabStore {
    /// What `BrowserWindowContent` draws from the store; the rest it reads per property
    /// (`WindowChrome`, `SidebarSlideState`) or never changes.
    static func windowContentSlice(_ store: TabStore) -> StoreSlice {
        StoreSlice([
            StoreSlice.change(store.$profileVisible), StoreSlice.change(store.$barHeld),
            StoreSlice.change(store.$sidebarPresentationRevision), StoreSlice.change(store.$liveFolderSheet),
            StoreSlice.change(store.$tidyPreview), StoreSlice.change(store.$workspaceSheet),
            StoreSlice.change(store.$organizationSheet)
        ])
    }

    /// What a sidebar row draws from the store beyond its own tab and `SidebarRowMarks`.
    static func sidebarRowSlice(_ store: TabStore) -> StoreSlice {
        StoreSlice([StoreSlice.distinct(store.$renamingTab), StoreSlice.distinct(store.$splits)])
    }

    /// What `PillBody` draws from the store: the selected tab, its split, the profile's
    /// name and the copied-link tick.
    static func pillSlice(_ store: TabStore) -> StoreSlice {
        StoreSlice([
            StoreSlice.change(store.$profileVisible), StoreSlice.change(store.$current),
            StoreSlice.change(store.$splits), StoreSlice.change(store.feedback.$copiedURL),
            StoreSlice.change(ProfileManager.shared.$profiles)
        ])
    }

    /// What `Sidebar` draws from the store. Its pointer comes from `window`, which nudges
    /// this when it is set.
    /// The page card: the tab or split it shows and what floats over it. Lock state reaches
    /// it through the sidebar's membership, which `sidebarPreviewInvalidated` feeds.
    static func webCardSlice(_ store: TabStore) -> StoreSlice {
        StoreSlice([
            store.sidebarObservation.membership.objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            StoreSlice.change(store.$findOpen), StoreSlice.change(store.$splitFullNotice),
            StoreSlice.change(store.$folderUnlockRequest)
        ])
    }

    /// The window's ground: the Space it shows and that Space's look.
    static func groundSlice(_ store: TabStore) -> StoreSlice {
        StoreSlice([
            StoreSlice.change(store.$currentSpaceID), StoreSlice.change(store.$spaceRevision),
            StoreSlice.change(store.$previewSpace), StoreSlice.change(store.$littleDestinationSpace),
            StoreSlice.change(ProfileManager.shared.$spacesRevision)
        ])
    }

    static func sidebarChromeSlice(_ store: TabStore) -> StoreSlice {
        StoreSlice([
            StoreSlice.change(store.$profileVisible), StoreSlice.change(store.$creatingSpace),
            StoreSlice.change(store.$currentSpaceID)
        ])
    }
}

/// Which `StoreSlice` a `SliceObserved` view watches. A type, not an attribute argument,
/// so the views keep their memberwise `init(store:)`.
@MainActor protocol StoreSliceKey { static var slice: KeyPath<TabStore, StoreSlice> { get } }
enum WindowContentSlice: StoreSliceKey { static var slice: KeyPath<TabStore, StoreSlice> { \.windowContentSlice } }
enum SidebarRowSlice: StoreSliceKey { static var slice: KeyPath<TabStore, StoreSlice> { \.sidebarRowSlice } }
enum PillSlice: StoreSliceKey { static var slice: KeyPath<TabStore, StoreSlice> { \.pillSlice } }
enum WebCardSlice: StoreSliceKey { static var slice: KeyPath<TabStore, StoreSlice> { \.webCardSlice } }
enum GroundSlice: StoreSliceKey { static var slice: KeyPath<TabStore, StoreSlice> { \.groundSlice } }
enum SidebarChromeSlice: StoreSliceKey { static var slice: KeyPath<TabStore, StoreSlice> { \.sidebarChromeSlice } }

/// `ChromeObserved` narrowed to one `StoreSlice` of the store.
@MainActor @propertyWrapper struct SliceObserved<Key: StoreSliceKey>: DynamicProperty {
    private let target: TabStore
    @ObservedObject private var observation: StoreSlice

    package init(wrappedValue: TabStore) {
        target = wrappedValue
        _observation = ObservedObject(wrappedValue: wrappedValue[keyPath: Key.slice])
    }

    var wrappedValue: TabStore { target }
    var projectedValue: ObservedObject<TabStore>.Wrapper { ObservedObject(wrappedValue: target).projectedValue }
}

/// Where one row sits in the outline, for its spoken value; see `TabStore.rowOutline(for:)`.
/// Written only when it changes, and only while its tab is in the Space on screen: every row
/// used to hear every tab opened or closed, another Space's kept rows included.
@MainActor final class SidebarRowOutline: ObservableObject {
    struct Place: Equatable {
        var position: Int?
        var count = 0
        var folder: Folder?
    }
    @Published private(set) var place: Place
    init(_ place: Place) { self.place = place }
    func set(_ place: Place) { if self.place != place { self.place = place } }
}

/// One row's selection state; see `TabStore.rowMarks(for:)`. Written only when it changes:
/// an unchanged `@Published` write still redraws the row.
@MainActor final class SidebarRowMarks: ObservableObject {
    @Published private(set) var selected = false
    @Published private(set) var ticked = false
    /// How many rows are ticked, for a ticked row only.
    @Published private(set) var tickCount = 0

    func set(selected: Bool, ticked: Bool, tickCount: Int) {
        if self.selected != selected { self.selected = selected }
        if self.ticked != ticked { self.ticked = ticked }
        if self.tickCount != tickCount { self.tickCount = tickCount }
    }
}
