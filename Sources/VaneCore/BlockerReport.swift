import Combine
import Foundation

public struct BlockerReport: Codable, Equatable, Sendable {
    public struct Diagnostic: Codable, Equatable, Sendable {
        public var line: Int
        public var reason: String
        public var sample: String
        public var source = 1
        public init(line: Int, reason: String, sample: String, source: Int = 1) {
            self.line = line; self.reason = reason; self.sample = sample; self.source = source
        }
    }
    public init() {}
    public var rules = 0
    public var skipped = 0
    public var reasonCounts: [String: Int] = [:]
    public var diagnostics: [Diagnostic] = []
    public var summary: String { "\(rules) supported rules · \(skipped) unsupported rules" }
    public var details: String {
        summary + "\n" + reasonCounts.keys.sorted().map { "\($0): \(reasonCounts[$0]!)" }.joined(separator: "\n")
        + "\n\n" + diagnostics.map { "Source \($0.source), line \($0.line): \($0.reason)\n\($0.sample)" }.joined(separator: "\n\n")
        + (skipped > diagnostics.count ? "\n\nShowing the first \(diagnostics.count) unsupported rules." : "")
    }
}

public struct BlockerConversion: Sendable {
    public var json: String
    public var report: BlockerReport
    /// `Scriptlets.Table.text`; empty when no scriptlet filter was accepted.
    public var scriptlets = ""
    public init(json: String, report: BlockerReport, scriptlets: String = "") {
        self.json = json; self.report = report; self.scriptlets = scriptlets
    }
    public var rules: Int { report.rules }
    public var skipped: Int { report.skipped }
    public var reasonCounts: [String: Int] { report.reasonCounts }
    public var diagnostics: [BlockerReport.Diagnostic] { report.diagnostics }
}

@MainActor public final class BlockerStatus: ObservableObject {
    public static let shared = BlockerStatus()
    @Published public var message = "Preparing blocking rules…"
    @Published public var report: BlockerReport?
    @Published public var updating = false
    @Published public var revision = 0
}
