import AppKit
import SwiftUI
import XCTest
@testable import vane

/// A folder whose child shares a native owner with a tab above it, as one dragged into the
/// folder does: SwiftUI rolls that child, since Core Animation can only carry owners whole.
@MainActor final class SidebarFolderToggleMotionTests: XCTestCase {
    @Observable final class Model { var rows: [SidebarRows.Row] = [] }

    struct Rows: View {
        let model: Model
        var body: some View {
            SpaceSectionsLayout {} rows: {
                NativeCachedSidebarBatchSectionRows(rows: model.rows, modelIDs: ["A", "B", "C", "D", "E", SidebarFolderToggleMotionTests.folderID.uuidString]) { row, _, _ in
                    Text(row.id).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(width: 240, height: 300)
        }
    }
    static let folderID = UUID()
    private static let pitch = Look.rowHeight + Look.rowGap

    private func rows(collapsed: Bool, tabs: [String] = ["A", "B", "D"]) -> [SidebarRows.Row] {
        var folder = Folder(name: "F")
        folder.id = Self.folderID
        folder.collapsed = collapsed
        var rows = tabs.map { SidebarRows.Row(visible: .init(entry: .init(row: .tab($0)), depth: 0), tab: nil) }
        rows.append(.init(visible: .init(entry: .init(row: .folder(folder)), depth: 0), tab: nil))
        if !collapsed {
            rows.append(.init(visible: .init(entry: .init(row: .tab("C"), parent: Self.folderID), depth: 1), tab: nil))
        }
        return rows
    }

    private var model: Model!
    private var hosting: NSHostingView<Rows>!

    /// D and C start as neighbours, then C goes into the folder: they keep their owner.
    private func start() {
        model = Model()
        model.rows = ["A", "B", "D", "C"].map { .init(visible: .init(entry: .init(row: .tab($0)), depth: 0), tab: nil) }
        hosting = NSHostingView(rootView: Rows(model: model))
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 240, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        addTeardownBlock { @MainActor in window.contentView = nil }
        run(0.5)
        Motion.list { model.rows = rows(collapsed: false) }
        run(1.5)
    }
    private func run(_ seconds: TimeInterval) {
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: seconds))
    }
    private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
    private func anchor(_ id: String) -> NativeSidebarRowLayoutView? {
        views(in: hosting).compactMap { $0 as? NativeSidebarRowLayoutView }.first { $0.rowID == id }
    }
    /// Where a row is laid out, from the section's top.
    private func top(_ id: String) -> CGFloat {
        guard let anchor = anchor(id), let section = section(of: anchor) else { return .nan }
        return anchor.convert(anchor.bounds, to: section).minY
    }
    private func carrier(of view: NSView) -> NativeSidebarBatchCarrier? {
        sequence(first: view, next: \.superview).compactMap { $0 as? NativeSidebarBatchCarrier }.first
    }
    private func section(of view: NSView) -> NSView? { carrier(of: view)?.superview }

    func testAnOpeningFoldersRowNeverCrossesTheRowsAboveIt() {
        start()
        XCTAssertTrue(anchor("C").flatMap(carrier) === anchor("D").flatMap(carrier), "the case under test")
        Motion.list { model.rows = rows(collapsed: true) }
        run(1.5)
        Motion.list { model.rows = rows(collapsed: false) }
        hosting.layoutSubtreeIfNeeded()
        var highest = CGFloat.infinity
        for _ in 0..<60 { run(0.01); highest = min(highest, top("C")) }
        XCTAssertGreaterThanOrEqual(highest, 3 * Self.pitch - 1, "rolls out from under its header")
        run(1)
        XCTAssertEqual(top("C"), 4 * Self.pitch, accuracy: 0.5)
    }

    func testReopeningMidFoldKeepsTheRowsAboveAndBringsTheChildBack() throws {
        start()
        Motion.list { model.rows = rows(collapsed: true) }
        run(0.15)
        Motion.list { model.rows = rows(collapsed: false) }
        run(0.05)
        let row = try XCTUnwrap(anchor("D")), owner = try XCTUnwrap(carrier(of: row))
        XCTAssertTrue(owner.bounds.contains(row.convert(row.bounds, to: owner)), "the tab above is not clipped away")
        run(1.5)
        XCTAssertEqual(top("C"), 4 * Self.pitch, accuracy: 0.5, "the child is not left folded")
    }

    /// Rolled up by SwiftUI, then opened on its own by Core Animation.
    func testAChildFoldedBySwiftUIOpensWhenItsOwnerIsCarried() {
        start()
        Motion.list { model.rows = rows(collapsed: true) }
        run(1.5)
        Motion.list { model.rows = rows(collapsed: true, tabs: []) }
        run(1.5)
        Motion.list { model.rows = rows(collapsed: false, tabs: []) }
        run(1.5)
        XCTAssertEqual(top("C"), Self.pitch, accuracy: 0.5)
    }

    /// The closing spring runs past its rest, and the section's clip with it: that must not
    /// shave the bottom off the last row's highlight.
    func testAClosingFoldersClipAlwaysCoversTheRowsThatStay() throws {
        start()
        Motion.list { model.rows = rows(collapsed: true) }
        run(0.05)
        XCTAssertEqual(try unclippedHeight(), 4 * Self.pitch - Look.rowGap, accuracy: 0.5)
    }

    /// Rows still arriving when another change lands are not all shown at once.
    func testAChangeMidUnfoldDoesNotUncoverTheRowsStillArriving() throws {
        start()
        Motion.list { model.rows = rows(collapsed: true) }
        run(1.5)
        Motion.list { model.rows = rows(collapsed: false) }
        run(0.05)
        Motion.list { model.rows = rows(collapsed: false, tabs: ["A", "B", "D", "E"]) }
        run(0.03)
        XCTAssertEqual(try unclippedHeight(), 4 * Self.pitch - Look.rowGap, accuracy: 0.5)
    }

    /// The part of the section its moving clip can never cut.
    private func unclippedHeight() throws -> CGFloat {
        let section = try XCTUnwrap(anchor("D").flatMap(section)), mask = try XCTUnwrap(section.layer?.mask)
        let still = (mask.sublayers ?? []).filter { $0.backgroundColor != nil && ($0.animationKeys() ?? []).isEmpty }
        return still.map(\.frame.maxY).max() ?? 0
    }

    override func setUp() async throws {
        TestEnvironment.prepare()
        let mode = BatterySaver.shared.mode
        BatterySaver.shared.setMode(.off)
        addTeardownBlock { @MainActor in BatterySaver.shared.setMode(mode) }
        try XCTSkipIf(Motion.reduced, "system Reduce Motion is on")
    }
}
