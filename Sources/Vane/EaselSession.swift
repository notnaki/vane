import AppKit
import SwiftUI
import WebKit
import UniformTypeIdentifiers

@MainActor package final class EaselSession: ObservableObject {
    package let repository: EaselStore
    @Published package var selected: UUID?
    @Published package var message: String?
    @Published package var requestedImage: UUID?
    @Published package var liveItems: Set<UUID> = []
    /// Set while the canvas has keyboard focus and an item selected: the key monitor calls it
    /// for ⌘D (`Keybindings.easelDuplicate`), so the bound menu command never sees the key.
    package var duplicate: (() -> Void)?
    /// The Easel's name is being typed.
    package var naming = false
    package var insertionPoint = CGPoint(x: 120, y: 140)
    package init(_ repository: EaselStore) { self.repository = repository; selected = repository.boards.first?.id }
    package var board: EaselBoard? { selected.flatMap(repository.board) }
    /// The board as the edits still being saved leave it, for the editor to show: what was
    /// dropped, drawn or typed must not go back for as long as the write takes.
    package var shown: EaselBoard? { unsaved ?? board }
    @Published private var unsaved: EaselBoard?
    private var unsavedEdits = 0
    @discardableResult package func perform(_ work: () throws -> Void) -> Bool {
        do { try work(); return true } catch { message = error.localizedDescription; return false }
    }
    private var pending: Task<Void, Never>?
    /// Queue user intents, then derive each edit from the last durable board. A failed
    /// operation leaves the board and its undo stacks intact and reports the error.
    @discardableResult package func performAsync(mutation: Bool = true, _ work: @escaping @MainActor () async throws -> Void) -> Bool {
        guard EaselIntentContext.admittedIntent || !AppLifecycle.shared.persistenceExitInProgress else {
            message = EaselStore.Failure.exiting.localizedDescription; return false
        }
        let previous = pending, intentID = UUID(), order = repository.reserveIntent()
        pending = Task { @MainActor [self] in
            if let previous { await previous.value }
            defer { repository.finishIntent(intentID) }
            do {
                try await EaselIntentContext.$admittedIntent.withValue(true) {
                    try await EaselIntentContext.$intentOrder.withValue(order) { try await work() }
                }
            } catch { message = error.localizedDescription }
        }
        if let pending { repository.trackIntent(pending, id: intentID, order: order, mutation: mutation) }
        return true
    }
    package func waitForEdits() async { if let pending { await pending.value } }
    @discardableResult package func edit(merging: String? = nil, failed: (@MainActor () -> Void)? = nil,
                                         _ change: @escaping @MainActor (inout EaselBoard) -> Void) -> Bool {
        if repository.background {
            guard selected != nil else { return false }
            let accepted = performAsync { [self] in
                defer {
                    unsavedEdits -= 1
                    if unsavedEdits == 0 { unsaved = nil }
                }
                do {
                    guard let selected else { throw EaselStore.Failure.missing }
                    try await repository.mutateAsync(selected, merging: merging, change)
                } catch { failed?(); throw error }
                pruneLiveItems()
            }
            if accepted {
                unsavedEdits += 1   // before the work above, which starts on a later turn
                if var next = shown { change(&next); unsaved = next }
            }
            return accepted
        }
        guard var board else { return false }
        change(&board)
        let saved = perform { try repository.save(board) }
        if saved { pruneLiveItems() }
        return saved
    }
    /// An open text box saves first, as on quit, so what comes next acts on what was typed.
    package func saveDrafts() { NotificationCenter.default.post(name: AppLifecycle.savesDrafts, object: nil) }
    /// Whether ⌘Z has an edit made here after `closed` to take back.
    package func canUndo(since closed: Date) -> Bool {
        board.map { $0.modified > closed && repository.canUndo($0.id) } ?? false
    }
    package func pruneLiveItems() {
        liveItems.formIntersection(Set((board?.items ?? []).filter { $0.kind == .image && EaselItem.webURL($0.source) != nil }.map(\.id)))
    }
}

/// Browser entry points and image/export utilities shared by Easel tabs.
@MainActor package enum EaselWindow {
    package static var canOpen: Bool { Windows.current.map { !$0.isPrivate && !$0.isLittle } ?? false }
    package static func open(in store: TabStore?, create: Bool = false) {
        guard let store, !store.isPrivate, !store.isLittle else { return }
        if create { store.openEasel(create: true) }
        else { Library.open(.easels, in: store) }
    }
    package static func canCapture(in store: TabStore?) -> Bool {
        guard let store, !store.isPrivate, store.window?.isKeyWindow == true,
              let source = store.active?.existingWeb?.url, store.active?.easelID == nil else { return false }
        return EaselItem.webURL(source.absoluteString) != nil
    }
    package static func forget(_ profileID: UUID) {
        for tab in TabStore.all.filter({ $0.profileID == profileID }).flatMap(\.everyTab) {
            tab.easelSession?.liveItems.removeAll()
        }
    }

}
