import Foundation
import VaneCore

// An extension, so the struct keeps its memberwise initializer for vane's own callers.
extension FilterSubscription {
    package init(id: UUID, url: URL) { self.init(id: id, url: url, text: "") }
}

package struct FilterSubscription: Codable, Equatable, Identifiable, Sendable {
    package var id = UUID()
    package var url: URL
    package var text = ""
    package var etag: String?
    package var lastModified: String?
    package var lastAttempt: Date?
    package var lastSuccess: Date?
    package var lastError: String?
    package var report: BlockerReport?

    package func isDue(at now: Date) -> Bool {
        // A date ahead of the clock (it was set back) counts as due, or the list waits for it.
        if lastError != nil, let lastAttempt { return now < lastAttempt || now.timeIntervalSince(lastAttempt) >= 3600 }
        guard let lastSuccess else { return true }
        return now < lastSuccess || now.timeIntervalSince(lastSuccess) >= 86400
    }
}
