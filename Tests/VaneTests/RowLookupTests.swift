import XCTest
@testable import vane

/// The per-snapshot row lookups must answer exactly what the per-row scans did.
@MainActor final class RowLookupTests: XCTestCase {
    func testFoldersByRowMatchesFolderHolding() {
        let outer = Folder(name: "Outer"), inner = Folder(name: "Inner")
        var shape = Pins()
        shape.entries = [
            .init(row: .tab("top"), parent: nil),
            .init(row: .folder(outer), parent: nil),
            .init(row: .tab("a"), parent: outer.id),
            .init(row: .folder(inner), parent: outer.id),
            .init(row: .tab("b"), parent: inner.id),
            // Malformed: a duplicate row and a parent that names a tab or nothing.
            .init(row: .tab("a"), parent: nil),
            .init(row: .tab("orphan"), parent: UUID()),
        ]
        let map = shape.foldersByRow()
        for id in shape.entries.map(\.id) {
            XCTAssertEqual(map[id]?.id, shape.folder(holding: id)?.id, id)
        }
        XCTAssertEqual(map["b"]?.id, inner.id)
        XCTAssertEqual(map["a"]?.id, outer.id, "The first occurrence wins, as index(of:) does")
    }

    func testSpaceFingerprintComparesByAddress() {
        let url = URL(string: "https://a.example/")!
        let data = Data("x".utf8)
        XCTAssertEqual(TabStore.fingerprint(tabURLs: [url], pinnedTabURLs: [], shapes: [data, nil]),
                       TabStore.fingerprint(tabURLs: [URL(string: url.absoluteString)!], pinnedTabURLs: [], shapes: [Data("x".utf8), nil]))
        XCTAssertNotEqual(TabStore.fingerprint(tabURLs: [url], pinnedTabURLs: [], shapes: [nil, nil]),
                          TabStore.fingerprint(tabURLs: [], pinnedTabURLs: [url], shapes: [nil, nil]))
    }
}
