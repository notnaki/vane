import AppKit
import XCTest
@testable import vane

final class NativeSidebarResidentWindowTests: XCTestCase {
    private let pitch: CGFloat = 41
    private func viewport(_ first: CGFloat, _ rows: CGFloat = 10) -> CGRect {
        CGRect(x: 0, y: first * pitch, width: 240, height: rows * pitch)
    }
    private func assertCoverage(_ window: NativeSidebarResidentWindow, count: Int,
                                visible: CGRect, file: StaticString = #filePath, line: UInt = #line) {
        let intersecting = (0..<count).filter { index in
            CGFloat(index) * pitch < visible.maxY && CGFloat(index + 1) * pitch > visible.minY
        }
        for index in intersecting {
            XCTAssertTrue(window.range.contains(index), "missing visible row \(index) from \(window.range)", file: file, line: line)
        }
        XCTAssertGreaterThanOrEqual(window.range.lowerBound, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(window.range.upperBound, count, file: file, line: line)
        XCTAssertEqual(window.range.lowerBound % 8, 0, file: file, line: line)
        XCTAssertTrue(window.range.upperBound == count || window.range.upperBound % 8 == 0, "count=\(count) visible=\(visible) range=\(window.range)", file: file, line: line)
        let requiredBatches = Set(intersecting.map { $0 / 8 }).count
        let residentBatches = Set(window.range.map { $0 / 8 }).count
        if !intersecting.isEmpty {
            XCTAssertLessThanOrEqual(residentBatches, max(3, requiredBatches), file: file, line: line)
        } else {
            XCTAssertTrue(window.range.isEmpty, "count=\(count) visible=\(visible) range=\(window.range)", file: file, line: line)
        }
    }

    func testEveryFractionalForwardAndReverseViewportRemainsCovered() {
        var window = NativeSidebarResidentWindow(enabled: true)
        let forward = stride(from: CGFloat(-3), through: 102, by: 0.25).map { $0 }
        for first in forward + Array(forward.reversed()) {
            let visible = viewport(first)
            _ = window.update(count: 100, visible: visible, pitch: pitch)
            assertCoverage(window, count: 100, visible: visible)
        }
    }

    func testFastJumpsResizeTailAndModelShrinkNeverTradeCoverageForBudget() {
        var window = NativeSidebarResidentWindow(enabled: true)
        for (count, visible) in [(100, viewport(0)), (100, viewport(81.75)),
                                 (100, viewport(3, 45)), (100, viewport(80, 45)),
                                 (99, viewport(91)), (17, viewport(12)),
                                 (100, viewport(-5)), (0, viewport(0))] {
            _ = window.update(count: count, visible: visible, pitch: pitch)
            assertCoverage(window, count: count, visible: visible)
        }
    }

    func testFullyOutsideAndEmptyViewportHaveNoResidentGraphs() {
        var window = NativeSidebarResidentWindow(enabled: true)
        for visible in [viewport(-20, 5), viewport(110), viewport(30, 0)] {
            _ = window.update(count: 100, visible: visible, pitch: pitch)
            XCTAssertTrue(window.range.isEmpty)
        }
    }

    func testInvalidGeometryDoesNotReplaceLastValidRangeAndExtremeFiniteOffsetsClampBeforeIntConversion() {
        var window = NativeSidebarResidentWindow(enabled: true)
        _ = window.update(count: 100, visible: viewport(32), pitch: pitch)
        let valid = window.range
        for invalidPitch in [CGFloat.zero, -1, .nan, .infinity] {
            XCTAssertFalse(window.update(count: 100, visible: viewport(80), pitch: invalidPitch))
            XCTAssertEqual(window.range, valid)
        }
        for y in [CGFloat.nan, .infinity, -.infinity] {
            XCTAssertFalse(window.update(count: 100,
                visible: CGRect(x: 0, y: y, width: 240, height: 410), pitch: pitch))
            XCTAssertEqual(window.range, valid)
        }
        for y in [CGFloat.greatestFiniteMagnitude, -CGFloat.greatestFiniteMagnitude] {
            _ = window.update(count: 100,
                visible: CGRect(x: 0, y: y, width: 240, height: 410), pitch: pitch)
            XCTAssertTrue(window.range.isEmpty)
        }
        _ = window.update(count: -100, visible: viewport(0), pitch: pitch)
        XCTAssertEqual(window.range, 0..<0)
    }

}
