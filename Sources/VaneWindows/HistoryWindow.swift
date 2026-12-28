import AppKit
import SwiftUI
import vane
import VaneSettingsKit

/// ⌘Y's window. The rules (`grouped`, `time`, `clearAll`) stay in vane's `HistoryWindow`.
extension HistoryWindow {
    @MainActor private static var window: NSWindow?
    @MainActor private static var profileID: UUID?

    @MainActor static func present(profileID: UUID) {
        if let w = window {
            if Self.profileID != profileID || w.contentView == nil {
                w.contentView = SecondaryWindowStyle.host(HistoryView(profileID: profileID)
                    .font(Look.text), minimumSize: NSSize(width: 520, height: 360))
                Self.profileID = profileID
            } else {
                NotificationCenter.default.post(name: refresh, object: profileID)
            }
            w.title = profileID == Profile.incognito.id ? "History — Incognito" : "History"
            w.appearance = profileID == Profile.incognito.id ? NSAppearance(named: .darkAqua) : nil
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 600),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable],
                         backing: .buffered, defer: false)
        w.title = profileID == Profile.incognito.id ? "History — Incognito" : "History"
        w.appearance = profileID == Profile.incognito.id ? NSAppearance(named: .darkAqua) : nil
        SecondaryWindowStyle.apply(to: w)
        w.isReleasedWhenClosed = false        // closing must not free the instance we keep
        window = w
        Self.profileID = profileID
        w.contentView = SecondaryWindowStyle.host(HistoryView(profileID: profileID)
            .font(Look.text), minimumSize: NSSize(width: 520, height: 360))
        // Position first, autosave second: setFrameUsingName reports whether there was one.
        if !w.setFrameUsingName("VaneHistory") { w.center() }
        w.setFrameAutosaveName("VaneHistory")
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

// MARK: - The window's contents

private struct HistoryView: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let profileID: UUID
    @State private var selectedProfileID: UUID
    @State private var period = HistoryPeriod.all
    @State private var revision = 0
    @State private var saveFailure: String?
    @State private var retryingSave = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @ObservedObject private var profiles = ProfileManager.shared
    private var store: Store { Store.store(for: selectedProfileID) }

    init(profileID: UUID) {
        self.profileID = profileID
        _selectedProfileID = State(initialValue: profileID)
    }

    private struct Request: Equatable {
        let profileID: UUID
        let query: String
        let period: HistoryPeriod
        let revision: Int
    }
    private var request: Request {
        Request(profileID: selectedProfileID, query: query, period: period, revision: revision)
    }
    @State private var query = ""
    @State private var visits: [Visit] = []
    @State private var groups: [(title: String, visits: [Visit])] = []
    @State private var resultGate = Feel05ResultGate<Request>()
    private var rowsAreCurrent: Bool { resultGate.isCurrent(request, refreshing: searching) }
    @State private var searching = true
    @State private var selection: Visit.ID?
    @State private var hovered: Visit.ID?
    /// Only the arrow keys scroll the list: a clicked row is already on screen.
    @State private var keyboardRevision = 0
    /// Which half of the window the keyboard is talking to: typing goes to the field, ⌫
    /// to the list. Clicking a row moves it, so a row you just clicked can be forgotten
    /// with the next keystroke.
    @FocusState private var focus: Field?

    private enum Field { case search, list }

    /// As many lines as anybody scrolls before they search instead. The search itself is a
    /// query, not a filter over these, so the cap never hides an older page from a search.
    private static let limit = 500

    var body: some View {
        VStack(alignment: .leading, spacing: Look.cardInset) {
            SecondaryWindowHeader(title: "History",
                subtitle: profileID == Profile.incognito.id
                    ? "Private browsing does not save history."
                    : "Find a page and pick up where you left off.", icon: "clock.arrow.circlepath")
            header
            filters
            if let saveFailure {
                HStack(alignment: .top, spacing: Look.inset) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("History changes are waiting to be saved.")
                        Text(saveFailure).font(Look.caption).foregroundStyle(Look.inkSecondary)
                    }
                    Spacer(minLength: Look.inset)
                    Button(retryingSave ? "Saving…" : "Retry Save") {
                        retryingSave = true
                        Task {
                            _ = await store.flushPendingWrites()
                            updateSaveFailure(retried: true)
                            retryingSave = false
                        }
                    }.disabled(retryingSave)
                }
                .padding(Look.inset)
                .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: Look.inset))
                .transition(.opacity)
            }
            // Keep the scroll/focus host mounted through debounce, empty results and
            // completion. A keystroke must not replace the entire navigation surface.
            list.overlay(alignment: .topLeading) {
                if visits.isEmpty { empty }
            }
        }
        .padding(.top, Look.cardInset)
        .padding(.horizontal, Look.paneMargin)
        .padding(.bottom, Look.paneMargin)
        .font(Look.text)
        .foregroundStyle(Look.inkPrimary)
        .background(Look.panelFill)
        .onAppear { focus = .search; updateSaveFailure() }
        .onChange(of: query) { searching = true }
        .onChange(of: selectedProfileID) { clearResults(); updateSaveFailure() }
        // A turn later: the list changes before the next active profile is chosen.
        .onReceive(profiles.$profiles.receive(on: DispatchQueue.main)) { _ in
            // The profile on show was deleted.
            if selectedProfileID != Profile.incognito.id, !profiles.profiles.contains(where: { $0.id == selectedProfileID }) {
                selectedProfileID = ProfileManager.activeProfileID
            }
        }
        .onChange(of: period) { searching = true }
        .task(id: request) {
            guard profileID != Profile.incognito.id else { clearResults(); searching = false; return }
            let asked = request
            searching = true
            if !query.isEmpty {
                try? await Task.sleep(for: LocalSuggestionReader.debounce)
            }
            guard !Task.isCancelled else { return }
            let results = await store.historyAsync(matching: asked.query, limit: Self.limit,
                                                   interval: asked.period.interval())
            guard !Task.isCancelled, asked == request else { return }
            visits = results
            groups = asked.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? HistoryWindow.grouped(results) : (results.isEmpty ? [] : [("Results", results)])
            resultGate.present(asked)
            searching = false
            if let selected = selection, !results.contains(where: { $0.id == selected }) {
                selection = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: HistoryWindow.refresh)) { note in
            if let requested = note.object as? UUID, requested != selectedProfileID {
                clearResults()
                selectedProfileID = requested
            }
            reload()
            focus = .search
        }
        .onReceive(NotificationCenter.default.publisher(for: Store.historyChanged)) { note in
            if note.object as? Store === store { reload() }
        }
        // Past midnight (or after a time-zone change) "Today" and its headers mean another day.
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged).receive(on: DispatchQueue.main)) { _ in
            reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: Store.historySaveStateChanged)) { note in
            if note.object as? Store === store { updateSaveFailure() }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: period)
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: selectedProfileID)
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: saveFailure != nil)
        .vaneMotionPolicy()
    }

    private func updateSaveFailure(retried: Bool = false) {
        let failure = store.hasPendingWrites ? store.lastHistoryError : nil
        if let failure, retried || failure != saveFailure {
            axAnnounce("History changes are waiting to be saved. " + failure)
        } else if retried, failure == nil {
            axAnnounce("History changes saved.")
        }
        saveFailure = failure
    }

    private var filters: some View {
        HStack(spacing: Look.inset) {
            if profileID != Profile.incognito.id {
                Picker("Profile", selection: $selectedProfileID) {
                    ForEach(profiles.profiles) { profile in
                        Text(profile.name).tag(profile.id)
                    }
                }
                .fixedSize()
                .accessibilityHint("Searches only the selected profile's saved history.")
                Picker("Date", selection: $period) {
                    ForEach(HistoryPeriod.allCases, id: \.self) { period in
                        Text(period.title).tag(period)
                    }
                }
                .fixedSize()
            }
            Spacer()
            Text(searching ? "Updating history…" : visits.count == Self.limit ? "\(visits.count)+ visits" : counted(visits.count, "visit"))
                .font(Look.caption).monospacedDigit().foregroundStyle(Look.inkSecondary)
                .accessibilityLabel(searching ? "Updating history" : "Showing \(counted(visits.count, "visit"))")
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: Look.inset) {
            HStack(spacing: Look.inset - 2) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search history", text: $query)
                    .textFieldStyle(.plain)
                    .font(Look.text)
                    .focused($focus, equals: .search)
            }
            .secondaryWindowSearchField()
            .accessibilityLabel("Search History")
            .accessibilityHint("Matches titles and addresses, including partial letters in order.")

            Button("Clear History…") {
                guard confirm("Clear all browsing history?", "Clear",
                              HistoryWindow.clearAllText) else { return }
                Task {
                    guard await HistoryWindow.clearAll(store) else { return }
                    reload()
                    axAnnounce("History cleared.")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            // Nothing is saved to clear, and clearing would still delete every recovery point.
            .disabled(selectedProfileID == Profile.incognito.id)
        }
    }

    private var empty: some View {
        SecondaryWindowEmptyState(
            title: searching ? "Searching history…" : !query.isEmpty ? "No matching pages"
                : period == .all ? "No history yet" : "No visits in this period",
            subtitle: profileID == Profile.incognito.id ? "Pages visited in private browsing are not saved."
                : !query.isEmpty ? "Try a different title or address."
                : period == .all ? "Pages you visit will appear here, grouped by day."
                : "Choose a longer date range to see older pages.",
            icon: "clock.arrow.circlepath")
    }

    // MARK: List

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Look.inset * 1.5) {
                    ForEach(groups, id: \.title) { group in
                        SettingsSection(group.title) {
                            // SettingsCard's variadic VStack eagerly builds every row
                            // of a day. The common 500-result group must stay lazy too.
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(group.visits) { visit in
                                    row(visit).id(visit.id)
                                    if visit.id != group.visits.last?.id {
                                        Hairline().padding(.horizontal, Look.cardInset)
                                    }
                                }
                            }
                            .secondaryWindowCard()
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .focusable()
            .focusEffectDisabled()
            .focused($focus, equals: .list)
            .onDeleteCommand { deleteSelected() }
            .onMoveCommand { direction in
                if direction == .up { moveSelection(-1) }
                if direction == .down { moveSelection(1) }
            }
            .onKeyPress(.return) {
                guard rowsAreCurrent, let visit = visits.first(where: { $0.id == selection }) else { return .ignored }
                open(visit)
                return .handled
            }
            .onChange(of: keyboardRevision) {
                guard let selection else { return }
                withAnimation(reduceMotion || batterySaver.isActive ? nil : Look.quick) {
                    proxy.scrollTo(selection, anchor: .center)
                }
            }
            .accessibilityLabel("History")
        }
    }

    private func row(_ visit: Visit) -> some View {
        let isSelected = selection == visit.id
        return HStack(spacing: Look.inset) {
            Text(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                 ? HistoryWindow.time(visit.at)
                 : DateText.string(visit.at, template: "yMdjmm", calendar: .current))
                .font(Look.caption).foregroundStyle(Look.inkQuiet)
                .frame(width: query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 56 : 125,
                       alignment: .leading)
                .monospacedDigit()
            VStack(alignment: .leading, spacing: 1) {
                Text(visit.display).font(Look.text).foregroundStyle(Look.inkPrimary).lineLimit(1)
                Text(visit.url).font(Look.caption).foregroundStyle(Look.inkQuiet).lineLimit(1)
            }
            Spacer(minLength: Look.inset)
            // The forget button only shows under the pointer, the way Arc's restore icon
            // does — every row carrying an ✕ makes a history list look like a to-do list.
            Button { delete(visit) } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain)
                .font(Look.caption)
                .foregroundStyle(Look.inkSecondary)
                .help("Forget this visit")
                .accessibilityLabel("Forget \(visit.display)")
                .opacity(hovered == visit.id ? 1 : 0)
                .allowsHitTesting(hovered == visit.id)
                .accessibilityHidden(hovered != visit.id)
        }
        .padding(.horizontal, Look.cardInset)
        .padding(.vertical, Look.rowInset)
        .frame(minHeight: Look.rowHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? chromeTheme.selected : (hovered == visit.id ? chromeTheme.hovered : .clear))
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: hovered == visit.id)
        .contentShape(.rect)
        .onHover { hovered = $0 ? visit.id : (hovered == visit.id ? nil : hovered) }
        .onTapGesture { open(visit) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(visit.display)
        .accessibilityValue("\(visit.url), \(DateText.string(visit.at, template: "yMdjmm", calendar: .current))")
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens this page in a new tab.")
        .accessibilityAction { open(visit) }
        // The ✕ above is inside this ignored element and only appears under the pointer.
        .accessibilityAction(named: "Forget This Visit") { delete(visit) }
        .disabled(!rowsAreCurrent)
    }

    // MARK: Doing things

    private func reload() { revision += 1 }

    private func clearResults() {
        visits = []; groups = []; selection = nil; hovered = nil; searching = true
    }

    /// Opens the page in a new tab and *stays* — the browser window is not pulled to the
    /// front. A history window you are working through is a list you are still reading, and
    /// keeping it key is also what leaves ⌫ pointed at the row you just clicked.
    private func open(_ visit: Visit) {
        guard rowsAreCurrent else { return }
        selection = visit.id
        focus = .list
        guard let url = URL(string: visit.url) else { return }
        guard let window = BookmarkManager.browserWindow(for: selectedProfileID) else { return }
        window.newTab(url)
        axAnnounce("Opened \(visit.display) in a new tab.")
    }

    private func delete(_ visit: Visit) {
        resultGate.performIfCurrent(request, refreshing: searching) {
            guard store.deleteVisit(visit.id) else { HistoryWindow.showWriteFailure(store); return }
            if selection == visit.id { selection = nil }
            reload()
            axAnnounce("Forgot \(visit.display).")
        }
    }

    private func moveSelection(_ delta: Int) {
        guard rowsAreCurrent, !visits.isEmpty else { return }
        let current = visits.firstIndex { $0.id == selection } ?? (delta > 0 ? -1 : visits.count)
        let next = max(0, min(visits.count - 1, current + delta))
        selection = visits[next].id
        keyboardRevision += 1
        axAnnounce(visits[next].display)
    }

    private func deleteSelected() {
        guard let id = selection, let visit = visits.first(where: { $0.id == id }) else { return }
        delete(visit)
    }
}

// MARK: - check

/// Calendar ranges use inclusive starts and exclusive ends, including across DST.
/// There is deliberately no Space filter: visits have no stored Space association.
enum HistoryPeriod: String, CaseIterable, Sendable {
    case all, today, yesterday, week, month
    var title: String {
        switch self {
        case .all: "All time"
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .week: "Last 7 days"
        case .month: "Last 30 days"
        }
    }
    func interval(now: Date = .now, calendar: Calendar = .current) -> DateInterval? {
        guard self != .all else { return nil }
        let today = calendar.startOfDay(for: now)
        let offset = self == .yesterday ? -1 : (self == .week ? -6 : (self == .month ? -29 : 0))
        guard let start = calendar.date(byAdding: .day, value: offset, to: today),
              let end = calendar.date(byAdding: .day, value: self == .yesterday ? 0 : 1, to: today)
        else { return nil }
        // Where summer time starts at midnight, that day starts at 1:00; the others do not.
        return DateInterval(start: calendar.startOfDay(for: start), end: calendar.startOfDay(for: end))
    }
}
