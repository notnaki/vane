import vane
import VaneAI
import VaneCore
import VanePasswords
import SwiftUI
import VaneSettingsKit

struct BackupSettings: View {
    @ObservedObject var controller: BackupController
    var body: some View {
        SettingsCard {
            SettingsRow("Your saved library", icon: "externaldrive.fill", tint: .green) {
                HStack {
                    Button("Export Backup…") { controller.showExportPanel() }
                    Button("Restore Backup…") { controller.showRestorePanel() }
                }
                .disabled(controller.busy)
            }
            Footnote("Includes all profiles, Spaces, tabs, bookmarks, history, settings, Easels, and the offline Reading Queue with saved images. Exports offer password encryption; keep the password safe because Vane cannot recover it. Passwords, cookies, sign-ins, downloaded files, and extension code (including managed copies) and extension data are excluded.")
            if controller.busy {
                Feel06ActivityLine(busy: true,
                    text: controller.progress.isEmpty ? "Saving a recovery point…" : controller.progress)
                    .padding(.horizontal, Look.cardInset).padding(.vertical, Look.inset)
            }
            if let status = controller.status { Footnote(status) }
            if let error = controller.error { errorRow(error) }
            SettingsRow("Automatic local recovery", icon: "clock.arrow.circlepath", tint: .green) {
                Picker("Automatic local recovery", selection: Binding(get: { controller.recoveryLimit },
                    set: { limit in Task { await controller.setRecoveryLimit(limit) } })) {
                    ForEach(BackupRecovery.limits, id: \.self) { limit in
                        Text(limit == 0 ? "Off" : "Hourly · Latest \(limit)").tag(limit)
                    }
                }.labelsHidden().frame(width: Look.settingsPicker, alignment: .trailing)
                    .disabled(controller.busy)
            }
            if let point = controller.points.first(where: { $0.diagnostic == nil }) {
                Footnote("Last usable point: \(point.date.formatted(date: .abbreviated, time: .shortened)).")
            } else { Footnote("No usable recovery point yet.") }
            if let error = controller.recoveryError {
                HStack(spacing: 12) {
                    Text(error).foregroundStyle(.red).font(Look.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("Retry") { Task { await controller.retryRecovery() } }
                        .disabled(controller.busy)
                        .accessibilityLabel("Retry Recovery Point")
                }.padding(Look.cardInset)
            }
            ForEach(controller.points) { point in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(point.date.formatted(date: .abbreviated, time: .shortened)).font(Look.text)
                        Text("\(point.reason.title) · \(ByteCountFormatter.string(fromByteCount: Int64(point.size), countStyle: .file))")
                            .font(Look.footnote).foregroundStyle(.secondary)
                        if let diagnostic = point.diagnostic {
                            Text("Unavailable: \(diagnostic)").font(Look.footnote).foregroundStyle(.red)
                                .lineLimit(2).help(diagnostic)
                        }
                    }
                    Spacer(minLength: 8)
                    Button("Preview…") { Task { await controller.previewRestore(from: point.url) } }
                        .disabled(controller.busy || point.diagnostic != nil)
                        .accessibilityLabel("Preview recovery point from \(point.date.formatted())")
                }.padding(Look.cardInset)
            }
            Footnote("A recovery point is saved after startup and hourly when saved data changes, and before every restore. Lowering the count deletes the oldest points; Off keeps only the newest. When off, Vane still saves one point before a restore or turning on iCloud sync. Local points are unencrypted and share this Mac's disk; export an encrypted backup to another disk for protection against disk loss. Clearing all browsing history, deleting a profile and Erase Everything also remove all local recovery points.")
        }
        .onAppear { controller.reloadPoints() }
        .sheet(item: Binding(get: { controller.preview }, set: { if $0 == nil { controller.cancelPreview() } })) { candidate in
            BackupPreviewView(candidate: candidate, controller: controller)
        }
    }
    private func errorRow(_ message: String) -> some View {
        Text(message).font(Look.footnote).foregroundStyle(.red)
            .frame(maxWidth: .infinity, alignment: .leading).padding(Look.cardInset)
    }
}

struct BackupPreviewView: View {
    let candidate: BackupCandidate
    @ObservedObject var controller: BackupController
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Restore this backup?").font(.title2.weight(.semibold))
            Text("\(candidate.archive.created.formatted(date: .abbreviated, time: .shortened)) · Vane \(candidate.archive.appVersion)")
                .font(.subheadline).foregroundStyle(.secondary)
            Text("This replaces all regular profiles' saved data and settings. A recovery point preserves your current data first. Vane will restart.")
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(candidate.incoming.profiles) { profile in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(profile.name).font(.headline)
                            Text([counted(profile.spaces, "Space"), counted(profile.tabs, "tab"), counted(profile.bookmarks, "bookmark"),
                                  counted(profile.history, "history entry", "history entries"), counted(profile.easels, "Easel"),
                                  counted(profile.readingQueue, "saved article")].joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider()
                    Text("Backup: \(counted(candidate.incoming.settings, "saved setting")) across \(counted(candidate.incoming.profiles.count, "profile")).")
                    if let current = candidate.current {
                        Text("Current saved library: " + [counted(current.profiles.count, "profile"), counted(current.spaces, "Space"),
                                  counted(current.tabs, "tab"), counted(current.bookmarks, "bookmark"),
                                  counted(current.history, "history entry", "history entries"), counted(current.easels, "Easel"),
                                  counted(current.readingQueue, "saved article"), counted(current.settings, "setting")]
                             .joined(separator: " · ") + ".")
                    }
                    if let message = candidate.currentError {
                        Text("Current data could not be previewed. Its original files will still be preserved before restoring.")
                            .foregroundStyle(.orange).help(message)
                    }
                    Text("Passwords, cookies, website sign-ins, downloaded files, and extension code (including managed copies) and extension data are excluded.")
                    Text("If iCloud sync is on, restoring turns it off on this Mac. Once you turn it on again, the backup also comes back on your other devices, except Spaces and profiles deleted in iCloud since it was made.")
                    if candidate.incoming.hasExternalFolders {
                        Text("On another Mac, you may need to select your external folders again.")
                    }
                }.font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }.frame(maxHeight: 320)
            Feel06ActivityLine(busy: controller.busy, text: controller.progress)
            if let error = controller.error { Text(error).font(.subheadline).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { controller.cancelPreview() }.keyboardShortcut(.cancelAction)
                Button("Restore and Restart", role: .destructive) { Task { await controller.restorePreview() } }
            }.disabled(controller.busy)
        }
        .padding(24).frame(width: 570)
        .interactiveDismissDisabled(controller.busy)
    }
}
