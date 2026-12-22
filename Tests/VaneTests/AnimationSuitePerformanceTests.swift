import AppKit
import SwiftUI
import WebKit
import XCTest
import os
@testable import vane

/// Opt-in (VANE_UI_PERFORMANCE=1): one window, every everyday animation, display-link
/// cadence for each. Prints `ANIMATION_SUITE case=… dropped_pct=… p95ms=… maxms=…` for A/B
/// runs; asserts nothing about timing.
@MainActor final class AnimationSuitePerformanceTests: XCTestCase {
    nonisolated static let pointsOfInterest = OSLog(subsystem: "io.vane.animation-suite", category: .pointsOfInterest)
    private final class Probe: NSObject {
        var stamps: [CFTimeInterval] = []
        /// The refresh interval the display link is actually running at, each tick.
        var durations: [CFTimeInterval] = []
        /// Driven once per display tick while set, e.g. a finger's scroll deltas.
        var onTick: ((Int) -> Void)?
        @MainActor @objc func tick(_ link: CADisplayLink) {
            // Profiles (`VANE_UI_TRACE_DIR`) see each frame, to attribute the work between two.
            os_signpost(.event, log: AnimationSuitePerformanceTests.pointsOfInterest, name: "tick")
            stamps.append(CACurrentMediaTime())
            durations.append(link.targetTimestamp - link.timestamp)
            onTick?(stamps.count)
        }
        /// Headless (`VANE_UI_HEADLESS=1`): a timer stands in for the display, and each tick
        /// runs the window's layout and commit itself, timing that pass.
        var pass: (() -> Void)?
        var passes: [CFTimeInterval] = []
        @MainActor @objc func timerTick(_ timer: Timer) {
            let start = CACurrentMediaTime()
            stamps.append(start)
            durations.append(timer.timeInterval)
            onTick?(stamps.count)
            pass?()
            passes.append(CACurrentMediaTime() - start)
        }
    }

    func testEverydayAnimations() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VANE_UI_PERFORMANCE"] == "1")
        try XCTSkipIf(Motion.reduced, "Measures full motion")
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let policy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.accessory)
        defer { NSApp.setActivationPolicy(policy) }
        let manager = ProfileManager.shared
        let profile = manager.create(name: "Animation suite").id
        addTeardownBlock { @MainActor in
            try await NativeFixtureProfileCleanup.release([profile])
            _ = manager.delete(profile)
        }
        // A full profile: real Wikipedia pages, three filled Spaces, Favourites, a big
        // folder and a long Today list; several pages live, the rest parked like a
        // restored session.
        let articles = Self.articles
        func wiki(_ i: Int) -> URL { URL(string: "https://en.wikipedia.org/wiki/\(articles[i % articles.count])")! }
        func title(_ i: Int) -> String { articles[i % articles.count].replacingOccurrences(of: "_", with: " ") + " - Wikipedia" }
        let spaces = (0..<3).map { s in
            Space(name: "Motion \(s)", profileID: profile,
                  tabURLs: s == 0 ? [] : (0..<60).map { wiki(s * 100 + $0) },
                  pinnedTabURLs: s == 0 ? nil : (0..<30).map { wiki(s * 100 + 60 + $0) })
        }
        XCTAssertTrue(manager.saveSpaces(spaces, for: profile))
        let store = TabStore(profileID: profile, space: spaces[0], session: [])
        store.sharingReady = false
        let window = VaneWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                                styleMask: [.titled, .resizable, .fullSizeContentView],
                                backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        store.window = window
        store.sidebarShown = true
        func parkedTab(_ kind: TabKind, _ i: Int) -> vane.Tab {
            let tab = vane.Tab(profileID: profile)
            tab.kind = kind
            tab.park(url: wiki(i), Parked(title: title(i)))
            return tab
        }
        let folder = Folder(name: "Documents", collapsed: true)
        let favourites = (0..<8).map { parkedTab(.favourite, 94 + $0) }
        let parked = (0..<24).map { parkedTab(.pinned, $0) }
        let pinned = (0..<10).map { parkedTab(.pinned, 24 + $0) }
        let today = (0..<60).map { parkedTab(.today, 34 + $0) }
        store.tabs = favourites + parked + pinned + today
        store.pins = Pins(entries: [.init(row: .folder(folder))] + parked.map {
            .init(row: .tab($0.id.uuidString), parent: folder.id)
        } + pinned.map { .init(row: .tab($0.id.uuidString)) })
        store.todayShape = Pins(entries: today.map { .init(row: .tab($0.id.uuidString)) })
        let tab = store.newBlankTab(loading: wiki(1000))
        store.palette = nil
        let host = BrowserWindowHost(shown: ShownStore(store))
        // VANE_UI_TRACE_EARLY=<seconds>: the profile starts before the window is built, so
        // a SwiftUI trace can name every view, not only those made while it records.
        var earlyTrace: Process?
        if let dir = ProcessInfo.processInfo.environment["VANE_UI_TRACE_DIR"],
           let seconds = ProcessInfo.processInfo.environment["VANE_UI_TRACE_EARLY"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            p.arguments = ["xctrace", "record", "--template",
                           ProcessInfo.processInfo.environment["VANE_UI_TRACE_TEMPLATE"] ?? "Time Profiler", "--attach", "\(getpid())",
                           "--instrument", "Points of Interest", "--time-limit", "\(seconds)s",
                           "--output", "\(dir)/early.trace", "--no-prompt"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try p.run(); earlyTrace = p
            try await Task.sleep(for: .milliseconds(5000))  // xctrace attaches slowly
        }
        defer { earlyTrace?.waitUntilExit() }
        window.contentView = host
        // VANE_UI_HEADLESS=1: never ordered in, so nothing appears on screen; the window
        // reports itself visible so the app takes its real motion paths. Measures the main
        // thread's passes (what holds a commit), not what the render server shows.
        let headless = ProcessInfo.processInfo.environment["VANE_UI_HEADLESS"] == "1"
        if headless {
            window.visibleForTesting = true
        } else {
            window.level = .floating
            window.orderFrontRegardless()
        }
        SharedTabs.refreshPresentation()
        defer {
            if store.libraryOpen { Library.close(store) }
            window.orderOut(nil); window.contentView = nil; store.window = nil; window.close()
            store.spaceGesture.monitor.remove(); store.librarySwipeMonitor.remove()
            let tabs = store.tabs
            store.dropStashes(); TabStore.all.removeAll { $0 === store }
            SharedTabs.release(tabs); tabs.forEach { $0.tearDown() }
        }
        try await compatibilityWait {
            host.layoutSubtreeIfNeeded()
            return (headless || window.occlusionState.contains(.visible)) && tab.web.window === window && tab.web.bounds.width > 100
        }
        try await compatibilityWait { !tab.web.isLoading }
        // Wake a handful of Today tabs so switching moves between live pages, as it does
        // after a while of browsing.
        for live in today.prefix(6) {
            store.current = live.id
            try await compatibilityWait { live.existingWeb.map { !$0.isLoading && $0.url != nil } ?? false }
        }
        store.current = tab.id
        // VANE_UI_SETTLE_MS: how long the woken pages get to settle before anything is timed.
        try await Task.sleep(for: .milliseconds(Int(ProcessInfo.processInfo.environment["VANE_UI_SETTLE_MS"] ?? "") ?? 800))

        let probe = Probe()
        let interval: Double
        var ticker: (link: CADisplayLink?, timer: Timer?) = (nil, nil)
        defer { ticker.link?.invalidate(); ticker.timer?.invalidate() }
        if headless {
            interval = 1.0 / 120
            probe.pass = { host.layoutSubtreeIfNeeded(); CATransaction.flush() }
            let timer = Timer(timeInterval: interval, target: probe, selector: #selector(Probe.timerTick(_:)),
                              userInfo: nil, repeats: true)
            RunLoop.main.add(timer, forMode: .common)
            ticker.timer = timer
        } else {
            let link = window.displayLink(target: probe, selector: #selector(Probe.tick(_:)))
            // VANE_UI_PIN_120=1: ask for the panel's top rate, so ProMotion cannot idle down
            // and a missing tick means a missed frame rather than a slower refresh.
            if ProcessInfo.processInfo.environment["VANE_UI_PIN_120"] == "1" {
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
            }
            link.add(to: .main, forMode: .common)
            ticker.link = link
            interval = max(1.0 / 240, window.screen.map { 1.0 / Double(max(1, $0.maximumFramesPerSecond)) } ?? 1.0 / 60)
        }
        var totalFrames = 0, totalDropped = 0, totalMid = 0, totalCPU = 0.0

        /// Main-thread CPU, which other processes' load does not inflate the way it does wall time.
        func mainCPU() -> Double {
            var info = thread_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
            let thread = mach_thread_self()
            defer { mach_port_deallocate(mach_task_self_, thread) }
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                }
            }
            return Double(info.user_time.seconds + info.system_time.seconds) * 1000
                + Double(info.user_time.microseconds + info.system_time.microseconds) / 1000
        }

        /// Frames are counted for `motion` ms after the action (the animation itself), then
        /// the window rests for `rest` ms so idle follow-up work lands outside the next case.
        func measure(_ name: String, repeats: Int = 10, motion: Int = 400, rest: Int = 900,
                     _ action: @MainActor (Int) -> Void) async throws {
            // VANE_UI_ONLY=a,b: run only the named cases.
            if let only = ProcessInfo.processInfo.environment["VANE_UI_ONLY"],
               !only.split(separator: ",").contains(Substring(name)) { return }
            var passes: [Double] = [], gaps: [Double] = [], dropped = 0, midDropped = 0, starts: [Double] = [], cpu: [Double] = [], actionCPU: [Double] = [], durations: [Double] = []
            // VANE_UI_SAMPLE_DIR=<dir>: a /usr/bin/sample profile of each case, for finding the cost.
            var sampler: Process?
            if let dir = ProcessInfo.processInfo.environment["VANE_UI_SAMPLE_DIR"] {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                let seconds = 4 + repeats * (motion + rest) / 1000
                p.arguments = ["\(getpid())", "\(seconds)", "1", "-mayDie", "-file", "\(dir)/\(name).txt"]
                p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
                try p.run(); sampler = p
                try await Task.sleep(for: .milliseconds(4000))  // sample attaches slowly
            }
            if earlyTrace == nil, let dir = ProcessInfo.processInfo.environment["VANE_UI_TRACE_DIR"] {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
                let seconds = 5 + repeats * (motion + rest) / 1000
                p.arguments = ["xctrace", "record", "--template",
                               ProcessInfo.processInfo.environment["VANE_UI_TRACE_TEMPLATE"] ?? "Time Profiler", "--attach", "\(getpid())",
                               "--instrument", "Points of Interest",
                               "--time-limit", "\(seconds)s", "--output", "\(dir)/\(name).trace", "--no-prompt"]
                p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
                try p.run(); sampler = p
                try await Task.sleep(for: .milliseconds(5000))  // xctrace attaches slowly
            }
            defer { sampler?.waitUntilExit() }
            for i in 0..<repeats {
                try await Task.sleep(for: .milliseconds(rest))
                probe.stamps.removeAll(); probe.durations.removeAll(); probe.passes.removeAll()
                let cpuStart = mainCPU()
                let actionAt = CACurrentMediaTime()
                // Profiles bucket their samples by the time since this (`VANE_UI_TRACE_DIR`).
                os_signpost(.event, log: Self.pointsOfInterest, name: "action", "%{public}s %d", name, i)
                action(i)
                actionCPU.append(mainCPU() - cpuStart)
                // VANE_UI_SNAP_DIR=<dir>: window captures at fixed points of the first two
                // repeats, for comparing mid-motion frames between builds (not timed).
                if i < 2, let dir = ProcessInfo.processInfo.environment["VANE_UI_SNAP_DIR"] {
                    var waited = 0
                    for at in [40, 90, 150, 400] {
                        try await Task.sleep(for: .milliseconds(at - waited)); waited = at
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        p.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", "\(dir)/\(name)-\(i)-\(at).png"]
                        try p.run()
                    }
                    try await Task.sleep(for: .milliseconds(max(0, motion - waited)))
                } else {
                    try await Task.sleep(for: .milliseconds(motion))
                }
                cpu.append(mainCPU() - cpuStart)
                durations.append(contentsOf: probe.durations)
                passes.append(contentsOf: probe.passes)
                // From the action itself: a stall before the first frame is dropped frames too.
                let stamps = [actionAt] + probe.stamps
                let deltas = zip(stamps.dropFirst(), stamps).map { $0 - $1 }
                // VANE_UI_GAPS=1: each frame longer than 1.5 refreshes, as start-ms+gap-ms.
                if ProcessInfo.processInfo.environment["VANE_UI_GAPS"] == "1", let first = probe.stamps.first {
                    let long = zip(stamps.dropFirst(), deltas).filter { $1 > interval * 1.5 }
                        .map { "\(Int((($0 - $1) - actionAt) * 1000))+\(Int($1 * 1000))" }
                    print("ANIMATION_GAPS case=\(name) i=\(i) firstTick=\(Int((first - actionAt) * 1000)) \(long.joined(separator: " "))")
                }
                gaps.append(contentsOf: deltas)
                func drops(_ d: [Double]) -> Int { d.reduce(0) { $0 + max(0, Int(($1 / interval).rounded()) - 1) } }
                dropped += drops(deltas)
                // After the first tick: frames lost while the motion is running, not its start.
                midDropped += drops(Array(deltas.dropFirst()))
                starts.append(deltas.first ?? 0)
            }
            let sorted = gaps.sorted()
            let p95 = sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)]
            let expected = gaps.count + dropped
            totalFrames += expected; totalDropped += dropped; totalMid += midDropped; totalCPU += cpu.reduce(0, +)
            let cpuSorted = cpu.sorted()
            print("ANIMATION_SUITE case=\(name) hz=\(Int((1 / interval).rounded())) frames=\(expected) dropped=\(dropped) mid=\(midDropped) start_ms=\(String(format: "%.1f", (starts.sorted().last ?? 0) * 1000)) dropped_pct=\(String(format: "%.2f", expected == 0 ? 0 : 100 * Double(dropped) / Double(expected))) p95ms=\(String(format: "%.1f", p95 * 1000)) maxms=\(String(format: "%.1f", (sorted.last ?? 0) * 1000)) median_cpu_ms=\(String(format: "%.1f", cpuSorted[cpuSorted.count / 2])) min_cpu_ms=\(String(format: "%.1f", cpuSorted.first ?? 0)) action_cpu_ms=\(String(format: "%.1f", actionCPU.sorted()[actionCPU.count / 2])) link_hz=\(durations.isEmpty ? 0 : Int((Double(durations.count) / durations.reduce(0, +)).rounded()))\(headless ? " long_passes=\(passes.filter { $0 > interval }.count) pass_ms_over=\(Int(passes.map { max(0, $0 - interval) }.reduce(0, +) * 1000)) max_pass_ms=\(String(format: "%.1f", (passes.max() ?? 0) * 1000))" : "")")
        }

        // VANE_UI_CA_PROBE=1: does a main-thread stall hold a running Core Animation
        // animation? (a) plain sleep, (b) sleep inside an open implicit transaction.
        if ProcessInfo.processInfo.environment["VANE_UI_CA_PROBE"] == "1", let root = window.contentView?.layer {
            let dot = CALayer()
            dot.frame = CGRect(x: 400, y: 400, width: 40, height: 40)
            dot.backgroundColor = NSColor.systemRed.cgColor
            root.addSublayer(dot)
            for (name, opens) in [("ca-sleep", false), ("ca-open-sleep", true)] {
                try await measure(name, repeats: 6, motion: 400) { _ in
                    let move = CABasicAnimation(keyPath: "position.x")
                    move.fromValue = 400; move.toValue = 700; move.duration = 0.3
                    dot.add(move, forKey: "probe")
                    CATransaction.flush()
                    if opens { dot.opacity = dot.opacity == 1 ? 0.99 : 1 }
                    usleep(100_000)
                }
            }
            dot.removeFromSuperlayer()
            // The same open-transaction stall, with the moving layer in a child window.
            let overlay = NSWindow(contentRect: NSRect(x: window.frame.minX, y: window.frame.minY, width: 800, height: 600),
                                   styleMask: .borderless, backing: .buffered, defer: false)
            overlay.isOpaque = false; overlay.backgroundColor = .clear; overlay.ignoresMouseEvents = true
            overlay.isReleasedWhenClosed = false
            overlay.contentView = NSView(); overlay.contentView?.wantsLayer = true
            window.addChildWindow(overlay, ordered: .above)
            let childDot = CALayer()
            childDot.frame = CGRect(x: 400, y: 300, width: 40, height: 40)
            childDot.backgroundColor = NSColor.systemBlue.cgColor
            overlay.contentView?.layer?.addSublayer(childDot)
            try await Task.sleep(for: .milliseconds(300))
            try await measure("ca-child-open-sleep", repeats: 6, motion: 400) { _ in
                let move = CABasicAnimation(keyPath: "position.x")
                move.fromValue = 400; move.toValue = 700; move.duration = 0.3
                childDot.add(move, forKey: "probe")
                CATransaction.flush()
                root.opacity = root.opacity == 1 ? 0.99 : 1
                usleep(100_000)
            }
            root.opacity = 1
            window.removeChildWindow(overlay); overlay.close()
            return
        }
        try await measure("idle") { _ in }
        try await measure("sidebar-toggle") { _ in store.toggleSidebar() }
        XCTAssertTrue(store.sidebarShown)
        try await measure("folder-toggle") { _ in store.toggleFolder(folder.id) }
        // A finger's scroll on the sidebar: one pixel-delta event per display tick, with
        // trackpad phases, straight to the scroll view (no real pointer involved).
        store.toggleFolder(folder.id)  // ten toggles left it closed: open it for a long list
        try await Task.sleep(for: .milliseconds(600))
        if let scroll = sidebarScrollView(in: window) {
            try await measure("sidebar-scroll", motion: 500) { i in
                let down = i.isMultiple(of: 2)
                @MainActor func send(_ phase: CGScrollPhase, _ dy: Int32) {
                    guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                           wheel1: dy, wheel2: 0, wheel3: 0) else { return }
                    cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase.rawValue))
                    let local = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
                    cg.location = CGPoint(x: window.frame.minX + local.x,
                                          y: (NSScreen.screens.first?.frame.height ?? 0) - (window.frame.minY + local.y))
                    if let event = NSEvent(cgEvent: cg) { scroll.scrollWheel(with: event) }
                }
                send(.began, down ? -6 : 6)
                probe.onTick = { n in
                    if n < 50 { send(.changed, down ? -6 : 6) }
                    else if n == 50 { send(.ended, 0); probe.onTick = nil }
                }
            }
            probe.onTick = nil
        } else {
            print("ANIMATION_SUITE case=sidebar-scroll missing-scroll-view")
        }
        let switchable = today.prefix(2).map(\.id)
        if switchable.count == 2 {
            try await measure("tab-switch", motion: 300, rest: 500) { i in store.current = switchable[i % 2] }
        }
        // A first visit restores each Space; time the walk once they are built.
        for _ in 1...2 {
            store.cycleSpace(1)
            try await Task.sleep(for: .milliseconds(1500))
        }
        store.cycleSpace(1)
        try await Task.sleep(for: .milliseconds(900))
        // Switching to and from the app. SwiftUI does the work on the news alone, so the
        // headless window need not really be key.
        try await measure("activation") { i in
            NotificationCenter.default.post(name: i.isMultiple(of: 2) ? NSWindow.didBecomeKeyNotification
                : NSWindow.didResignKeyNotification, object: window)
            host.perform(NSSelectorFromString("_windowChangedKeyState"))  // AppKit's half, down the view tree
        }
        try await measure("space-cycle", repeats: 9, motion: 500) { _ in store.cycleSpace(1) }
        try await measure("library-toggle", motion: 500) { _ in Library.toggle(.archived, in: store) }
        if store.libraryOpen { Library.close(store) }
        try await measure("palette-toggle") { _ in store.openPalette(.newTab) }
        store.palette = nil
        try await measure("tab-open-archive") { i in
            if i.isMultiple(of: 2) { store.newTab(wiki(2000 + i)) }
            else if let id = store.current { store.archive(id) }
        }
        // The floating sidebar sliding in over the page and back out (the edge hover).
        if store.sidebarShown { store.toggleSidebar() }
        try await Task.sleep(for: .milliseconds(900))
        try await measure("sidebar-peek") { i in store.sidebarPeeking = i.isMultiple(of: 2) }
        store.sidebarPeeking = false
        print("ANIMATION_SUITE case=total frames=\(totalFrames) dropped=\(totalDropped) mid=\(totalMid) dropped_pct=\(String(format: "%.2f", totalFrames == 0 ? 0 : 100 * Double(totalDropped) / Double(totalFrames))) cpu_ms=\(Int(totalCPU))")
    }

    /// The sidebar's own scroll view: the tallest scrolling list on the window's leading side.
    private func sidebarScrollView(in window: NSWindow) -> NSScrollView? {
        var found: [NSScrollView] = []
        func visit(_ view: NSView) {
            if let scroll = view as? NSScrollView, let doc = scroll.documentView,
               scroll.convert(scroll.bounds, to: nil).minX < 300,
               doc.frame.height > scroll.contentView.bounds.height + 50 { found.append(scroll) }
            view.subviews.forEach(visit)
        }
        window.contentView.map(visit)
        return found.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }

    /// Real articles, long and short, for a filled profile's tabs.
    private static let articles = """
        Animation Wikipedia Albert_Einstein Photosynthesis Roman_Empire Python_(programming_language)
        Mount_Everest Jazz Quantum_mechanics World_War_II Leonardo_da_Vinci Black_hole DNA
        Ottoman_Empire Coffee Moon Internet Ancient_Egypt Climate_change Shakespeare Bitcoin
        Amazon_rainforest Isaac_Newton Football Volcano Renaissance Mars Electricity Tea Chess
        Byzantine_Empire Plate_tectonics Beethoven Linux Great_Wall_of_China Evolution Vaccine
        Solar_System Istanbul Tokyo Paris London New_York_City Mathematics Philosophy Physics
        Chemistry Biology Economics Democracy Painting Architecture Opera Cinema Television
        Telephone Printing_press Steam_engine Airplane Bicycle Automobile Railway Ship Rocket
        Apollo_11 Hubble_Space_Telescope Milky_Way Big_Bang Higgs_boson Neutron_star Comet
        Tsunami Earthquake Hurricane Glacier Desert Coral_reef Rainforest Savanna Tundra
        Elephant Whale Penguin Honey_bee Octopus Wolf Eagle Dinosaur Shark Butterfly
        Mozart Bach Picasso Van_Gogh Michelangelo Rembrandt Galileo_Galilei Charles_Darwin
        Marie_Curie Nikola_Tesla Ada_Lovelace Alan_Turing Aristotle Plato Socrates Confucius
        Julius_Caesar Cleopatra Napoleon Genghis_Khan Alexander_the_Great Suleiman_the_Magnificent
        Silk_Road Industrial_Revolution French_Revolution Cold_War Moon_landing Olympic_Games
        Basketball Tennis Baseball Cricket Golf Swimming Marathon Cycling Skiing Surfing
        Bread Cheese Wine Chocolate Rice Pizza Sushi Pasta Olive_oil Spice
        Algebra Geometry Calculus Statistics Prime_number Pi Infinity Topology Graph_theory Cryptography
        Microprocessor Transistor Semiconductor Laser Radio Television_set Smartphone World_Wide_Web Email Search_engine
        Ocean River Lake Mountain Island Forest Cave Waterfall Canyon Valley
        """.split(whereSeparator: \.isWhitespace).map(String.init)
}
