import AppKit
import SwiftUI
import VaneCore
import vane
import VaneBlocker
import VaneSettingsKit

/// Filter sources are shared, but the site exceptions shown here belong to this profile.
package struct BlockerSettingsSection: View {
    let profileID: UUID
    private let selection: SettingsSelection
    package init(profileID: UUID, selection: SettingsSelection) {
        self.profileID = profileID
        self.selection = selection
        _url = State(initialValue: selection.drafts["filterList"]?.first ?? "")
    }
    @ObservedObject private var subscriptions = FilterSubscriptions.shared
    @ObservedObject private var localSources = LocalFilterSources.shared
    @ObservedObject private var status = BlockerStatus.shared
    @State private var url: String
    @State private var error: String?
    @State private var adding = false
    /// What Hide cookie banners was just set to, until the list is in or out.
    @State private var hiding: Bool?

    package var body: some View {
        SettingsSection("Content Blocking") {
            SettingsCard {
                SettingsRow("Hide cookie banners") {
                    if hiding == true || subscriptions.cookieBannerList.map({ subscriptions.updating.contains($0.id) }) == true {
                        Text("Downloading…").font(Look.caption).foregroundStyle(Look.inkSecondary)
                    }
                    Toggle("Hide cookie banners", isOn: Binding(get: { hiding ?? (subscriptions.cookieBannerList != nil) }, set: { on in
                        hiding = on
                        Task {
                            defer { hiding = nil }
                            do { try await subscriptions.hideCookieBanners(on); error = nil }
                            catch { self.error = error.localizedDescription }
                        }
                    }))
                    .labelsHidden()
                    .disabled(hiding != nil)
                }
                if let list = subscriptions.cookieBannerList, list.lastError != nil { Footnote(subscriptionStatus(list)) }
                Footnote("Uses EasyList’s list of cookie notices, downloaded daily, wherever ads and trackers are blocked. A notice is hidden, not answered. If a page won’t scroll or work, turn blocking off for that site in Site Controls.")
            }
            SettingsCard {
                SettingsRow("Rule status") {
                    Text(status.updating ? "Compiling…" : status.message)
                        .font(Look.caption).foregroundStyle(Look.inkSecondary)
                        .textSelection(.enabled)
                    Button("Retry Rules") { Blocker.refresh() }.disabled(status.updating)
                }
                if let report = status.report {
                    SettingsRow("Conversion") {
                        Button("View Unsupported Rules…") { Self.showReport(report, title: "Current filter conversion") }
                    }
                }
                SettingsRow("Local filter files") {
                    Button("Import from Disk…") { Blocker.chooseAndAddList() }
                    Button("Link Local File…") { chooseLinked() }
                }
                ForEach(UserDefaults.vane.stringArray(forKey: "blockerImportedLists") ?? [], id: \.self) { name in
                    SettingsRow((UserDefaults.vane.dictionary(forKey: "blockerImportedNames") as? [String: String])?[name] ?? "Imported list " + String(name.prefix(8))) {
                        Button("Inspect…") { inspect(name) }
                        Button("Remove") { Blocker.removeImportedList(name) }
                    }
                }
                Footnote("Import from Disk saves a snapshot. Link Local File explicitly allows refresh from the selected file every 30 seconds while Vane runs, and after startup or wake. File access is never included in backups; restored sources keep their accepted rules and can be relinked.")
                ForEach(localSources.items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.name).font(Look.caption).textSelection(.enabled)
                        Toggle("Use these rules", isOn: Binding(get: { item.enabled }, set: { on in
                            Task { await localSources.setEnabled(item.id, enabled: on) }
                        }))
                        Toggle("Refresh automatically", isOn: Binding(get: { item.automaticUpdates }, set: { on in
                            Task { await localSources.setAutomaticUpdates(item.id, enabled: on) }
                        }))
                        Text(localStatus(item)).font(Look.caption).foregroundStyle(Look.inkSecondary)
                        Text(item.report.summary).font(Look.caption).foregroundStyle(Look.inkSecondary)
                        HStack {
                            Button("Retry / Check Now") { Task { await localSources.refresh(item.id) } }
                            Button("Relink…") { chooseLinked(replacing: item.id) }
                            Button("Unsupported Rules…") { Self.showReport(item.report, title: item.name) }
                            Button("Remove") { Task { await localSources.remove(item.id) } }
                        }
                        .disabled(localSources.updating.contains(item.id))
                    }
                    .padding(.horizontal, Look.cardInset).padding(.vertical, 9)
                    .accessibilityElement(children: .contain).accessibilityLabel(item.name)
                }
                if let failure = localSources.storageError { Footnote(failure) }
                Footnote("Disk imports are local snapshots and never update over the network. Existing file references are retained (\((UserDefaults.vane.array(forKey: "blockerLists") ?? []).count) legacy references). URL subscriptions below update daily while Vane is running, including after startup and wake.")
                SettingsRow("Subscribe by URL") {
                    // Bounded: with layoutPriority the field would squeeze the row's title to
                    // nothing, and the title then wraps a letter per line into a tall row.
                    TextField("https://example.com/filters.txt", text: $url)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 160, maxWidth: 320)
                        .accessibilityLabel("Filter list address")
                        .onSubmit { if !adding, !url.isEmpty { add() } }
                    Button(adding ? "Adding…" : "Add") { add() }
                        .disabled(adding || url.isEmpty)
                }
                SettingsRow("URL subscriptions") {
                    Button("Update Now") { Task { await subscriptions.updateDue(force: true) } }
                        .disabled(subscriptions.items.isEmpty || !subscriptions.updating.isEmpty)
                }
                if subscriptions.items.isEmpty { Footnote("No URL subscriptions. The built-in starter list works offline.") }
                ForEach(subscriptions.items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.url.absoluteString).font(Look.caption).textSelection(.enabled)
                        Text(subscriptionStatus(item)).font(Look.caption).foregroundStyle(Look.inkSecondary)
                        if let report = item.report { Text(report.summary).font(Look.caption).foregroundStyle(Look.inkSecondary) }
                        HStack {
                            Button("Update") { Task { await subscriptions.update(item.id) } }
                            if let report = item.report {
                                Button("Unsupported Rules…") { Self.showReport(report, title: item.url.lastPathComponent) }
                            }
                            Button("Remove") { Task { await subscriptions.remove(item.id) } }
                        }
                        .disabled(subscriptions.updating.contains(item.id))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Look.cardInset)
                    .padding(.vertical, 9)
                    .accessibilityElement(children: .contain).accessibilityLabel(item.url.lastPathComponent)
                }
                if let storageError = subscriptions.storageError { Footnote(storageError) }
                if let error { Footnote(error) }
                Footnote("Failed downloads, conversion, compilation, or saves retain the previous working rules. Unsupported rules are skipped and reported by reason; Vane supports a subset of EasyList syntax.")
            }
            SettingsCard {
                SettingsRow("Site exceptions") { Text("This profile").font(Look.caption).foregroundStyle(Look.inkSecondary) }
                if Blocker.siteExceptions(for: profileID).isEmpty { Footnote("No site exceptions. Use Site Controls to turn blocking off for a site and reload it.") }
                ForEach(Blocker.siteExceptions(for: profileID), id: \.self) { host in
                    SettingsRow(host) {
                        Button("Resume Blocking") { Blocker.setSiteException(host, allowed: false, profileID: profileID) }
                    }
                }
                Footnote("Exceptions apply to the exact host, including its embedded content. Subdomains have their own setting. Subscription updates preserve these choices. Reload other open pages after changing an exception here.")
            }
        }
        .animation(Motion.reduced ? nil : Look.quick, value: subscriptions.items)
        .animation(Motion.reduced ? nil : Look.quick, value: localSources.items)
        .onChange(of: error) { if let error { axAnnounce(error) } }
        .onChange(of: url) { selection.drafts["filterList"] = [url] }
        .task { await localSources.load() }
        .animation(Motion.reduced ? nil : Look.quick, value: status.revision)
    }

    private func localStatus(_ item: LocalFilterSource) -> String {
        if localSources.updating.contains(item.id) { return "Checking local file…" }
        let policy = item.enabled ? "Last working rules active." : "Rules disabled."
        if let failure = item.lastError { return policy + " " + failure }
        let checked = item.lastSuccess.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Never"
        return policy + " Last checked: " + checked + (item.automaticUpdates ? "" : " · Automatic refresh paused.")
    }

    private func chooseLinked(replacing id: UUID? = nil) {
        let panel = NSOpenPanel()
        panel.title = id == nil ? "Link Local Filter File" : "Relink Local Filter File"
        panel.message = "Vane will keep an owned last-good snapshot and check this file for changes. Import from Disk instead if you want a fixed snapshot."
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let file = panel.url else { return }
        Task {
            do { try await localSources.link(file, replacing: id); error = nil }
            catch { self.error = error.localizedDescription }
        }
    }

    private func subscriptionStatus(_ item: FilterSubscription) -> String {
        if subscriptions.updating.contains(item.id) { return "Updating…" }
        if let failure = item.lastError {
            let protection = item.text.isEmpty ? "No rules installed from this subscription." : "Previous rules retained."
            let attempt = item.lastAttempt.map { " (" + $0.formatted(date: .abbreviated, time: .shortened) + ")" } ?? ""
            return "Update failed\(attempt). \(protection) \(failure)"
        }
        guard let success = item.lastSuccess else { return "Waiting for first successful update." }
        return "Last checked: \(success.formatted(date: .abbreviated, time: .shortened)) · Next check: \(success.addingTimeInterval(86400).formatted(date: .abbreviated, time: .shortened))"
    }

    private func inspect(_ name: String) {
        Task {
            do {
                guard name == URL(fileURLWithPath: name).lastPathComponent else { return }
                let report = try await Task.detached(priority: .utility) {
                    try Blocker.convertBoundedSources([BlockerFiles.readText(Blocker.importedDirectory.appendingPathComponent(name))]).report
                }.value
                Self.showReport(report, title: "Local filter file")
            } catch { self.error = error.localizedDescription }
        }
    }

    private func add() {
        guard let candidate = URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            error = "Enter an HTTPS filter-list URL."; return
        }
        adding = true; error = nil
        Task {
            defer { adding = false }
            // The draft too: the pane may be gone by now, and its own change with it.
            do { try await subscriptions.add(candidate); url = ""; selection.drafts["filterList"] = nil }
            catch { self.error = error.localizedDescription }
        }
    }

    static func showReport(_ report: BlockerReport, title: String) {
        // After the calling button's action returns: see `StyledAlert.runModal`.
        Task {
            let alert = StyledAlert()
            alert.symbol = "shield.lefthalf.filled"
            alert.messageText = title
            alert.informativeText = report.summary
            alert.width = 480
            alert.accessory = AnyView(BlockerReportList(report: report))
            alert.addButton(withTitle: "Done")
            alert.runModal()
        }
    }
}

/// The unsupported rules: reason counts, then each sampled rule with its source line, in a
/// selectable scrolling list so real lists with many reasons stay readable.
private struct BlockerReportList: View {
    let report: BlockerReport

    var body: some View {
        StyledAlertScroll(maxHeight: 320) {
            VStack(alignment: .leading, spacing: 12) {
                if !report.reasonCounts.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        StyledAlertHeading(title: "Reasons")
                        VStack(spacing: 2) {
                            ForEach(report.reasonCounts.keys.sorted(), id: \.self) { reason in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(reason).frame(maxWidth: .infinity, alignment: .leading)
                                    Text("\(report.reasonCounts[reason] ?? 0)")
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                .font(.system(size: 13))
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .styledAlertRow()
                            }
                        }
                    }
                }
                if !report.diagnostics.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        StyledAlertHeading(title: "Rules")
                        VStack(spacing: 2) {
                            ForEach(Array(report.diagnostics.enumerated()), id: \.offset) { _, rule in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Source \(rule.source), line \(rule.line): \(rule.reason)")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                    Text(rule.sample)
                                        .font(.system(size: 12, design: .monospaced))
                                }
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .styledAlertRow()
                            }
                        }
                    }
                }
                if report.skipped > report.diagnostics.count {
                    Text("Showing the first \(report.diagnostics.count) unsupported rules.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .textSelection(.enabled)
        }
    }
}
