// Easel actions that run on a click or a capture: board edits from the editor, the
// clipboard, and saving a page capture to a board. Reached from vane through `EaselHooks`.
import AppKit
import WebKit
import vane

extension EaselSession {
    package func create() {
        if repository.background { performAsync { [self] in selected = try await repository.createAsync().id } }
        else { perform { selected = try repository.create().id } }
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
        saveDrafts()
        if repository.background { performAsync { [self] in try await repository.undoAsync(selected); pruneLiveItems() } }
        else { perform { try repository.undo(selected) }; pruneLiveItems() }
    } }
    package func redo() { if let selected {
        saveDrafts()
        if repository.background { performAsync { [self] in try await repository.redoAsync(selected); pruneLiveItems() } }
        else { perform { try repository.redo(selected) }; pruneLiveItems() }
    } }
    package func addPicture(_ file: URL) {
        perform {
            guard let image = NSImage(contentsOf: file) else { throw EaselStore.Failure.invalid }
            add(try EaselWindow.imageItem(image, title: file.lastPathComponent))
        }
    }
    package func paste(from clipboard: NSPasteboard = .general) {
        // Finder copies a file with its icon, which NSImage would take for the picture. A file
        // that is no picture goes in as its name.
        let files = clipboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true, .urlReadingContentsConformToTypes: NSImage.imageTypes]) as? [URL] ?? []
        if !files.isEmpty {
            for file in files { addPicture(file) }
        } else if clipboard.types?.contains(.fileURL) != true, let image = NSImage(pasteboard: clipboard) {
            perform { add(try EaselWindow.imageItem(image)) }
        } else if let text = clipboard.string(forType: .string) {
            let url = EaselItem.webURL(text.trimmingCharacters(in: .whitespacesAndNewlines))
            add(EaselItem(kind: url == nil ? .note : .link, text: url?.host ?? String(text.prefix(100_000)), source: url?.absoluteString ?? ""))
        }
    }
}

extension EaselWindow {
    private static var capturing: Set<UUID> = []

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
            Toasts.show("Couldn’t add to Easel", kind: .error, detail: error.localizedDescription)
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
        let configuration = WKSnapshotConfiguration()
        configuration.snapshotWidth = 1400
        web.takeSnapshot(with: configuration) { [weak store] image, error in
            Task { @MainActor in
                guard let store else { return }
                defer { capturing.remove(store.windowID) }
                // A navigation while WebKit was capturing must not label another page's pixels.
                guard web.url == source else { Toasts.show("Page changed during capture", kind: .error, detail: "Try again."); return }
                guard let image else { Toasts.show("Couldn’t capture the page", kind: .error, detail: error?.localizedDescription); return }
                // The first use since launch: the boards may still be loading.
                await repository.waitUntilReady()
                let recent = store.tabs.filter { $0.easelID.flatMap(repository.board) != nil }.max { $0.lastActive < $1.lastActive }?.easelID
                let targetID = recent ?? repository.boards.first?.id
                await addCapture(image, title: title, source: source.absoluteString, to: targetID, in: store)
            }
        }
    }

    package static func imageItem(_ image: NSImage, title: String = "Image", source: String = "") throws -> EaselItem {
        guard image.size.width > 0, image.size.height > 0,
              image.size.width.isFinite, image.size.height.isFinite,
              image.size.width * image.size.height <= 64_000_000 else { throw EaselStore.Failure.tooLarge }
        // Canvas size is independent of stored resolution. Re-rasterizing through
        // lockFocus made pixels depend on the host display and silently shrank captures.
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let data = encoded(pixels) else { throw EaselStore.Failure.tooLarge }
        let width = min(520, max(120, image.size.width))
        let height = min(1600, max(100, width * image.size.height / image.size.width + 44))
        return EaselItem(kind: .image, text: title, source: source, image: data, width: width, height: height)
    }

    /// PNG keeps every pixel. A photo too large for that is kept as a JPEG, and one over the
    /// store's own limits (a whole long page, a 48-megapixel photo) smaller, rather than refused.
    static func encoded(_ pixels: CGImage) -> Data? {
        let width = Double(pixels.width), height = Double(pixels.height)
        var scale = min(1, 16_000 / max(width, height), (32_000_000 / (width * height)).squareRoot())
        if let kept = scale == 1 ? pixels : flattened(pixels, by: scale),
           let png = NSBitmapImageRep(cgImage: kept).representation(using: .png, properties: [:]),
           png.count <= EaselStore.imageLimit { return png }
        while scale > 0.05, let flat = flattened(pixels, by: scale) {
            if let jpeg = NSBitmapImageRep(cgImage: flat).representation(using: .jpeg, properties: [.compressionFactor: 0.8]),
               jpeg.count <= EaselStore.imageLimit { return jpeg }
            scale *= 0.7
        }
        return nil
    }

    /// On white, as the card shows it: a JPEG has no transparency.
    private static func flattened(_ pixels: CGImage, by scale: Double) -> CGImage? {
        let bounds = CGRect(x: 0, y: 0, width: max(1, (Double(pixels.width) * scale).rounded(.down)),
                            height: max(1, (Double(pixels.height) * scale).rounded(.down)))
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let context = CGContext(data: nil, width: Int(bounds.width), height: Int(bounds.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(bounds)
        context.draw(pixels, in: bounds)
        return context.makeImage()
    }
}
