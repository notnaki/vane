import XCTest
@testable import vane

@MainActor final class NativeSidebarStableOwnershipTests: XCTestCase {
    func testLockedRowIDsFollowTheCurrentShape() {
        var locked = Folder(name: "Locked")
        locked.requiresAuthentication = true
        let open = Folder(name: "Open"), tab = UUID().uuidString, nested = UUID().uuidString
        var shape = Pins()
        shape.entries = [.init(row: .folder(open)), .init(row: .folder(locked)),
                         .init(row: .tab(tab), parent: locked.id),
                         .init(row: .tab(nested), parent: open.id), .init(row: .tab(UUID().uuidString))]
        XCTAssertEqual(Feel02SidebarRowsCache.lockedRowIDs(in: shape), [tab])
        shape.entries[0].parent = locked.id
        XCTAssertEqual(Feel02SidebarRowsCache.lockedRowIDs(in: shape), [tab, open.id.uuidString, nested])
    }
}
