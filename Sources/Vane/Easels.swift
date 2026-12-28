import Foundation
import Combine
import ImageIO
import VaneCore

package struct EaselPoint: Codable, Equatable, Sendable {
    package var x: Double; package var y: Double
    package init(x: Double, y: Double) { self.x = x; self.y = y }
}

package struct EaselItem: Identifiable, Codable, Equatable, Sendable {
    package enum Kind: String, Codable, Sendable { case note, link, image, drawing, text, ellipse, rectangle, diamond, arrow, line }
    package var id = UUID()
    package var kind: Kind
    package var text = ""
    package var source = ""
    package var image: Data?
    package var points: [EaselPoint] = []
    package var color = "yellow"
    package var strokeWidth: Double?
    package var fillColor: String?
    package var fontSize: Double?
    package var style: EaselObjectStyle?
    package var x: Double = 160
    package var y: Double = 160
    package var width: Double = 280
    package var height: Double = 200
    package init(id: UUID = UUID(), kind: Kind, text: String = "", source: String = "", image: Data? = nil,
                 points: [EaselPoint] = [], color: String = "yellow", strokeWidth: Double? = nil,
                 fillColor: String? = nil, fontSize: Double? = nil, style: EaselObjectStyle? = nil,
                 x: Double = 160, y: Double = 160, width: Double = 280, height: Double = 200) {
        self.id = id; self.kind = kind; self.text = text; self.source = source; self.image = image
        self.points = points; self.color = color; self.strokeWidth = strokeWidth; self.fillColor = fillColor
        self.fontSize = fontSize; self.style = style; self.x = x; self.y = y; self.width = width; self.height = height
    }

    package var textSize: Double { fontSize ?? (kind == .note ? 18 : kind == .text ? 28 : 20) }

    package static func validColor(_ value: String) -> Bool {
        ["yellow", "pink", "blue", "green", "ink", "orange", "red", "cyan", "purple", "white", "gray"].contains(value)
            || (value.count == 7 && value.first == "#" && UInt32(value.dropFirst(), radix: 16) != nil)
    }
    package static func webURL(_ value: String) -> URL? {
        guard let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false else { return nil }
        return url
    }
}

package struct EaselBoard: Identifiable, Codable, Equatable, Sendable {
    package var version = 1
    package var id = UUID()
    package var title = "Untitled Easel"
    package var modified = Date.now
    package var items: [EaselItem] = []
    package init(version: Int = 1, id: UUID = UUID(), title: String = "Untitled Easel", modified: Date = .now,
                 items: [EaselItem] = []) {
        self.version = version; self.id = id; self.title = title; self.modified = modified; self.items = items
    }
}

/// A repository-owned executor caches encoded boards. An edit validates/encodes only
/// its changed board; combining already encoded fragments and the atomic write stay here.
private actor EaselArchiveWriter {
    private var encoded: [UUID: Data] = [:]
    private var revisions: [UUID: EaselBoard] = [:]
    func load(_ url: URL, inspection: @Sendable (String) throws -> Void) throws -> [EaselBoard] {
        try inspection("load")
        let boards = try EaselStore.read(url)
        var prepared: [UUID: Data] = [:]
        for board in boards { prepared[board.id] = try JSONEncoder().encode(board) }
        encoded = prepared
        revisions = Dictionary(uniqueKeysWithValues: boards.map { ($0.id, $0) })
        return boards
    }
    package func save(_ boards: [EaselBoard], changed: [EaselBoard], directory: URL, url: URL,
              inspection: @Sendable (String) throws -> Void, admission: ICloudAdmission? = nil) throws {
        try inspection("save")
        try admission?.check()
        guard boards.count <= 200 else { throw EaselStore.Failure.tooLarge }
        var prepared = encoded
        var versions = revisions
        for board in changed {
            try inspection("validate:" + board.id.uuidString)
            try EaselStore.validate(board)
            try inspection("encode:" + board.id.uuidString)
            prepared[board.id] = try JSONEncoder().encode(board); versions[board.id] = board
        }
        var data = Data("{\"version\":1,\"boards\":[".utf8)
        for (index, board) in boards.enumerated() {
            // Imported boards and undo snapshots are already validated, but may not
            // have an encoded entry matching this revision.
            let bytes: Data
            if versions[board.id] == board, let cached = prepared[board.id] { bytes = cached }
            else {
                try inspection("encode:" + board.id.uuidString)
                bytes = try JSONEncoder().encode(board); prepared[board.id] = bytes; versions[board.id] = board
            }
            guard bytes.count <= EaselStore.fileLimit - data.count - 2 else { throw EaselStore.Failure.tooLarge }
            if index > 0 { data.append(0x2c) }
            data.append(bytes)
        }
        data.append(contentsOf: [0x5d, 0x7d])
        guard data.count <= EaselStore.fileLimit else { throw EaselStore.Failure.tooLarge }
        try admission?.check()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try admission?.check()
        try data.write(to: url, options: .atomic)
        let retained = Set(boards.map(\.id))
        encoded = prepared.filter { retained.contains($0.key) }
        revisions = versions.filter { retained.contains($0.key) }
    }
}

/// Keep macro-generated TaskLocal backing storage outside the MainActor repository.
/// Older supported Swift compilers do not propagate a property's nonisolated modifier
/// to the projected storage generated inside a global-actor-isolated type.
nonisolated enum EaselIntentContext {
    @TaskLocal static var admittedIntent = false
    @TaskLocal static var intentOrder: Int?
}

/// One repository per profile. Writes are atomic and published only after they succeed.
/// Images are embedded in the document so export/import never relies on an outside path.
@MainActor package final class EaselStore: ObservableObject {
    private static var retiredTasks: [URL: Task<Void, Never>] = [:]
    private static var stores: [URL: EaselStore] = [:]
    package static func shared(profileID: UUID, directory: URL, background: Bool = true,
                       inspection: @escaping @Sendable (String) throws -> Void = { _ in }) -> EaselStore {
        let key = file(profileID: profileID, directory: directory).standardizedFileURL
        if let store = stores[key] { return store }
        let store = EaselStore(profileID: profileID, directory: directory, background: background,
                               inspection: inspection, predecessor: retiredTasks[key])
        stores[key] = store
        return store
    }
    package static func forget(_ profileID: UUID, directory: URL) {
        let key = file(profileID: profileID, directory: directory).standardizedFileURL
        let store = stores.removeValue(forKey: key)
        store?.invalidated = true
        store?.boards = []
        store?.past.removeAll(); store?.future.removeAll()
        // A subsequent repository for this URL waits for this retirement too; deleting
        // an older generation must never remove a replacement store's archive.
        let pending = store?.tail, previous = retiredTasks[key]
        if pending == nil && previous == nil {
            // Eager offline stores have no background lane to retire.
            try? FileManager.default.removeItem(at: key)
            return
        }
        retiredTasks[key] = Task.detached(priority: .utility) {
            if let previous { await previous.value }
            if let pending { await pending.value }
            try? FileManager.default.removeItem(at: key)
        }
    }
    package static func waitForRetirement(profileID: UUID, directory: URL) async {
        let key = file(profileID: profileID, directory: directory).standardizedFileURL
        if let pending = retiredTasks[key] { await pending.value }
    }

    package enum Failure: LocalizedError {
        case damaged, invalid, tooLarge, full, missing, loading, exiting
        package var errorDescription: String? {
            switch self {
            case .damaged: "The saved Easels could not be read. The original file has been kept. Restore it from a backup, then choose Retry."
            case .invalid: "This Easel contains unsupported or invalid content."
            case .tooLarge: "This Easel is too large. Use fewer or smaller images."
            case .full: "This Easel is full: it holds \(EaselStore.itemLimit) items, and each pen stroke is one. Delete some, or carry on in a new Easel."
            case .missing: "This Easel no longer exists."
            case .loading: "Easels are still loading. Try again."
            case .exiting: "Vane is finishing a restore or quit. Try again when it finishes."
            }
        }
    }
    package struct Archive: Codable, Sendable { package var version = 1; package var boards: [EaselBoard] }
    package nonisolated static let itemLimit = 256
    package nonisolated static let canvasWidth = 6000.0
    package nonisolated static let canvasHeight = 4000.0
    package nonisolated static let imageLimit = 8 * 1024 * 1024
    package nonisolated static let fileLimit = 64 * 1024 * 1024
    package let profileID: UUID
    let directory: URL
    @Published package private(set) var boards: [EaselBoard] = []
    @Published package private(set) var error: String?
    @Published package private(set) var loading = false
    @Published package private(set) var pendingWrites = 0
    package let background: Bool
    private var tail: Task<Void, Never>?
    private var pauseWaiters: [CheckedContinuation<Void, Never>] = []
    private var paused = false
    private let writer = EaselArchiveWriter()
    private let inspection: @Sendable (String) throws -> Void
    private var hasMutationIntent = false
    private var readable = true
    /// A write failed. An edit that was refused, such as one item too many, left nothing unsaved.
    private var unsaved = false
    private var invalidated = false
    private var past: [UUID: [EaselBoard]] = [:]
    /// Typing a name or holding an arrow key is one undo step, not one per key.
    private var lastMerge: (key: String, modified: Date)?
    private var future: [UUID: [EaselBoard]] = [:]

    package init(profileID: UUID, directory: URL, background: Bool = false,
         inspection: @escaping @Sendable (String) throws -> Void = { _ in },
         predecessor: Task<Void, Never>? = nil) {
        self.profileID = profileID
        self.directory = directory
        self.background = background
        self.inspection = inspection
        self.tail = predecessor
        reload()
    }
    package nonisolated static func file(profileID: UUID, directory: URL) -> URL {
        directory.appendingPathComponent("easels-\(profileID.uuidString).json")
    }
    /// The synchronous constructor/mutations support offline checks and fixture callers.
    /// Every shared UI repository uses this ordered background path.
    package func reload() {
        guard !invalidated else { return }
        hasMutationIntent = false
        if background {
            loading = true
            generation &+= 1
            let previous = tail
            let task = Task { @MainActor [self] in
                if let previous { await previous.value }
                await waitForResume()
                guard !invalidated else { loading = false; return }
                do {
                    let url = Self.file(profileID: profileID, directory: directory), inspection = inspection
                    let loaded = try await writer.load(url, inspection: inspection)
                    guard !invalidated else { loading = false; return }
                    publishLoad(loaded)
                } catch { failLoad() }
                loading = false
            }
            tail = task
        } else {
            do { publishLoad(try Self.read(Self.file(profileID: profileID, directory: directory))) }
            catch { failLoad() }
        }
    }
    /// The copy restored in its place is often an older one, and what that lacks nobody deleted.
    private func failLoad() {
        readable = false; error = Failure.damaged.localizedDescription
        try? ICloudJournal.markLost([profileID: [.easels]], in: directory)
    }
    private func publishLoad(_ loaded: [EaselBoard]) {
        boards = loaded; readable = true; error = nil; unsaved = false
        past.removeAll(); future.removeAll()
    }
    fileprivate nonisolated static func read(_ url: URL) throws -> [EaselBoard] {
        let archive: Archive
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
            guard size <= fileLimit else { throw Failure.tooLarge }
            let data = try Data(contentsOf: url)
            guard data.count <= fileLimit else { throw Failure.tooLarge }
            archive = try JSONDecoder().decode(Archive.self, from: data)
        } catch let failure as CocoaError where failure.code == .fileReadNoSuchFile {
            archive = Archive(boards: [])
        }
        guard archive.version == 1, archive.boards.count <= 200,
              Set(archive.boards.map(\.id)).count == archive.boards.count else { throw Failure.invalid }
        try archive.boards.forEach(validate)
        return archive.boards.sorted { $0.modified > $1.modified }
    }
    package func waitUntilReady() async { if let tail { await tail.value } }
    package func flush(allowUnreadableOriginal: Bool = false) async throws {
        // Include work admitted while waiting, rather than returning an older generation.
        while true {
            let asked = generation
            for intent in intents.values { await intent.task.value }
            if let pending = tail { await pending.value }
            if generation == asked { break }
        }
        if unsaved, readable {
            try? await EaselIntentContext.$admittedIntent.withValue(true) {
                try await ordered(mutation: false) { [self] in try await saveAgain() }
            }
        }
        if let error, unsaved || !readable {
            if allowUnreadableOriginal && !readable && !hasMutationIntent { return }
            throw NSError(domain: "Vane.Easels", code: 1, userInfo: [NSLocalizedDescriptionKey: error])
        }
    }
    package static func flushAll(directory: URL) async throws {
        for store in stores.values.filter({ $0.directory.standardizedFileURL == directory.standardizedFileURL }) {
            try await store.flush()
        }
    }
    package static func drainAllPendingWrites(directory: URL) async throws {
        for store in stores.values.filter({ $0.directory.standardizedFileURL == directory.standardizedFileURL }) {
            try await store.flush(allowUnreadableOriginal: true)
        }
    }
    private func waitForResume() async {
        while paused { await withCheckedContinuation { pauseWaiters.append($0) } }
    }
    private struct Intent { var task: Task<Void, Never>; var order: Int; var mutation: Bool }
    private var intents: [UUID: Intent] = [:]
    func reserveIntent() -> Int { generation &+= 1; return generation }
    func trackIntent(_ task: Task<Void, Never>, id: UUID, order: Int, mutation: Bool) {
        intents[id] = Intent(task: task, order: order, mutation: mutation)
    }
    func finishIntent(_ id: UUID) { intents[id] = nil }
    private var generation = 0
    private func ordered<T: Sendable>(mutation: Bool = true, _ work: @escaping @MainActor () async throws -> T) async throws -> T {
        guard EaselIntentContext.admittedIntent || !AppLifecycle.shared.persistenceExitInProgress else { throw Failure.exiting }
        if mutation { hasMutationIntent = true; pendingWrites += 1 }
        let previous = tail
        generation &+= 1
        // An admitted mutation belongs to the repository. Cancelling a view task must not
        // interrupt an atomic write or leave disk newer than the published/undo state.
        let task = Task { @MainActor [self] in
            defer { if mutation { pendingWrites -= 1 } }
            if let previous { await previous.value }
            await waitForResume()
            guard !invalidated else { throw Failure.missing }
            return try await work()
        }
        tail = Task { _ = await task.result }
        return try await task.value
    }
    @discardableResult package func createAsync(title: String = "Untitled Easel") async throws -> EaselBoard {
        try await ordered { [self] in
            let board = EaselBoard(title: title)
            try await commitAsync(boards + [board], changed: [board])
            return board
        }
    }
    /// Resolve user edits inside the repository lane, after every older writer. Sessions
    /// never carry a pre-write whole-board snapshot across this serialization boundary.
    @discardableResult package func mutateAsync(_ id: UUID, merging: String? = nil, _ change: @escaping @MainActor (inout EaselBoard) throws -> Void) async throws -> EaselBoard {
        try await ordered { [self] in
            guard let previous = board(id) else { throw Failure.missing }
            var updated = previous
            try change(&updated)
            guard updated != previous else { return previous }
            updated.modified = .now
            try await commitAsync(boards.map { $0.id == id ? updated : $0 }, changed: [updated])
            let merges = merging != nil && lastMerge?.key == merging && lastMerge?.modified == previous.modified
                && updated.modified.timeIntervalSince(previous.modified) < 1 && past[id]?.isEmpty == false
            lastMerge = merging.map { ($0, updated.modified) }
            if !merges { past[id, default: []].append(previous) }
            if past[id]!.count > 50 { past[id]!.removeFirst() }
            future[id] = []
            return updated
        }
    }
    /// Reads wait for every earlier admitted mutation intent, including another session's
    /// queued edit. The admission cutoff excludes later actions and prevents wait cycles.
    package func snapshotAsync(_ id: UUID) async throws -> EaselBoard {
        let cutoff = EaselIntentContext.intentOrder ?? (generation + 1)
        let earlier = intents.values.filter { $0.mutation && $0.order < cutoff }.map(\.task)
        for task in earlier { await task.value }
        return try await ordered(mutation: false) { [self] in
            try? await saveAgain()
            if let error, unsaved || !readable { throw NSError(domain: "Vane.Easels", code: 1, userInfo: [NSLocalizedDescriptionKey: error]) }
            guard let board = board(id) else { throw Failure.missing }
            return board
        }
    }
    func saveAsync(_ board: EaselBoard) async throws {
        try await ordered { [self] in
            guard let previous = self.board(board.id) else { throw Failure.missing }
            guard previous != board else { return }
            var updated = board; updated.modified = .now
            try await commitAsync(boards.map { $0.id == board.id ? updated : $0 }, changed: [updated])
            past[board.id, default: []].append(previous)
            if past[board.id]!.count > 50 { past[board.id]!.removeFirst() }
            future[board.id] = []
        }
    }
    /// Reconcile one portable board through the same ordered writer as local edits.
    /// Stable journal conflict identities are preserved rather than regenerated by import.
    package func mergeICloudBoard(_ board: EaselBoard, expected: EaselBoard? = nil, conflictID: UUID? = nil) async throws {
        let admission = ICloudApplyContext.admission
        try ICloudApplyContext.check()
        try await ordered { [self] in
            try admission?.check()
            let current = self.board(board.id)
            let updates = try await Task.detached(priority: .utility) {
                try admission?.check()
                try Self.validate(board)
                if current == board { return [EaselBoard]() }
                // A local deletion after capture must not be resurrected by this import.
                guard let expected else { return [board] }
                guard let current else { return [] }
                let titleChanged = current.title != expected.title
                let itemsChanged = current.items != expected.items
                let versionChanged = current.version != expected.version
                let conflict = (titleChanged && board.title != expected.title && board.title != current.title)
                    || (itemsChanged && board.items != expected.items && board.items != current.items)
                    || (versionChanged && board.version != expected.version && board.version != current.version)
                if conflict {
                    guard let conflictID else { throw Failure.invalid }
                    var copy = board; copy.id = conflictID
                    copy.title = String(copy.title.prefix(189)) + " (Conflict)"
                    try Self.validate(copy)
                    return [copy]
                }
                var reconciled = board
                if titleChanged { reconciled.title = current.title }
                if itemsChanged { reconciled.items = current.items }
                if versionChanged { reconciled.version = current.version }
                if titleChanged || itemsChanged || versionChanged { reconciled.modified = current.modified }
                return [reconciled]
            }.value
            try admission?.check()
            let changed = updates.filter { self.board($0.id) != $0 }
            guard !changed.isEmpty else { return }
            let ids = Set(changed.map(\.id))
            let candidate = boards.filter { !ids.contains($0.id) } + changed
            try await commitAsync(candidate, changed: changed, admission: admission)
            // Undo restores a whole board: past the merge, it would take the other Mac's edits with it.
            for id in ids { past[id] = nil; future[id] = nil }
        }
    }

    package func deleteICloudBoard(_ id: UUID) async throws {
        let admission = ICloudApplyContext.admission
        try ICloudApplyContext.check()
        try await ordered { [self] in
            try admission?.check()
            try await commitAsync(boards.filter { $0.id != id }, changed: [], admission: admission)
            past[id] = nil; future[id] = nil
        }
    }

    package func deleteAsync(_ id: UUID) async throws {
        try await ordered { [self] in
            try await commitAsync(boards.filter { $0.id != id }, changed: [])
            past[id] = nil; future[id] = nil
        }
    }
    package func undoAsync(_ id: UUID) async throws {
        try await ordered { [self] in
            guard let previous = past[id]?.last, let current = board(id) else { return }
            try await commitAsync(boards.map { $0.id == id ? previous : $0 }, changed: [previous])
            past[id]?.removeLast(); future[id, default: []].append(current)
        }
    }
    package func redoAsync(_ id: UUID) async throws {
        try await ordered { [self] in
            guard let next = future[id]?.last, let current = board(id) else { return }
            try await commitAsync(boards.map { $0.id == id ? next : $0 }, changed: [next])
            future[id]?.removeLast(); past[id, default: []].append(current)
        }
    }
    @discardableResult package func importBoardAsync(_ data: Data) async throws -> EaselBoard {
        try await ordered { [self] in
            let board = try await Task.detached(priority: .userInitiated) {
                guard data.count <= Self.fileLimit else { throw Failure.tooLarge }
                var board = try JSONDecoder().decode(EaselBoard.self, from: data)
                try Self.validate(board)
                board.id = UUID(); board.modified = .now
                board.items = board.items.map { item in var copy = item; copy.id = UUID(); return copy }
                return board
            }.value
            try await commitAsync(boards + [board], changed: [])
            return board
        }
    }
    /// After a failed write. The change was taken back and its failure told, so once the disk takes
    /// a write again nothing is unsaved: iCloud, backups and quitting do not wait for the next edit.
    private func saveAgain() async throws {
        if unsaved, readable { try await commitAsync(boards, changed: []) }
    }
    private func commitAsync(_ candidate: [EaselBoard], changed: [EaselBoard], admission: ICloudAdmission? = nil) async throws {
        guard !invalidated else { throw Failure.missing }
        guard readable else { throw Failure.damaged }
        let directory = directory, url = Self.file(profileID: profileID, directory: directory), inspection = inspection
        do {
            try await writer.save(candidate, changed: changed, directory: directory, url: url, inspection: inspection, admission: admission)
        } catch {
            if admission != nil, error is CancellationError { throw error }
            self.error = "Easels could not be saved: \(error.localizedDescription)"
            unsaved = unsaved || !(error is Failure)
            throw error
        }
        unsaved = false
        guard !invalidated else { throw Failure.missing }
        boards = candidate.sorted { $0.modified > $1.modified }; error = nil
    }
    package func board(_ id: UUID) -> EaselBoard? { boards.first { $0.id == id } }
    package func canUndo(_ id: UUID) -> Bool { !(past[id] ?? []).isEmpty }
    package func canRedo(_ id: UUID) -> Bool { !(future[id] ?? []).isEmpty }

    @discardableResult package func create(title: String = "Untitled Easel") throws -> EaselBoard {
        let board = EaselBoard(title: title)
        try commit(boards + [board])
        return board
    }
    package func save(_ board: EaselBoard) throws {
        guard let previous = self.board(board.id) else { throw Failure.missing }
        guard previous != board else { return }
        var updated = board
        updated.modified = .now
        try commit(boards.map { $0.id == board.id ? updated : $0 })
        past[board.id, default: []].append(previous)
        if past[board.id]!.count > 50 { past[board.id]!.removeFirst() }
        future[board.id] = []
    }
    package func delete(_ id: UUID) throws {
        try commit(boards.filter { $0.id != id })
        past[id] = nil; future[id] = nil
    }
    package func undo(_ id: UUID) throws {
        guard let previous = past[id]?.last, let current = board(id) else { return }
        try commit(boards.map { $0.id == id ? previous : $0 })
        past[id]?.removeLast()
        future[id, default: []].append(current)
    }
    package func redo(_ id: UUID) throws {
        guard let next = future[id]?.last, let current = board(id) else { return }
        try commit(boards.map { $0.id == id ? next : $0 })
        future[id]?.removeLast()
        past[id, default: []].append(current)
    }
    @discardableResult package func importBoard(_ data: Data) throws -> EaselBoard {
        guard data.count <= Self.fileLimit else { throw Failure.tooLarge }
        var board = try JSONDecoder().decode(EaselBoard.self, from: data)
        try Self.validate(board)
        board.id = UUID()
        board.modified = .now
        board.items = board.items.map { item in var copy = item; copy.id = UUID(); return copy }
        try commit(boards + [board])
        return board
    }
    private func commit(_ candidate: [EaselBoard]) throws {
        guard !loading else { throw Failure.loading }
        guard !invalidated else { throw Failure.missing }
        guard readable else { throw Failure.damaged }
        do { try Self.persist(candidate, changed: candidate, directory: directory,
                              url: Self.file(profileID: profileID, directory: directory)) }
        catch {
            self.error = "Easels could not be saved: \(error.localizedDescription)"
            unsaved = unsaved || !(error is Failure)
            throw error
        }
        unsaved = false
        boards = candidate.sorted { $0.modified > $1.modified }
        error = nil
    }
    private nonisolated static func persist(_ candidate: [EaselBoard], changed: [EaselBoard], directory: URL, url: URL) throws {
        guard candidate.count <= 200 else { throw Failure.tooLarge }
        try changed.forEach(validate)
        let data = try JSONEncoder().encode(Archive(boards: candidate))
        guard data.count <= fileLimit else { throw Failure.tooLarge }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
    package nonisolated static func validate(_ board: EaselBoard) throws {
        guard board.items.count <= itemLimit else { throw Failure.full }
        guard board.version == 1, board.title.count <= 200, board.modified.timeIntervalSince1970.isFinite,
              Set(board.items.map(\.id)).count == board.items.count else { throw Failure.invalid }
        for item in board.items {
            try item.style?.validate()
            guard [item.x, item.y, item.width, item.height].allSatisfy(\.isFinite),
                  item.x >= 0, item.y >= 0, item.width >= 80, item.height >= 60,
                  item.width <= 4096, item.height <= 4096,
                  item.x + item.width <= canvasWidth, item.y + item.height <= canvasHeight,
                  item.text.count <= 100_000, item.source.count <= 8192,
                  item.points.count <= 5000,
                  item.points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.x >= 0 && $0.y >= 0 && $0.x <= item.width && $0.y <= item.height }),
                  EaselItem.validColor(item.color),
                  item.strokeWidth.map({ $0.isFinite && (1...8).contains($0) }) ?? true,
                  item.fillColor.map(EaselItem.validColor) ?? true,
                  item.fontSize.map({ $0.isFinite && (12...96).contains($0) }) ?? true
            else { throw Failure.invalid }
            if item.kind == .link && EaselItem.webURL(item.source) == nil { throw Failure.invalid }
            if !item.source.isEmpty && EaselItem.webURL(item.source) == nil { throw Failure.invalid }
            if item.kind == .image {
                guard let image = item.image, !image.isEmpty, image.count <= imageLimit else { throw Failure.tooLarge }
                guard let source = CGImageSourceCreateWithData(image as CFData, nil),
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? Int,
                      let height = properties[kCGImagePropertyPixelHeight] as? Int,
                      width > 0, height > 0, width <= 16_000, height <= 16_000,
                      width * height <= 32_000_000 else { throw Failure.invalid }
            }
        }
    }
}
