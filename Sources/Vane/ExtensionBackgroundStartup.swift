import Foundation
import WebKit

/// WebKit can record a background evaluation failure without ever invoking its
/// completion handler. Own the continuation separately from that callback: neither
/// cancellation nor the deadline may wait for a non-cooperating WebKit operation.
@MainActor package enum ExtensionBackgroundStartup {
    package static func load(_ context: WKWebExtensionContext,
                     checkLifetime: @escaping @MainActor () throws -> Void) async throws {
        func failure(_ errors: [any Error]) -> ExtensionHost.Failure {
            ExtensionHost.Failure("The extension's background content failed to load.\n"
                + ExtensionDiagnostics.describe(errors + context.errors))
        }
        do {
            // As long as Chrome gives a worker to start: a big one takes more than ten seconds on a
            // Mac that is busy, as just after login, and was then off until someone chose Retry.
            try await wait(timeout: .seconds(60), start: { completion in
                context.loadBackgroundContent { error in
                    Task { @MainActor in completion(error) }
                }
            }, check: {
                try checkLifetime()
                let errors = ExtensionDiagnostics.blockingErrors(context.errors, manifest: context.webExtension.manifest)
                guard errors.isEmpty else { throw failure(errors) }
            })
        } catch {
            let native = error as NSError
            guard native.domain == WKWebExtensionContext.errorDomain,
                  native.code == WKWebExtensionContext.Error.backgroundContentFailedToLoad.rawValue else { throw error }
            throw failure([error])
        }
    }

    package static func wait(timeout: Duration = .seconds(10), pollInterval: Duration = .milliseconds(50),
                     start: (@escaping @MainActor @Sendable (Error?) -> Void) -> Void,
                     check: @escaping @MainActor () throws -> Void) async throws {
        let attempt = Attempt()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                attempt.continuation = continuation
                attempt.check = check
                do { try check() }
                catch { attempt.finish(.failure(error)); return }
                attempt.monitor = Task { [weak attempt] in
                    let deadline = ContinuousClock.now + timeout
                    do {
                        while !Task.isCancelled {
                            try attempt?.check?()
                            guard ContinuousClock.now < deadline else {
                                throw ExtensionHost.Failure("The extension’s background content did not finish loading. Choose Retry or Update from Folder to repair the extension.")
                            }
                            try await Task.sleep(for: pollInterval)
                        }
                    } catch { attempt?.finish(.failure(error)) }
                }
                start { [weak attempt] error in attempt?.complete(error) }
            }
        } onCancel: {
            Task { @MainActor in attempt.finish(.failure(CancellationError())) }
        }
    }

    @MainActor private final class Attempt {
        var continuation: CheckedContinuation<Void, Error>?
        var monitor: Task<Void, Never>?
        var check: (@MainActor () throws -> Void)?

        func complete(_ error: Error?) {
            guard continuation != nil else { return }
            do {
                if let error { throw error }
                try check?()
                finish(.success(()))
            } catch { finish(.failure(error)) }
        }

        func finish(_ result: Result<Void, Error>) {
            guard let continuation else { return }
            self.continuation = nil
            check = nil
            monitor?.cancel()
            monitor = nil
            continuation.resume(with: result)
        }
    }
}
