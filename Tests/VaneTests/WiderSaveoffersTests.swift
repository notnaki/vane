import Foundation
import XCTest
@testable import vane
@testable import VanePasswords

private final class Inserted: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}

final class WiderSaveoffersTests: XCTestCase {
    /// An Update offer whose saved login was deleted in the meantime asks again as a new
    /// save; Update used to fail with "not found" every time it was clicked.
    func testUpdateOfDeletedLoginTurnsIntoSaveReview() throws {
        let profile = UUID(), origin = PasswordOrigin(host: "deleted.invalid")
        var operations = Passwords.ReviewOperations()
        operations.snapshot = { _, _, _ in (nil as String?, nil as Passwords.Revision?) }
        operations.update = { _, _, _, _, _ in XCTFail("Update of a missing login reached Keychain") }
        operations.insert = { _, _, _, _ in XCTFail("Saved without a new review") }
        let offer = PendingSave(host: origin.host, account: "ada", password: "new", update: true)
        let outcome = try Passwords.reviewedSave(offer, origin: origin, account: "ada", password: "new",
                                                 profileID: profile, operations: operations)
        guard case .review(let again) = outcome else { return XCTFail("Expected a review, got \(outcome)") }
        XCTAssertFalse(again.update)
        let inserted = Inserted()
        operations.insert = { _, _, _, _ in inserted.set() }
        _ = try Passwords.reviewedSave(again, origin: origin, account: "ada", password: "new",
                                       profileID: profile, operations: operations)
        XCTAssertTrue(inserted.value)
    }
}
