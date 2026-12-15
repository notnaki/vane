import AppKit
import Combine
import SwiftUI
import vane

enum WelcomeStep: Int, CaseIterable {
    case welcome, tabs, theme, search, ai, bringBrowser, ready

    var label: String {
        switch self {
        case .welcome: "Welcome"
        case .tabs: "Your tabs"
        case .theme: "Your Spaces"
        case .search: "Search"
        case .ai: "AI features"
        case .bringBrowser: "Bring your browser"
        case .ready: "Ready"
        }
    }
}

/// Own only real setup choices. Preview tabs and Spaces never enter the browser's store.
@MainActor final class FirstLaunchSetup: ObservableObject {
    @Published private(set) var step = WelcomeStep.welcome
    @Published private(set) var color: String
    @Published private(set) var engine = Search.current
    let store: TabStore
    let importer: (any WelcomeImport)?
    private var importerChanges: AnyCancellable?
    private let finish: () -> Void
    var showsSetupControls: Bool { step != .welcome }

    init(store: TabStore, importHome: URL = BrowserImport.sourceHome, finish: @escaping () -> Void) {
        self.store = store
        self.finish = finish
        importer = ImportHooks.welcome(store, importHome)
        color = store.currentSpace?.colorHex ?? "#F2EAE4"
        importerChanges = importer?.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    func advance() {
        guard let next = WelcomeStep(rawValue: step.rawValue + 1) else { finish(); return }
        step = next
    }
    func back() {
        if let previous = WelcomeStep(rawValue: step.rawValue - 1) { step = previous }
    }
    func skip() { finish() }

    func applySpace(_ space: Space) {
        guard space.id == store.currentSpaceID else { return }
        store.update(space: space)
        color = space.colorHex ?? color
    }
    func chooseEngine(_ selected: SearchEngine) {
        Search.current = selected
        engine = selected
    }
}
