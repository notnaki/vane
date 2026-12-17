import SwiftUI

/// `@AppStorage` for views on screen all the time, read-only. SwiftUI's redraws every
/// reader on every write to the defaults domain — `UserDefaults.vaneState` included, which a
/// tab opening or a folder folding writes — so the favourite tiles, the sidebar and its
/// footer all redrew for each, and each read first delivered every pending change. This one
/// redraws its readers only when a value one of them reads has changed. Settings, which
/// write, keep `@AppStorage`.
@MainActor @propertyWrapper struct ScreenPref<Value>: DynamicProperty {
    private let key: String
    private let fallback: Value
    private let store: UserDefaults

    init(wrappedValue: Value, _ key: String, store: UserDefaults = .vane) {
        self.key = key; fallback = wrappedValue; self.store = store
    }

    var wrappedValue: Value { ScreenPrefs.shared.value(for: key, in: store) as? Value ?? fallback }
}

/// The values `ScreenPref` hands out, re-read after any defaults change, once per turn.
/// ponytail: one revision for every key, so a changed setting redraws every `ScreenPref`
/// reader once; settings change by hand, a few times a day.
@MainActor @Observable final class ScreenPrefs {
    static let shared = ScreenPrefs()
    private var revision = 0
    private struct Entry { let store: UserDefaults; let key: String; var value: Any? }
    @ObservationIgnored private var cache: [String: Entry] = [:]
    @ObservationIgnored private var checkScheduled = false

    private init() {
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleCheck() }
        }
    }

    func value(for key: String, in store: UserDefaults) -> Any? {
        _ = revision
        let id = "\(ObjectIdentifier(store).hashValue)/\(key)"
        if let entry = cache[id] { return entry.value }
        let value = store.object(forKey: key)
        cache[id] = Entry(store: store, key: key, value: value)
        return value
    }

    private func scheduleCheck() {
        guard !checkScheduled else { return }
        checkScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            checkScheduled = false
            var changed = false
            for (id, entry) in cache {
                let now = entry.store.object(forKey: entry.key)
                guard (now as? NSObject) != (entry.value as? NSObject) else { continue }
                cache[id]?.value = now
                changed = true
            }
            if changed { revision &+= 1 }
        }
    }
}
