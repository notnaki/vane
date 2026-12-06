import CoreGraphics

/// A normal sidebar drag picks the nearest gap. Option-drag additionally offers a split
/// in the middle of a row; ordinary reordering never has to aim at a narrow edge.
enum Landing {
    /// A place in one section's rows, counted as they are drawn: `index` 0 is the first row.
    /// The section is part of it because Today and Pinned are two lists whose indices would
    /// otherwise collide.
    struct Spot: Equatable, Sendable {
        var kind: TabKind
        var index: Int
    }

    /// Which part of a row the pointer is in.
    enum Band: Equatable, Sendable { case before, onto, after }

    /// The whole row offers before/after unless the user explicitly requests a split.
    nonisolated static func band(y: CGFloat, height: CGFloat, splitting: Bool = false) -> Band {
        guard height > 0 else { return splitting ? .onto : .before }
        if !splitting { return y < height / 2 ? .before : .after }
        if y < height / 4 { return .before }
        if y >= height * 3 / 4 { return .after }
        return .onto
    }

    /// Which pane of the split the dragged tab becomes: the first, or the one after it.
    enum Side: Equatable, Sendable { case leading, trailing }

    /// Which half of the row the pointer is in, and so which side of the target the dragged
    /// tab takes: the left half of a row makes it the leading pane (left, or top when the
    /// split is stacked), the right half the trailing one. There is no middle — the middle
    /// of the row is what said "split" in the first place — and a pointer exactly half way
    /// takes the trailing side, the same way `band` resolves the boundary between two of its
    /// three.
    ///
    /// `rtl` mirrors it: a right-to-left window draws the leading pane on the *right*, so the
    /// left half of the row there is asking for the trailing one. The x is the view's own,
    /// which counts up to the right whichever way the window reads.
    nonisolated static func side(x: CGFloat, width: CGFloat, rtl: Bool = false) -> Side {
        guard width > 0 else { return .leading }
        return (x < width / 2) != rtl ? .leading : .trailing
    }

    /// Which physical end of the row the lit half is drawn at — true for the left — once
    /// SwiftUI has resolved the alignment the row draws it with. `.leading` is the window's
    /// leading edge, not the screen's, so it is the *right* of the row in a right-to-left
    /// window; `side` mirrors too, and the two mirrors cancel, which is the point: the half
    /// that lights is always the half the pointer is in.
    ///
    /// Not called by the row — the row hands SwiftUI a `.leading`/`.trailing` alignment and
    /// SwiftUI does this. It is here so the round trip from a pointer to a lit half can be
    /// proved offline, and so a sign error in `side` cannot pass unnoticed in a layout
    /// nobody on the team reads in.
    nonisolated static func drawsLeft(_ side: Side, rtl: Bool) -> Bool { (side == .leading) != rtl }

    /// Where the dragged row ends up if the pointer is at `band` of the row at `row`, while
    /// the dragged row itself sits at `source` in the same section — or nil when nothing
    /// should move. Three things are not a move: the middle of a row (that is a split), the
    /// dragged row's own slot, and the two edges either side of that slot, which are where
    /// it already is. `source` nil is a row from the *other* section, which has no slot here
    /// and so no place that is not a move.
    ///
    /// The source stays fixed throughout the drag; adjacent gaps suppress redundant feedback.
    nonisolated static func move(row: Int, band: Band, source: Int?) -> Int? {
        guard band != .onto, row >= 0 else { return nil }
        let landing = band == .before ? row : row + 1
        guard let source else { return landing }
        guard landing != source, landing != source + 1 else { return nil }
        return landing > source ? landing - 1 : landing
    }

    /// How many more tabs a split of `panes` will take. One is a plain tab, which becomes a
    /// split of two; `Split.maxPanes` is the ceiling, and a full one is not an offer at all.
    nonisolated static func roomToSplit(panes: Int) -> Int { max(0, Split.maxPanes - panes) }
}

// MARK: - check

