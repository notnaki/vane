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
    package var insertionPoint = CGPoint(x: 120, y: 140)
    package init(_ repository: EaselStore) { self.repository = repository; selected = repository.boards.first?.id }
    package var board: EaselBoard? { selected.flatMap(repository.board) }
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
    package func create() {
        if repository.background { performAsync { [self] in selected = try await repository.createAsync().id } }
        else { perform { selected = try repository.create().id } }
    }
    @discardableResult package func edit(_ change: @escaping @MainActor (inout EaselBoard) -> Void) -> Bool {
        if repository.background {
            guard selected != nil else { return false }
            return performAsync { [self] in
                guard let selected else { throw EaselStore.Failure.missing }
                try await repository.mutateAsync(selected, change)
                pruneLiveItems()
            }
        }
        guard var board else { return false }
        change(&board)
        let saved = perform { try repository.save(board) }
        if saved { pruneLiveItems() }
        return saved
    }
    /// Editors await durability so a failed save keeps their draft on screen.
    package func editPersisted(_ change: @escaping @MainActor (inout EaselBoard) -> Void) async -> Bool {
        if !repository.background { return edit(change) }
        return await withCheckedContinuation { result in
            let accepted = performAsync { [self] in
                do {
                    guard let selected else { throw EaselStore.Failure.missing }
                    try await repository.mutateAsync(selected, change)
                    pruneLiveItems(); result.resume(returning: true)
                } catch { message = error.localizedDescription; result.resume(returning: false) }
            }
            if !accepted { result.resume(returning: false) }
        }
    }
    package func placed(_ item: EaselItem, in board: EaselBoard) -> EaselItem {
        guard ![.drawing, .text, .ellipse, .rectangle, .diamond, .arrow, .line].contains(item.kind) else { return item }
        var item = item
        let stagger = Double(board.items.count % 6) * 24
        item.x = min(max(0, insertionPoint.x + stagger), EaselStore.canvasWidth - item.width)
        item.y = min(max(0, insertionPoint.y + stagger), EaselStore.canvasHeight - item.height)
        return item
    }
    @discardableResult package func add(_ item: EaselItem) -> Bool { edit { [self] in $0.items.append(placed(item, in: $0)) } }
    package func pruneLiveItems() {
        liveItems.formIntersection(Set((board?.items ?? []).filter { $0.kind == .image && EaselItem.webURL($0.source) != nil }.map(\.id)))
    }
    package func toggleLive(_ id: UUID) {
        guard board?.items.contains(where: { $0.id == id && $0.kind == .image && EaselItem.webURL($0.source) != nil }) == true else { return }
        if liveItems.contains(id) { liveItems.remove(id) }
        else if liveItems.count < 4 { liveItems.insert(id) }
        else { message = "Pause a live view before opening another. Up to four can run at once." }
    }
    /// Annotation is an ordinary drawing operation over the saved pixels.
    /// Pausing is transient and leaves the board and its undo history untouched.
    @discardableResult package func prepareAnnotation(_ id: UUID) -> Bool {
        guard board?.items.contains(where: { $0.id == id && $0.kind == .image }) == true else { return false }
        liveItems.remove(id)
        return true
    }
    package func undo() { if let selected {
        if repository.background { performAsync { [self] in try await repository.undoAsync(selected); pruneLiveItems() } }
        else { perform { try repository.undo(selected) }; pruneLiveItems() }
    } }
    package func redo() { if let selected {
        if repository.background { performAsync { [self] in try await repository.redoAsync(selected); pruneLiveItems() } }
        else { perform { try repository.redo(selected) }; pruneLiveItems() }
    } }
    package func paste() {
        let clipboard = NSPasteboard.general
        if let image = NSImage(pasteboard: clipboard) {
            perform { add(try EaselWindow.imageItem(image)) }
        } else if let text = clipboard.string(forType: .string) {
            let url = EaselItem.webURL(text.trimmingCharacters(in: .whitespacesAndNewlines))
            add(EaselItem(kind: url == nil ? .note : .link, text: url?.host ?? String(text.prefix(100_000)), source: url?.absoluteString ?? ""))
        }
    }
}

/// Browser entry points and image/export utilities shared by Easel tabs.
@MainActor package enum EaselWindow {
    private static var capturing: Set<UUID> = []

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

    /// Save first, then reveal the board. The capture preview chooses its destination.
    @discardableResult package static func addCapture(_ image: NSImage, title: String, source: String,
                                             to boardID: UUID?, in store: TabStore) async -> Bool {
        guard !store.isPrivate, !store.isLittle, EaselItem.webURL(source) != nil else { return false }
        let repository = EaselStore.shared(profileID: store.profileID, directory: Store.directory)
        do {
            await repository.waitUntilReady()
            let item = try imageItem(image, title: title, source: source)
            var board: EaselBoard
            if let boardID {
                guard let existing = repository.board(boardID) else { throw EaselStore.Failure.missing }
                board = existing
            } else { board = try await repository.createAsync() }
            let session = store.tabs.first { $0.easelID == board.id }?.easelSession ?? EaselSession(repository)
            try await repository.mutateAsync(board.id) { latest in
                latest.items.append(session.placed(item, in: latest))
            }
            guard let tab = store.openEasel(board.id) else { return false }
            tab.easelSession?.requestedImage = item.id
            return true
        } catch {
            Toasts.show(error.localizedDescription)
            return false
        }
    }

    /// Capture the page's visible viewport, using its existing authenticated WebKit view.
    /// Freeze the URL and profile before the async snapshot; never save private content.
    package static func capture(in store: TabStore?) {
        guard canCapture(in: store), let store, let tab = store.active,
              let web = tab.existingWeb, let source = web.url,
              EaselItem.webURL(source.absoluteString) != nil,
              capturing.insert(store.windowID).inserted else { return }
        let title = tab.title
        let repository = EaselStore.shared(profileID: store.profileID, directory: Store.directory)
        let recent = store.tabs.filter { $0.easelID.flatMap(repository.board) != nil }.max { $0.lastActive < $1.lastActive }?.easelID
        let targetID = recent ?? repository.boards.first?.id
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = 1400
        web.takeSnapshot(with: configuration) { [weak store] image, error in
            Task { @MainActor in
                guard let store else { return }
                defer { capturing.remove(store.windowID) }
                // A navigation while WebKit was capturing must not label another page's pixels.
                guard web.url == source else { Toasts.show("The page changed during capture. Try again."); return }
                guard let image else { Toasts.show(error?.localizedDescription ?? "The page could not be captured."); return }
                await addCapture(image, title: title, source: source.absoluteString, to: targetID, in: store)
            }
        }
    }

    package static func imageItem(_ image: NSImage, title: String = "Image", source: String = "") throws -> EaselItem {
        guard image.size.width > 0, image.size.height > 0,
              image.size.width.isFinite, image.size.height.isFinite,
              image.size.width * image.size.height <= 32_000_000 else { throw EaselStore.Failure.tooLarge }
        // Canvas size is independent of stored resolution. Re-rasterizing through
        // lockFocus made pixels depend on the host display and silently shrank captures.
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              pixels.width <= 16_000, pixels.height <= 16_000,
              pixels.width * pixels.height <= 32_000_000,
              let png = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:]),
              png.count <= EaselStore.imageLimit else { throw EaselStore.Failure.tooLarge }
        let width = min(520, max(120, image.size.width))
        let height = min(1600, max(100, width * image.size.height / image.size.width + 44))
        return EaselItem(kind: .image, text: title, source: source, image: png, width: width, height: height)
    }
}
