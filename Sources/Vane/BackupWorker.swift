import Foundation

/// One executor owns backup disk transactions. Operations do not suspend halfway
/// through their filesystem work, so export, retention and restore cannot interleave.
package actor BackupWorker {
    package static let shared = BackupWorker()
    package init() {}

    package func run<Value: Sendable>(_ operation: @Sendable () throws -> Value) rethrows -> Value {
        try operation()
    }
}
