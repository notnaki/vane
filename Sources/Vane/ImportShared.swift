import Foundation

// The import types `vane` itself uses; the import features are in Sources/VaneImport.

/// Import saved logins from a browser's password export: the reader is in VanePasswords
/// (`extension PasswordImport`); vane keeps the error type its import plumbing throws.
package enum PasswordImport {
    package struct Failure: LocalizedError {
        package let errorDescription: String?
        package init(_ m: String) { errorDescription = m }
    }
}

/// Read-only browser snapshots. History/bookmarks remain atomic; supported Chromium
/// cookies have their own explicit opt-in review and best-effort verified publication.
package enum BrowserImport {

    /// `nonisolated` along with `query` and `guardReadable` below: those three are a file
    /// copy, a `sqlite3_step` loop and the error it can fail with, and `ArcImport` runs them
    /// off the main actor so a heavy profile does not freeze the window.
    nonisolated package struct Failure: LocalizedError {
        package enum Kind: Sendable, Equatable { case accessDenied, busy, unavailable }
        package let errorDescription: String?
        package let kind: Kind
        package var code: Int32 = 0
        package init(_ m: String, kind: Kind = .unavailable) { errorDescription = m; self.kind = kind }
    }

    package static var sourceHome: URL { LegacyData.realHome }
}

/// Immutable source work executes on a worker. Cancellation reaches the detached task;
/// validated destination transactions separately check a shared cancellation token.
package enum ImportWork {
    package static func run<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    package static func readText(_ url: URL, maximumBytes: Int = 64 * 1024 * 1024,
                         checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while true {
            try checkCancellation()
            let chunk = try file.read(upToCount: min(64 * 1024, maximumBytes + 1 - data.count)) ?? Data()
            if chunk.isEmpty { break }
            data.append(chunk)
            guard data.count <= maximumBytes else { throw PasswordImport.Failure("The import file exceeds the 64 MiB limit.") }
        }
        guard let text = String(data: data, encoding: .utf8) else { throw PasswordImport.Failure("The import file is not valid UTF-8.") }
        return text
    }
}

/// Tracks an entire accepted import intent, including source work before any credential
/// or SQLite mutation and all later cookie publication. Lifecycle drains intent, not just
/// whichever service operation happened to be queued when the drain began.
@MainActor package enum ImportOperations {
    package struct Admission: Sendable { fileprivate let id: UUID }
    private static var active: Set<UUID> = []
    private static var waiters: [CheckedContinuation<Void, Never>] = []
    package static var hasPendingOperations: Bool { !active.isEmpty }

    package static func isActive(_ admission: Admission?) -> Bool {
        admission.map { active.contains($0.id) } ?? false
    }

    package static func run<Value>(_ existing: Admission? = nil,
                           operation: @MainActor (Admission) async throws -> Value) async throws -> Value {
        if let existing {
            guard isActive(existing) else { throw CancellationError() }
            return try await operation(existing)
        }
        guard !Store.admissionPaused else {
            throw PasswordImport.Failure("Imports are paused while Vane prepares to quit or restore a backup.")
        }
        try Task.checkCancellation()
        let admission = Admission(id: UUID())
        active.insert(admission.id)
        defer {
            active.remove(admission.id)
            if active.isEmpty {
                let ready = waiters; waiters.removeAll()
                for waiter in ready { waiter.resume() }
            }
        }
        return try await operation(admission)
    }

    package static func drain() async {
        while !active.isEmpty { await withCheckedContinuation { waiters.append($0) } }
    }
}
