import AppKit
import SwiftUI

/// ⌘Y — Arc's View History, which in Arc is a Chromium history page. Vane's history lives
/// in its own SQLite table, so this is a window over that table: search, grouped by day,
/// click a line to open it again, ⌫ to forget one, Clear History… for all of it.
///
/// ponytail: one NSWindow made once and reused, exactly as `SettingsWindow` does it — the
/// app has no window-controller hierarchy and the frame autosave is what "remembers where
/// it was" costs. Rows come off the store on demand rather than being held in an
/// ObservableObject: history changes while you browse, and a window you have open is
/// refreshed by cancellable searches and committed history-change notifications.
@MainActor package enum HistoryWindow {
    package static let refresh = Notification.Name("vane.feel05.historyRefresh")

    /// Every "clear all history" entry point: the live database, then local recovery points.
    package static func clearAll(_ store: Store) async -> Bool {
        do {
            try await SyncHooks.clearHistory(store, nil)
            return true
        }
        catch {
            let alert = StyledAlert()
            alert.symbol = "clock.arrow.circlepath"
            alert.alertStyle = .warning
            alert.messageText = "Browsing history could not be completely cleared"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return false
        }
    }

    /// The visited hosts also live on as favicon file names and ⌘⇧T entries. A partial clear
    /// (`since`) takes the tabs closed from then on, and the icons of `sites` (`Favicons.key`),
    /// the ones it left with no visit. `Store.clearHistory` calls this.
    static func forgetTraces(_ profileID: UUID, since: Date?, sites: Set<String>) {
        ClosedTabs.forget(profileID: profileID, since: since ?? .distantPast)
        var keeping = Favicons.kept(for: profileID)
        if since != nil {
            let files = (try? FileManager.default.contentsOfDirectory(
                atPath: ProfileManager.faviconDir(for: profileID, in: Store.directory).path)) ?? []
            // A page's own icon is its host's name, "@" and a digest.
            let others = files.filter { !sites.contains(String($0.prefix(while: { $0 != "@" }))) }
            guard others.count < files.count else { return }
            keeping.formUnion(others)
        }
        _ = Favicons.forget(profileID, keeping: keeping)
    }

    /// The same for single pages: `pages` have no visit left, and neither do `sites`.
    static func forgetTraces(_ profileID: UUID, pages: Set<String>, sites: Set<String>) {
        ClosedTabs.forget(profileID: profileID, pages: pages)
        Favicons.forget(sites: sites, of: profileID)
    }

    package static let clearAllText = "Local recovery points are also deleted. Bookmarks, saved passwords and exported backups are not affected."

    package static func showWriteFailure(_ store: Store) {
        let detail = (store.lastHistoryError ?? "The history database could not be written.")
            + "\n\nYour history has not been changed. Try again after resolving the storage problem."
        // After the calling button's action returns: see `StyledAlert.runModal`.
        Task {
            let alert = StyledAlert()
            alert.symbol = "clock.arrow.circlepath"
            alert.alertStyle = .warning
            alert.messageText = "Could not update browsing history"
            alert.informativeText = detail
            alert.addButton(withTitle: "OK")
            alert.runModal()
        }
    }

    /// The window itself lives in VaneWindows.
    package static func show(profileID: UUID = Windows.current?.profileID ?? ProfileManager.activeProfileID) {
        WindowsHooks.showHistory(profileID)
    }
}

// MARK: - Writing a date

/// Formatted dates, without building a `DateFormatter` per row.
///
/// A `DateFormatter` costs about as much to make as it costs to format a hundred dates with,
/// and the Library regroups on every keystroke over as many as `Archive.limit` entries, each
/// of which asks for a day header and a time. One formatter per (template, locale, time
/// zone), kept for the life of the process.
///
/// ponytail: a lock around the whole call rather than an actor or a `@MainActor` cache.
/// `DateFormatter` is not safe to *use* from two threads either, so handing one out would
/// only move the problem; and the rules that call this are `nonisolated`.
package enum DateText {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: DateFormatter] = [:]
    /// 24-hour time turned on or off changes neither the locale's name nor the key.
    private static let settings: Void = {
        _ = NotificationCenter.default.addObserver(forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: nil) { _ in
            lock.withLock { cache.removeAll() }
        }
    }()

    package static func string(_ date: Date, template: String, calendar: Calendar) -> String {
        let key = "\(template)\u{1}\(calendar.locale?.identifier ?? "")\u{1}\(calendar.timeZone.identifier)"
        _ = settings
        lock.lock()
        defer { lock.unlock() }
        let formatter: DateFormatter
        if let cached = cache[key] {
            formatter = cached
        } else {
            formatter = DateFormatter()
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.locale = calendar.locale ?? .current
            formatter.setLocalizedDateFormatFromTemplate(template)
            cache[key] = formatter
        }
        return formatter.string(from: date)
    }
}

// MARK: - The rules, as pure functions

extension HistoryWindow {
    /// Visits under the day they happened, newest day first, in one pass. Sorted here
    /// rather than trusted from the caller so a day can never appear twice.
    package nonisolated static func grouped(_ visits: [Visit], now: Date = .now,
                                    calendar: Calendar = .current) -> [(title: String, visits: [Visit])] {
        var out: [(title: String, visits: [Visit])] = []
        var day: Date?
        for visit in visits.sorted(by: { $0.at > $1.at }) {
            let start = calendar.startOfDay(for: visit.at)
            if start != day {
                out.append((dayTitle(start, now: now, calendar: calendar), []))
                day = start
            }
            out[out.count - 1].visits.append(visit)
        }
        return out
    }

    /// What a day's header reads. Today and Yesterday by name, everything else by date —
    /// with the year only when it is not this one, which is how a date is written when it
    /// is being read rather than filed.
    nonisolated static func dayTitle(_ date: Date, now: Date = .now,
                                     calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday" }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        return DateText.string(date, template: sameYear ? "EEEEdMMMM" : "EEEEdMMMMy",
                               calendar: calendar)
    }

    /// The time column: the clock, in whatever shape the user's locale writes it.
    package nonisolated static func time(_ date: Date, calendar: Calendar = .current) -> String {
        DateText.string(date, template: "jmm", calendar: calendar)
    }
}
