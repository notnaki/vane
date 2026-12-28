import Foundation
import vane
import VaneCore

/// A Chromium profile's open windows — tabs in order, pinned state, the page each tab was
/// showing, and tab groups — read from `Sessions/Session_*` and handed over as one Space.
///
/// The file is SNSS: `"SNSS"`, an int32 version, then commands of `uint16 size`, `uint8 id`
/// and a payload. Fixed payloads are C structs; navigation and group metadata are Pickles
/// (a uint32 length, then 4-byte-aligned fields). Only the commands below matter; the rest
/// are skipped by size, which is what makes the reader safe against Chromium adding more.
enum ChromiumSessions {

    struct Tab: Equatable {
        var window: Int32 = 0, index: Int32 = 0, pinned = false, selected: Int32?
        var group: [UInt64]?
        var nav: [Int32: (url: String, title: String)] = [:]
        static func == (a: Tab, b: Tab) -> Bool { a.window == b.window && a.index == b.index }
    }

    private struct Reader {
        let b: [UInt8]; var o = 0
        init(_ b: ArraySlice<UInt8>) { self.b = Array(b) }
        mutating func i32() -> Int32? {
            guard o + 4 <= b.count else { return nil }
            defer { o += 4 }
            return Int32(bitPattern: UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24)
        }
        mutating func u64() -> UInt64? {
            guard let lo = i32(), let hi = i32() else { return nil }
            return UInt64(UInt32(bitPattern: lo)) | UInt64(UInt32(bitPattern: hi)) << 32
        }
        mutating func bytes(_ n: Int) -> [UInt8]? {
            guard n >= 0, o + n <= b.count else { return nil }
            defer { o += (n + 3) & ~3 }
            return Array(b[o..<o + n])
        }
        mutating func string() -> String? { i32().flatMap { bytes(Int($0)) }.map { String(decoding: $0, as: UTF8.self) } }
        mutating func string16() -> String? {
            guard let n = i32(), n >= 0, n < Int32.max / 2, let raw = bytes(Int(n) * 2) else { return nil }
            let units = stride(from: 0, to: raw.count, by: 2).map { UInt16(raw[$0]) | UInt16(raw[$0 + 1]) << 8 }
            return String(decoding: units, as: UTF16.self)
        }
        /// A Pickle starts with its payload length; the fields follow.
        static func pickle(_ p: ArraySlice<UInt8>) -> Reader { var r = Reader(p); _ = r.i32(); return r }
    }

    /// Pure: SNSS bytes in, tabs in window/index order and group names out.
    static func parse(_ data: Data) -> (tabs: [Tab], groups: [[UInt64]: String])? {
        let d = [UInt8](data)
        guard d.count >= 8, d[0..<4].elementsEqual("SNSS".utf8) else { return nil }
        var tabs: [Int32: Tab] = [:]
        var groups: [[UInt64]: String] = [:]
        var i = 8
        while i + 2 <= d.count {
            let size = Int(d[i]) | Int(d[i + 1]) << 8
            i += 2
            guard size > 0, i + size <= d.count else { break }
            let id = d[i], payload = d[(i + 1)..<(i + size)]
            i += size
            var r = Reader(payload)
            switch id {
            case 0: // SetTabWindow {window, tab}
                if let w = r.i32(), let t = r.i32() { tabs[t, default: Tab()].window = w }
            case 2: // SetTabIndexInWindow {tab, index}
                if let t = r.i32(), let x = r.i32() { tabs[t, default: Tab()].index = x }
            case 6: // UpdateTabNavigation (Pickle): tab, index, url, title
                var p = Reader.pickle(payload)
                if let t = p.i32(), let x = p.i32(), let url = p.string() {
                    tabs[t, default: Tab()].nav[x] = (url, p.string16() ?? "")
                }
            case 7: // SetSelectedNavigationIndex {tab, index}
                if let t = r.i32(), let x = r.i32() { tabs[t, default: Tab()].selected = x }
            case 12: // SetPinnedState {tab, bool}
                if let t = r.i32(), payload.count > 4 { tabs[t, default: Tab()].pinned = payload[payload.startIndex + 4] != 0 }
            case 16: // TabClosed {tab, time}
                if let t = r.i32() { tabs[t] = nil }
            case 17: // WindowClosed {window, time}
                if let w = r.i32() { tabs = tabs.filter { $0.value.window != w } }
            case 24: // TabNavigationPathPruned {tab, index, count}: the entries after them move down.
                // A tab keeps 50, so each page past that drops the first one.
                if let t = r.i32(), let from = r.i32(), let count = r.i32(), (0..<4096).contains(from), (1..<4096).contains(count),
                   let tab = tabs[t] {
                    let end = from + count
                    func moved(_ x: Int32) -> Int32 { x < from ? x : x < end ? from - 1 : x - count }
                    tabs[t]?.selected = tab.selected.map { moved($0) }
                    tabs[t]?.nav = Dictionary(uniqueKeysWithValues: tab.nav.filter { $0.key < from || $0.key >= end }
                        .map { (moved($0.key), $0.value) })
                }
            case 25: // SetTabGroup {tab, pad, high, low, has_group}
                if let t = r.i32(), payload.count >= 25 {
                    r.o = 8
                    if let hi = r.u64(), let lo = r.u64() {
                        tabs[t, default: Tab()].group = payload[payload.startIndex + 24] != 0 ? [hi, lo] : nil
                    }
                }
            case 27: // SetTabGroupMetadata2 (Pickle): high, low, title
                var p = Reader.pickle(payload)
                if let hi = p.u64(), let lo = p.u64(), let title = p.string16() { groups[[hi, lo]] = title }
            default: continue
            }
        }
        let ordered = tabs.values.filter { !$0.nav.isEmpty }
            .sorted { ($0.window, $0.index) < ($1.window, $1.index) }
        return (ordered, groups)
    }

    /// Tabs as one Space: pinned tabs Pinned, the rest Today, each tab group a folder.
    static func sidebar(_ parsed: (tabs: [Tab], groups: [[UInt64]: String]), name: String,
                        theme: ImportedTheme? = nil) -> ArcSidebar? {
        var pinned: [ArcRow] = [], today: [ArcRow] = []
        var folderAt: [[UInt64]: Int] = [:]
        for tab in parsed.tabs {
            let pick = tab.selected.flatMap { tab.nav[$0] } ?? tab.nav[tab.nav.keys.max() ?? 0]
            guard let pick, let url = URL(page: pick.url),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else { continue }
            let row = ArcRow.tab(url: url, title: pick.title)
            if tab.pinned { pinned.append(row); continue }
            guard let group = tab.group else { today.append(row); continue }
            if let at = folderAt[group], case .folder(let n, let rows, let live) = today[at] {
                today[at] = .folder(name: n, rows: rows + [row], live: live)
            } else {
                folderAt[group] = today.count
                let title = parsed.groups[group] ?? ""
                today.append(.folder(name: title.isEmpty ? "Tab Group" : title, rows: [row]))
            }
        }
        guard !pinned.isEmpty || !today.isEmpty else { return nil }
        var out = ArcSidebar()
        out.spaces = [ArcSpace(id: name, title: name, profileDirectory: ZenImport.directory,
                               theme: theme, pinned: pinned, today: today)]
        return out
    }

    /// The newest `Session_*` (Chromium names them by timestamp), or legacy `Current Session`.
    static func read(_ profile: URL, name: String) throws -> ArcSidebar? {
        let dir = profile.appendingPathComponent("Sessions")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix("Session_") }
            .sorted { (Int64($0.dropFirst(8)) ?? 0) > (Int64($1.dropFirst(8)) ?? 0) }
            .map { dir.appendingPathComponent($0) }
            + [profile.appendingPathComponent("Current Session")]
        for file in files where FileManager.default.fileExists(atPath: file.path) {
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count < 256 * 1024 * 1024,
                  let parsed = parse(data) else { continue }
            let prefs = (try? Data(contentsOf: profile.appendingPathComponent("Preferences")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) }
            // Reopened to an empty window since: the session before it still has the tabs.
            if let found = sidebar(parsed, name: name, theme: theme(preferences: prefs)) { return found }
        }
        return nil
    }

    /// The profile's colour and light/dark from Customize Chrome → Appearance, as Chrome writes
    /// them to `Preferences`: `browser.theme.user_color` (an `SkColor`, alpha on top; older
    /// builds' custom colour is `autogenerated.theme.color`), `is_grayscale`, and
    /// `color_scheme2` (0 system, 1 light, 2 dark). An installed theme extension has no one
    /// colour, so a profile wearing one brings only light/dark.
    /// ponytail: Chrome's keys only. Edge, Vivaldi and Opera theme through settings of their
    /// own; a browser that kept Chrome's keys (Brave, Helium, Thorium) gets this for free.
    static func theme(preferences: Any?) -> ImportedTheme? {
        typealias D = [String: Any]
        let top = preferences as? D ?? [:]
        let theme = (top["browser"] as? D)?["theme"] as? D ?? [:]
        let extensionID = ((top["extensions"] as? D)?["theme"] as? D)?["id"] as? String ?? ""
        let fromExtension = extensionID.count == 32 && extensionID.allSatisfy { ("a"..."p").contains($0) }
        let raw = (theme["user_color"] ?? ((top["autogenerated"] as? D)?["theme"] as? D)?["color"]) as? NSNumber
        let colour = fromExtension ? nil
            : theme["is_grayscale"] as? Bool == true ? ThemeColor(sRGB: 0.5, 0.5, 0.5)
            : raw.map(\.intValue).flatMap { ($0 >> 24) & 0xFF == 0 ? nil : ImportedTheme.packed($0) }
        let scheme = (theme["color_scheme2"] ?? theme["color_scheme"]) as? Int
        return ImportedTheme(colors: [colour], appearance: scheme == 1 ? "light" : scheme == 2 ? "dark" : nil)
    }

    // MARK: Offline checks

    static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func le(_ v: Int32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
        func le(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian) { Array($0) } }
        func padded(_ b: [UInt8]) -> [UInt8] { b + Array(repeating: 0, count: (4 - b.count % 4) % 4) }
        func pickle(_ fields: [UInt8]) -> [UInt8] { le(Int32(fields.count)) + fields }
        func str(_ s: String) -> [UInt8] { le(Int32(s.utf8.count)) + padded(Array(s.utf8)) }
        func str16(_ s: String) -> [UInt8] {
            let u = Array(s.utf16); return le(Int32(u.count)) + padded(u.flatMap { [UInt8($0 & 0xff), UInt8($0 >> 8)] })
        }
        var file = Array("SNSS".utf8) + le(Int32(3))
        func cmd(_ id: UInt8, _ p: [UInt8]) { let n = p.count + 1; file += [UInt8(n & 0xff), UInt8(n >> 8), id] + p }
        func nav(_ tab: Int32, _ i: Int32, _ url: String, _ title: String) { cmd(6, pickle(le(tab) + le(i) + str(url) + str16(title))) }
        for (t, x) in [(Int32(1), Int32(0)), (2, 1), (3, 2), (4, 3), (5, 4), (6, 5)] { cmd(0, le(Int32(9)) + le(t)); cmd(2, le(t) + le(x)) }
        nav(1, 0, "https://pin.com/", "Pin"); cmd(12, le(Int32(1)) + [1, 0, 0, 0])
        nav(2, 0, "https://a.com/", "A"); nav(2, 1, "https://b.com/", "B"); cmd(7, le(Int32(2)) + le(Int32(0)))
        nav(3, 0, "https://g.com/", "G")
        cmd(25, le(Int32(3)) + le(Int32(0)) + le(UInt64(7)) + le(UInt64(8)) + [1, 0, 0, 0, 0, 0, 0, 0])
        cmd(27, pickle(le(UInt64(7)) + le(UInt64(8)) + str16("Work")))
        for i in Int32(0)..<3 { nav(6, i, "https://long.com/\(i)", "\(i)") }   // back one, after the first was dropped
        cmd(24, le(Int32(6)) + le(Int32(0)) + le(Int32(1))); nav(6, 2, "https://long.com/3", "3"); cmd(7, le(Int32(6)) + le(Int32(1)))
        nav(4, 0, "chrome://settings/", "Settings")
        nav(5, 0, "https://gone.com/", "Gone"); cmd(16, le(Int32(5)) + le(UInt64(0)))
        cmd(99, [1, 2, 3])
        let parsed = parse(Data(file))
        let bar = parsed.flatMap { sidebar($0, name: "Chrome") }
        out.append(("chromium sessions: SNSS commands parse, closed tabs drop", parsed?.tabs.count == 5))
        out.append(("chromium sessions: pinned tab, selected navigation, group folder; chrome:// skipped",
                    bar?.spaces.first?.pinned == [.tab(url: URL(string: "https://pin.com/")!, title: "Pin")]
                    && bar?.spaces.first?.today == [.tab(url: URL(string: "https://a.com/")!, title: "A"),
                                                     .folder(name: "Work", rows: [.tab(url: URL(string: "https://g.com/")!, title: "G")]),
                                                     .tab(url: URL(string: "https://long.com/2")!, title: "2")]))
        out.append(("chromium sessions: a file without the SNSS magic is refused", parse(Data("nope".utf8)) == nil))
        // SkColor 0xFFFF0000 as Chrome writes it: a signed 32-bit int.
        let red = theme(preferences: ["browser": ["theme": ["user_color": -65536, "color_scheme2": 2]]])
        out.append(("chromium theme: Customize Chrome's colour and dark mode",
                    red?.colors.map(\.hex) == ["#FF0000"] && red?.appearance == "dark"))
        let ext = theme(preferences: ["browser": ["theme": ["user_color": -65536, "color_scheme2": 0]],
                                      "extensions": ["theme": ["id": String(repeating: "a", count: 32)]]])
        out.append(("chromium theme: a theme extension and a system scheme bring nothing", ext == nil))
        return out
    }
}
