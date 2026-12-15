import AppKit
import SwiftUI
import XCTest
@testable import vane

extension XCTestCase {
    /// Runs the loop until `done`: a slow runner can take more than one short turn to land an update.
    @MainActor func settle(until done: () -> Bool) {
        let end = Date().addingTimeInterval(2)
        while !done(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }
}

@MainActor final class NativeBottomRowTests: XCTestCase {
    private var spaces: [Space] = []

    private func fixture(count: Int = 3) -> TabStore {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let manager = ProfileManager.shared
        let profile = manager.create(name: "Bottom row").id
        spaces = (0..<count).map { Space(name: "Row \($0)", profileID: profile) }
        XCTAssertTrue(manager.saveSpaces(spaces, for: profile))
        let store = TabStore(profileID: profile, space: spaces[0], session: [])
        store.sharingReady = false
        addTeardownBlock { @MainActor in
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(store.tabs)
            try await NativeFixtureProfileCleanup.release([profile])
            _ = manager.delete(profile)
        }
        return store
    }

    private func mount(_ store: TabStore, width: CGFloat = Look.sidebarWidth - Look.inset * 2, macDock: Bool = false)
        -> (NSWindow, NSView, NativeBottomRowView) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 60), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        store.window = window
        let presentation = SpaceFooterPresentation()
        presentation.activate(store)
        let host = NSHostingView(rootView: NativeBottomRow(store: store, downloadsHover: DownloadsHover(),
                                                           hasPreviewItems: false, preparePreview: { false },
                                                           macDock: macDock)
            .frame(width: width)
            .frame(height: Look.footer)
            .environment(\.spaceFooterPresentation, presentation)
            .frame(maxWidth: .infinity, maxHeight: .infinity))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        settle()
        let row = Self.find(in: host)
        XCTAssertNotNil(row)
        addTeardownBlock { @MainActor in
            window.contentView = nil
            store.window = nil
            _ = presentation
        }
        return (window, host, row ?? NativeBottomRowView())
    }

    private static func find(in view: NSView) -> NativeBottomRowView? {
        if let row = view as? NativeBottomRowView { return row }
        return view.subviews.lazy.compactMap { find(in: $0) }.first
    }

    /// Lets the row's after-the-turn reads land.
    private func settle() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }

    private func ours(_ strip: NativeSpaceStripView) -> [NativeSpaceDotView] {
        let ids = Set(spaces.map(\.id))
        return strip.dots.filter { ids.contains($0.space.id) }
    }

    /// `[Library] [strip] [+]`, `Look.inset` apart, the buttons overhanging the footer.
    func testRowLaysOutLibraryStripAndCreateAsTheHStackDid() {
        let store = fixture()
        let (_, host, row) = mount(store)
        let width = row.bounds.width
        XCTAssertEqual(row.bounds.height, Look.footerControl)
        XCTAssertEqual(row.libraryHost.frame, CGRect(x: 0, y: 0, width: Look.footerControl, height: Look.footerControl))
        XCTAssertEqual(row.newSpaceHost.frame.maxX, width, accuracy: 0.5)
        XCTAssertEqual(row.strip.frame.minX, Look.footerControl + Look.inset)
        XCTAssertEqual(row.strip.frame.maxX, width - Look.footerControl - Look.inset, accuracy: 0.5)
        XCTAssertEqual(row.strip.frame.height, Look.footer)
        // The row sits centred on the footer's frame.
        let frame = row.convert(row.bounds, to: host)
        XCTAssertEqual(frame.height, Look.footerControl)
        XCTAssertEqual(row.strip.layout.count, row.strip.dots.count)
        let item = row.strip.layout.itemWidth
        let dots = row.strip.dots
        for (a, b) in zip(dots, dots.dropFirst()) { XCTAssertEqual(b.frame.minX - a.frame.minX, item, accuracy: 0.5) }
        // Centred in the strip while it does not overflow.
        if let first = dots.first, let last = dots.last, !row.strip.layout.scrolls {
            XCTAssertEqual(first.frame.minX, row.strip.bounds.width - last.frame.maxX, accuracy: 0.5)
        }
    }

    /// Markers land on the pixels SwiftUI's row gave them (measured side by side): each is
    /// rounded once from where the HStack put it, and an overflowing strip's content is
    /// whole pixels wide with the HStack centred in it.
    private func markers(count: Int, width: CGFloat = Look.sidebarWidth - Look.inset * 2) throws -> [CGFloat] {
        // The strip is every profile's Spaces: any that another test left count toward the row.
        TestEnvironment.prepare()
        let others = ProfileManager.shared.allSpaces.count
        XCTAssertLessThan(others, count)
        let store = fixture(count: count - others)
        let (window, _, row) = mount(store, width: width)
        // ponytail: measured on a Retina screen; a 1x runner rounds to whole points.
        try XCTSkipUnless(window.backingScaleFactor == 2, "Pixels were measured at 2x")
        XCTAssertEqual(row.strip.dots.count, count)
        return row.strip.dots.map { $0.marker.convert($0.marker.bounds, to: row).minX }
    }

    func testNarrowStripMarkersSitOnTheSwiftUIRowsPixels() throws {
        let markers = try markers(count: 3, width: SidebarWidth.minimum - Look.inset * 2)
        XCTAssertEqual(markers, [45.5, 68, 90.5])
    }

    func testCompactStripMarkersSitOnTheSwiftUIRowsPixels() throws {
        let markers = try markers(count: 7)
        XCTAssertEqual(markers, [44.5, 63.5, 82, 101, 120, 138.5, 157.5])
    }

    func testOverflowingStripMarkersSitOnTheSwiftUIRowsPixels() throws {
        let markers = try markers(count: 14)
        XCTAssertEqual(Array(markers.prefix(5)), [41.5, 55, 68, 81.5, 94.5])
    }

    /// The strip lists the Spaces in order; a switch moves selection without rebuilding a dot.
    func testDotsFollowTheStripAndTheSpaceOnScreen() {
        let store = fixture()
        let (_, _, row) = mount(store)
        let dots = ours(row.strip)
        XCTAssertEqual(dots.map(\.space.id), spaces.map(\.id))
        XCTAssertEqual(dots.map { $0.accessibilityLabel() }, spaces.map(\.name))
        XCTAssertEqual(dots.map { $0.isAccessibilitySelected() }, [true, false, false])
        XCTAssertEqual(dots[1].accessibilityRole(), .button)
        XCTAssertEqual(dots[1].accessibilityHelp(), "Switches to this space.")
        XCTAssertNotNil(dots[1].contextMenu(), "VoiceOver's Show Menu reaches the Space's menu")
        XCTAssertEqual(row.strip.content.accessibilityLabel(), "Spaces")
        let hosts = (row.libraryHost.rootView.inputs, row.newSpaceHost.rootView.inputs)

        store.switchTo(space: spaces[2])
        settle()
        XCTAssertEqual(store.currentSpaceID, spaces[2].id)
        let after = ours(row.strip)
        XCTAssertTrue(after.elementsEqual(dots, by: ===), "A switch keeps every dot")
        XCTAssertEqual(after.map { $0.isAccessibilitySelected() }, [false, false, true])
        XCTAssertEqual(row.libraryHost.rootView.inputs, hosts.0, "A switch does not touch the Library's host")
        XCTAssertEqual(row.newSpaceHost.rootView.inputs, hosts.1, "Nor the + host")
    }

    /// A renamed or added Space reaches the strip after the turn.
    func testStripFollowsSavedSpaces() {
        let store = fixture()
        let (_, _, row) = mount(store)
        var renamed = spaces
        renamed[1].name = "Renamed"
        renamed.append(Space(name: "Added", profileID: store.profileID))
        XCTAssertTrue(ProfileManager.shared.saveSpaces(renamed, for: store.profileID))
        spaces = renamed
        settle { ours(row.strip).map(\.space.id) == renamed.map(\.id) }
        let dots = ours(row.strip)
        XCTAssertEqual(dots.map(\.space.id), renamed.map(\.id))
        XCTAssertEqual(dots[1].accessibilityLabel(), "Renamed")
    }

    /// The pull's dot stands after the strip while a Space is being made.
    func testCreatingASpaceAddsTheNewDot() {
        let store = fixture()
        let (_, _, row) = mount(store)
        XCTAssertTrue(row.strip.newDot.isHidden)
        let count = row.strip.layout.count
        store.creatingSpace = true
        settle { !row.strip.newDot.isHidden }
        XCTAssertFalse(row.strip.newDot.isHidden)
        XCTAssertEqual(row.strip.layout.count, count + 1)
        XCTAssertTrue(row.strip.newDot.isAccessibilityElement())
        XCTAssertEqual(row.strip.newDot.slot.minX, row.strip.dots.last?.slot.maxX ?? -1, accuracy: 0.5)
        store.creatingSpace = false
        settle { row.strip.layout.count == count }
        XCTAssertEqual(row.strip.layout.count, count)
        XCTAssertFalse(row.strip.newDot.isAccessibilityElement())
    }

    /// Many Spaces overflow: the strip scrolls, with the Space on screen in its middle.
    func testOverflowingStripScrollsToTheSpaceOnScreen() {
        let store = fixture(count: 14)
        let (_, _, row) = mount(store)
        let strip = row.strip
        XCTAssertTrue(strip.layout.scrolls)
        XCTAssertTrue(store.spaceGesture.scrollingFooter === strip.scroll)
        XCTAssertGreaterThan(strip.content.frame.width, strip.bounds.width)
        store.switchTo(space: spaces[7])
        settle()
        RunLoop.current.run(until: Date().addingTimeInterval(Look.quickSeconds + 0.1))
        guard let dot = strip.dots.first(where: { $0.space.id == spaces[7].id }) else { return XCTFail("No dot") }
        let clip = strip.scroll.contentView.bounds
        let limit = strip.content.frame.width - clip.width
        XCTAssertEqual(clip.minX, min(limit, max(0, dot.slot.midX - clip.width / 2)), accuracy: 1)
    }

    /// Only the controls take the pointer: the row's bare ground drags the window.
    func testOnlyTheControlsTakeThePointer() {
        let store = fixture()
        let (_, host, row) = mount(store)
        guard let dot = row.strip.dots.first else { return XCTFail("No dot") }
        let middle = dot.convert(NSPoint(x: dot.bounds.midX, y: dot.bounds.midY), to: host.superview)
        XCTAssertTrue(host.superview?.hitTest(middle) === dot)
        let gap = row.convert(NSPoint(x: Look.footerControl + Look.inset / 2, y: Look.footerControl / 2),
                              to: host.superview)
        XCTAssertFalse(host.superview?.hitTest(gap)?.isDescendant(of: row) ?? false)
        let library = row.convert(NSPoint(x: Look.footerControl / 2, y: Look.footerControl / 2), to: host.superview)
        XCTAssertTrue(host.superview?.hitTest(library)?.isDescendant(of: row.libraryHost) ?? false)
    }

    /// An open panel quiets every dot's tooltip, and only its own dot's host hears the theme.
    func testPanelsQuietTooltipsAndOnlyAnOpenDotHearsTheTheme() {
        let store = fixture()
        let (_, _, row) = mount(store)
        let dots = ours(row.strip)
        XCTAssertTrue(dots.allSatisfy { $0.tooltip.enabled })
        row.strip.panels.icons = dots[1].space.id
        settle { dots.allSatisfy { !$0.tooltip.enabled } }
        XCTAssertTrue(dots.allSatisfy { !$0.tooltip.enabled })
        row.strip.panels.icons = nil
        settle { dots.allSatisfy { $0.tooltip.enabled } }
        XCTAssertTrue(dots.allSatisfy { $0.tooltip.enabled })
        XCTAssertTrue(dots.allSatisfy { $0.shell.rootView.inputs.environment.theme == SpaceChromeTheme() })
    }

    /// A private window has no Spaces: the strip and `+` are not there, the Library is.
    func testPrivateWindowKeepsOnlyTheLibrary() {
        TestEnvironment.prepare()
        let store = TabStore(isPrivate: true, session: [])
        store.sharingReady = false
        addTeardownBlock { @MainActor in
            store.dropStashes()
            TabStore.all.removeAll { $0 === store }
            SharedTabs.release(store.tabs)
        }
        let (_, _, row) = mount(store)
        XCTAssertTrue(row.strip.isHidden)
        XCTAssertTrue(row.newSpaceHost.isHidden)
        XCTAssertFalse(row.libraryHost.isHidden)
        XCTAssertTrue(row.strip.dots.isEmpty)
    }

    /// Mac style's footer: the Spaces alone, in a glass dock as wide as they are and centred,
    /// with a bubble behind the one on screen that moves with the selection.
    func testMacDockHoldsOnlyTheSpacesAndMarksTheCurrentOne() throws {
        let store = fixture()
        let (_, _, row) = mount(store, macDock: true)
        settle { row.strip.frame.width == row.strip.fittedWidth }
        XCTAssertTrue(row.libraryHost.isHidden)
        XCTAssertTrue(row.newSpaceHost.isHidden)
        let glass = try XCTUnwrap(row.dockGlass)
        XCTAssertFalse(glass.isHidden)
        let item = row.strip.layout.itemWidth
        XCTAssertEqual(row.strip.frame.width, item * CGFloat(row.strip.dots.count), accuracy: 0.5)
        XCTAssertEqual(glass.frame, row.strip.frame.insetBy(dx: -Look.macCapsuleInset, dy: 0))
        XCTAssertEqual(glass.frame.midX, row.bounds.midX, accuracy: 0.5)

        func marked() -> UUID? { row.strip.dots.first { $0.slot.contains(row.strip.bubble.frame) }?.space.id }
        XCTAssertEqual(marked(), spaces[0].id)
        store.switchTo(space: spaces[2])
        settle { marked() == self.spaces[2].id }
        XCTAssertEqual(marked(), spaces[2].id)

        // Create stands elsewhere, so the new Space's editor has one button to hang off.
        store.editingSpace = spaces[1].id
        settle()
        XCTAssertNil(row.newSpaceHost.rootView.inputs.store)
        store.editingSpace = nil

        // A Space added later widens the dock around it, with nothing left scrolled away.
        let count = row.strip.dots.count
        spaces.append(Space(name: "Row 3", profileID: store.profileID))
        XCTAssertTrue(ProfileManager.shared.saveSpaces(spaces, for: store.profileID))
        let wide = row.strip.layout.itemWidth * CGFloat(count + 1)
        settle { row.strip.dots.count == count + 1 && abs(row.strip.frame.width - wide) < 0.5 }
        XCTAssertEqual(row.strip.dots.count, count + 1)
        XCTAssertEqual(row.strip.frame.width, wide, accuracy: 0.5)
        XCTAssertEqual(glass.frame.midX, row.bounds.midX, accuracy: 0.5)
        XCTAssertEqual(row.strip.scroll.contentView.bounds.minX, 0)
        XCTAssertEqual(marked(), spaces[2].id)

        // Losing room while it slides for another Space: it still ends centred in what is left.
        spaces.append(Space(name: "Row 4", profileID: store.profileID))
        XCTAssertTrue(ProfileManager.shared.saveSpaces(spaces, for: store.profileID))
        settle { row.strip.dots.count == count + 2 }
        row.setFrameSize(NSSize(width: row.frame.width - 60, height: row.frame.height))
        row.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(glass.frame, row.strip.frame.insetBy(dx: -Look.macCapsuleInset, dy: 0))
        XCTAssertEqual(glass.frame.midX, row.bounds.midX, accuracy: 0.5)
        XCTAssertLessThanOrEqual(glass.frame.maxX, row.bounds.maxX)
    }

    /// More Spaces than the dock has room for: losing room keeps the one on screen in sight,
    /// and the dock follows at once, even over a slide that was still running.
    func testMacDockKeepsTheCurrentSpaceInSightAsItsRoomChanges() throws {
        let store = fixture()
        spaces += (3..<12).map { Space(name: "Row \($0)", profileID: store.profileID) }
        XCTAssertTrue(ProfileManager.shared.saveSpaces(spaces, for: store.profileID))
        let (window, _, row) = mount(store, macDock: true)
        let last = try XCTUnwrap(row.strip.dots.last?.space)
        store.switchTo(space: last)
        let clip = row.strip.scroll.contentView
        settle { row.strip.dots.last.map { $0.here && $0.slot.maxX <= clip.bounds.maxX + 1 } == true }
        XCTAssertTrue(row.strip.layout.scrolls)

        func inSight(_ message: String, line: UInt = #line) throws {
            let dot = try XCTUnwrap(row.strip.dots.first { $0.here })
            let seen = row.strip.scroll.contentView.bounds
            XCTAssertLessThanOrEqual(dot.slot.maxX, seen.maxX + 1, message, line: line)
            XCTAssertGreaterThanOrEqual(dot.slot.minX, seen.minX - 1, message, line: line)
        }
        try inSight("at first")
        let glass = try XCTUnwrap(row.dockGlass)
        for (index, width) in [row.frame.width - 40, row.frame.width - 70, row.frame.width].enumerated() {
            // Each from a glide towards the other end that has only begun.
            let space = index.isMultiple(of: 2) ? spaces[0] : last
            store.switchTo(space: space)
            settle { row.strip.dots.first { $0.here }?.space.id == space.id }
            row.setFrameSize(NSSize(width: width, height: row.frame.height))
            row.layoutSubtreeIfNeeded()
            XCTAssertEqual(row.strip.frame.width, width - Look.macCapsuleInset * 2, accuracy: 0.5)
            XCTAssertEqual(glass.frame, row.strip.frame.insetBy(dx: -Look.macCapsuleInset, dy: 0))
            let dot = try XCTUnwrap(row.strip.dots.first { $0.here })
            settle { dot.slot.minX >= clip.bounds.minX - 1 && dot.slot.maxX <= clip.bounds.maxX + 1 }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            try inSight("at \(width)")
            XCTAssertLessThanOrEqual(clip.bounds.maxX, row.strip.content.frame.width + 1, "scrolled past the end at \(width)")
        }
        _ = window
    }
}
