import AppKit
import SwiftUI
import UniformTypeIdentifiers
import vane
import VaneSettingsKit

/// Settings › Advanced › Performance › Diagnostics: the numbers, an export, and a way to throw them away.
package struct PerformanceSettingsCard: View {
    package init() {}
    @ObservedObject private var log = PerformanceLog.shared
    @AppStorage(PerformanceLog.includeMacKey) private var includeMac = false
    @State private var status = ""

    package var body: some View {
        SettingsCard {
            ForEach(PerformanceLog.Metric.allCases, id: \.self) { metric in
                SettingsRow(metric.title) {
                    Text(Self.describe(log.summary(metric)))
                        .foregroundStyle(.secondary).monospacedDigit()
                }
            }
            SettingsRow("Apple reports") {
                Text(log.reportCount == 0 ? "None yet" : "\(log.reportCount) saved")
                    .foregroundStyle(.secondary)
            }
            SettingsRow("Include Mac details in exports") {
                Toggle("Include Mac details in exports", isOn: $includeMac).labelsHidden()
            }
            SettingsRow("Performance data") {
                Button("Clear") { log.clear(); status = "" }
                Button("Export…") { export() }
            }
            Footnote("Measured on this Mac and never sent. Exports contain timings, counts, the Vane version and Apple’s crash and hang reports with their messages and file paths removed — not sites, tabs, Spaces or names. Mac details add the model, macOS version, memory, core count and binary identifiers."
                     + (status.isEmpty ? "" : " " + status))
        }
    }

    static func describe(_ s: PerformanceLog.Summary?) -> String {
        guard let s else { return "No data yet" }
        return "\(s.count) · median \(ms(s.medianMs)) · slowest \(ms(s.maxMs))"
    }

    static func ms(_ value: Int) -> String {
        value < 1000 ? "\(value) ms" : String(format: "%.1f s", Double(value) / 1000)
    }

    private func export() {
        let panel = NSSavePanel()
        panel.title = "Export Performance Data"
        panel.nameFieldStringValue = "Vane-performance-\(PerformanceLog.day(.now)).json"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try log.export(includeMac: includeMac).write(to: url, options: .atomic)
            status = "Exported."
        } catch {
            status = "Could not export: \(error.localizedDescription)"
        }
        axAnnounce(status)
    }
}
