import AppKit
import SwiftUI
import XCTest
@testable import vane

final class SpaceStripLayoutTests: XCTestCase {
    @MainActor func testSidebarPinsWrapOnlyWhenNeeded() {
        for mode in [SidebarToolPreferences.Pins.separate, .menu] {
            XCTAssertEqual(SidebarPageActions.inlineWidth(pins: 1, width: 300, target: 32, layout: mode), 0)
        }
        XCTAssertEqual(SidebarPageActions.inlineWidth(pins: 0, width: 228, target: 32), 0)
        XCTAssertEqual(SidebarPageActions.inlineWidth(pins: 1, width: 228, target: 32), 40)
        XCTAssertEqual(SidebarPageActions.inlineWidth(pins: 1, width: 164, target: 32), 0)
        XCTAssertEqual(SidebarPageActions.inlineWidth(pins: 3, width: 228, target: 32), 0)
        XCTAssertEqual(SidebarPageActions.inlineWidth(pins: 3, width: 300, target: 32), 104)
    }

    func testCountsSpaceTabsNotSharedFavourites() {
        XCTAssertEqual(SpaceTabCount([]).label, "0 Tabs")
        XCTAssertEqual(SpaceTabCount([.favourite, .pinned]).label, "1 Tab")
        XCTAssertEqual(SpaceTabCount([.today, .today, .pinned, .favourite]).label, "3 Tabs")
    }

    func testLeadingToolbarKeepsSpaceControlRegardlessOfDockedSidebar() {
        // Docking does not participate in placement. Only an overlapping preview reserves the slot.
        XCTAssertEqual(ToolbarSpacePlacement(leads: true, peeking: false, library: false), .visible)
        XCTAssertEqual(ToolbarSpacePlacement(leads: true, peeking: true, library: false), .reserved)
        XCTAssertEqual(ToolbarSpacePlacement(leads: true, peeking: true, library: true), .visible)
        XCTAssertEqual(ToolbarSpacePlacement(leads: false, peeking: false, library: false), .absent)
    }

    @MainActor func testAddressSlotCentersBetweenUnequalGroups() {
        let row = MainToolbarRow(spacing: 8)
        for (lead, trail) in [(92, 48), (48, 92)] {
            let frame = row.addressSlot(width: 900, lead: CGFloat(lead), trail: CGFloat(trail))
            XCTAssertEqual(frame.midX, 450)
            XCTAssertEqual(frame.width, 700)
        }
    }

    @MainActor func testSpaceChipDoesNotCrowdOutTheAddress() {
        let row = MainToolbarRow(spacing: 8)
        let slot = row.addressSlot(width: 764, lead: 380, trail: 210)
        XCTAssertEqual(slot.minX, 388)
        XCTAssertEqual(slot.width, 140)
        XCTAssertLessThanOrEqual(slot.maxX, 764 - 210 - 8)
        let narrow = row.addressSlot(width: 450, lead: 210, trail: 180)
        XCTAssertEqual(narrow.width, 44)
        XCTAssertEqual(row.addressSlot(width: 1050, lead: 380, trail: 210).midX, 525)
    }

    @MainActor func testGlassFieldKeepsEqualGuttersWithUnevenGroups() {
        XCTAssertEqual(ToolbarDensity(width: 180, lights: true), .menuOnly)
        XCTAssertEqual(ToolbarDensity(width: 260, lights: false), .compact)
        XCTAssertEqual(ToolbarDensity(width: 490, lights: true), .compact)
        XCTAssertEqual(ToolbarDensity(width: 490, lights: false), .full)
        let row = MainToolbarRow(spacing: 8, fillsAddress: true)
        for (lead, trail) in [(380, 210), (95, 250)] {
            let slot = row.addressSlot(width: 1050, lead: CGFloat(lead), trail: CGFloat(trail))
            XCTAssertEqual(slot.minX, CGFloat(lead + 8))
            XCTAssertEqual(slot.maxX, CGFloat(1050 - trail - 8))
        }
        XCTAssertEqual(row.addressSlot(width: 260, lead: 155, trail: 130).width, 0)
    }

    @MainActor func testMacFloatingSurfaceHonorsOptionalGlass() {
        TestEnvironment.prepare()
        let previous = Look.mac ? "mac" : (Look.streamlined ? "streamlined" : "default")
        defer { Look.interfaceStyle.update(previous) }
        var materialFallbacks = 0
        func fallback(_ content: Color) -> Color {
            materialFallbacks += 1
            return content
        }

        Look.interfaceStyle.update("mac")
        _ = Color.clear.floatingSurface(Rectangle(), macGlass: false, arc: fallback)
        XCTAssertEqual(materialFallbacks, 1)
        _ = Color.clear.floatingSurface(Rectangle(), macGlass: true, arc: fallback)
        _ = Color.clear.floatingSurface(Rectangle(), arc: fallback)
        XCTAssertEqual(materialFallbacks, 1, "Mac glass must not stack the material fallback")

        Look.interfaceStyle.update("default")
        _ = Color.clear.floatingSurface(Rectangle(), macGlass: true, arc: fallback)
        XCTAssertEqual(materialFallbacks, 2, "Other styles still provide their own surface")
    }

    func testToolbarMakesRoomForWindowControls() {
        for lights in [true, false] {
            let inset: CGFloat = lights ? 120 : 0
            XCTAssertEqual(ToolbarSpaceSize(width: 259 + inset, lights: lights), .hidden)
            XCTAssertEqual(ToolbarSpaceSize(width: 260 + inset, lights: lights), .icon)
            XCTAssertEqual(ToolbarSpaceSize(width: 459 + inset, lights: lights), .icon)
            XCTAssertEqual(ToolbarSpaceSize(width: 659 + inset, lights: lights), .icon)
            XCTAssertEqual(ToolbarSpaceSize(width: 660 + inset, lights: lights), .counted)
        }
    }

    func testDockingSidebarRetainsSpaceControlAsToolbarGetsNarrower() {
        XCTAssertEqual(ToolbarSpaceSize(width: 940, lights: true), .counted)
        XCTAssertEqual(ToolbarSpaceSize(width: 700, lights: false), .counted)
        XCTAssertEqual(ToolbarSpaceSize(width: 400, lights: false), .icon)
    }

    @MainActor
    func testHeadingKeepsSpaceNameAtCompactWidths() throws {
        for total in [0, 1, 10, 123] {
            let count = SpaceTabCount(Array(repeating: TabKind.today, count: total))
            for width in [70, 220] {
                let text = SpaceHeadingText(name: "Personal", count: count)
                    .frame(width: CGFloat(width), height: 32)
                let pixels = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: text).cgImage))
                func hasInk(_ columns: Range<Int>) -> Bool {
                    columns.contains { x in
                        (0..<pixels.pixelsHigh).contains { y in (pixels.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 }
                    }
                }
                XCTAssertTrue(hasInk(0..<30), "Missing leading text for \(total) tabs at \(width)pt")
                XCTAssertTrue(hasInk(32..<width), "Do not replace the Space name with digits")
            }
        }
    }

    func testIconScaleResizesIconsAndDotsOnly() {
        let base = SpaceStripLayout(count: 3, availableWidth: 200)
        let large = SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 1.5)
        XCTAssertEqual(base.iconSize, 12)
        XCTAssertEqual(large.iconSize, 18)
        XCTAssertEqual(large.dotSize, 12)
        // Targets and spacing stay put, so the footer keeps its height and click areas.
        XCTAssertEqual(large.itemWidth, base.itemWidth)
        XCTAssertEqual(large.buttonSize, base.buttonSize)
    }

    func testIconScaleIsClampedToItsRange() {
        XCTAssertEqual(SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 9).iconSize,
                       SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 1.6).iconSize)
        XCTAssertEqual(SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 0).iconSize,
                       SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 0.8).iconSize)
        // The largest icon still fits inside its button.
        let largest = SpaceStripLayout(count: 3, availableWidth: 200, iconScale: 1.6)
        XCTAssertLessThan(largest.iconSize, largest.buttonSize)
    }

    func testScaledIconsStayInsideNarrowSlots() {
        // Ten Spaces at the standard sidebar width leave ~13pt slots.
        for count in [5, 10] {
            let layout = SpaceStripLayout(count: count, availableWidth: count == 5 ? 68 : 132, iconScale: 1.6)
            XCTAssertLessThan(layout.iconSize, layout.itemWidth)
            XCTAssertLessThan(layout.dotSize, layout.itemWidth)
        }
        // The default scale is untouched by the cap.
        XCTAssertEqual(SpaceStripLayout(count: 10, availableWidth: 132).iconSize, 10)
        XCTAssertEqual(SpaceStripLayout(count: 7, availableWidth: 132).dotSize, 6.4, accuracy: 0.001)
    }
}
