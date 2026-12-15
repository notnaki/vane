import Foundation

/// Only these fixed events and numeric codes may enter shareable diagnostics. In
/// particular, never accept error descriptions, URLs, titles, IDs, or console output.
package struct DiagnosticEvent: Equatable {
    package enum Kind: String {
        case launched = "app.launched"
        case navigationStarted = "navigation.started"
        case navigationCommitted = "navigation.committed"
        case navigationFinished = "navigation.finished"
        case navigationFailed = "navigation.failed"
        case provisionalNavigationFailed = "navigation.provisional_failed"
        case webContentTerminated = "web_content.terminated"
    }

    package let timestamp: Date
    package let kind: Kind
    package let code: Int?
}

package enum DiagnosticPeriod: Int, CaseIterable {
    case thirtySeconds = 30, minute = 60, fiveMinutes = 300

    package var label: String {
        switch self {
        case .thirtySeconds: "Last 30 seconds"
        case .minute: "Last minute"
        case .fiveMinutes: "Last 5 minutes"
        }
    }
}

package struct DiagnosticSnapshot {
    package let capturedAt: Date
    package let events: [DiagnosticEvent]

    package func events(in period: DiagnosticPeriod) -> [DiagnosticEvent] {
        let cutoff = capturedAt.addingTimeInterval(-Double(period.rawValue))
        return events.filter { $0.timestamp >= cutoff && $0.timestamp <= capturedAt }
    }
}

/// A small memory-only tail. No timer, disk writes, OS log access, or telemetry.
@MainActor package final class DiagnosticLog {
    package static let shared = DiagnosticLog()
    static let maximumEvents = 2_000
    private let capacity: Int
    private var events: [DiagnosticEvent] = []

    init(capacity: Int = DiagnosticLog.maximumEvents) {
        self.capacity = max(1, min(capacity, Self.maximumEvents))
    }

    package func record(_ kind: DiagnosticEvent.Kind, code: Int? = nil,
                isPrivate: Bool = false, at timestamp: Date = .now) {
        guard !isPrivate else { return }
        let cutoff = timestamp.addingTimeInterval(-Double(DiagnosticPeriod.fiveMinutes.rawValue))
        events.removeAll { $0.timestamp < cutoff }
        events.append(.init(timestamp: timestamp, kind: kind, code: code))
        if events.count > capacity { events.removeFirst(events.count - capacity) }
    }

    package func snapshot(at timestamp: Date = .now) -> DiagnosticSnapshot {
        let cutoff = timestamp.addingTimeInterval(-Double(DiagnosticPeriod.fiveMinutes.rawValue))
        events.removeAll { $0.timestamp < cutoff }
        return DiagnosticSnapshot(capturedAt: timestamp,
                                  events: events.filter { $0.timestamp <= timestamp })
    }
}
