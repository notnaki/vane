import SwiftUI

/// GitHub's mark, as a shape. It goes on the folder's glyph, on the rows inside it and in
/// the callout, which is where Arc puts it too — the folder is a GitHub folder, and a branch
/// glyph only ever said "a git host somewhere".
///
/// ponytail: a `Shape`, not a bundled asset. Octicons' own `mark-github-24` path (MIT,
/// github/octicons), converted once into absolute curves in the unit square, is one file
/// with no resource bundle, no `Package.swift` `resources:` entry, no @2x and no image to
/// decode — and it takes the foreground colour, which is the whole reason the same mark can
/// be an orange badge on a failing folder and ink everywhere else.
///
/// Drawn into the largest square the rect holds, centred, so a caller only says how big.
/// GitHub's merged pull request mark: two commits on a line, a branch curving in from the
/// third. Drawn on a 16-point grid like the octicon, stroked by the caller.
struct MergedMark: Shape {
    func path(in rect: CGRect) -> Path {
        let k = min(rect.width, rect.height) / 16
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * k, y: rect.minY + y * k) }
        let r = 1.9 * k
        var path = Path()
        for (x, y) in [(4.5, 3.5), (4.5, 12.5), (11.5, 10)] as [(CGFloat, CGFloat)] {
            path.addEllipse(in: CGRect(x: p(x, y).x - r, y: p(x, y).y - r, width: r * 2, height: r * 2))
        }
        path.move(to: p(4.5, 5.4)); path.addLine(to: p(4.5, 10.6))
        path.move(to: p(4.5, 5.4)); path.addQuadCurve(to: p(9.6, 10), control: p(4.5, 10))
        return path
    }
}

/// GitHub's closed pull request mark: the branch's two commits on the left, a cross over
/// the right-hand commit where the pull request would have landed.
struct ClosedMark: Shape {
    func path(in rect: CGRect) -> Path {
        let k = min(rect.width, rect.height) / 16
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * k, y: rect.minY + y * k) }
        let r = 1.9 * k
        var path = Path()
        for (x, y) in [(4, 3.5), (4, 12.5), (12, 12.5)] as [(CGFloat, CGFloat)] {
            path.addEllipse(in: CGRect(x: p(x, y).x - r, y: p(x, y).y - r, width: r * 2, height: r * 2))
        }
        path.move(to: p(4, 5.4)); path.addLine(to: p(4, 10.6))
        path.move(to: p(12, 7.5)); path.addLine(to: p(12, 10.6))
        path.move(to: p(10.3, 1.8)); path.addLine(to: p(13.7, 5.2))
        path.move(to: p(13.7, 1.8)); path.addLine(to: p(10.3, 5.2))
        return path
    }
}

struct GitHubMark: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let ox = rect.minX + (rect.width - side) / 2
        let oy = rect.minY + (rect.height - side) / 2
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: ox + x * side, y: oy + y * side)
        }
        var p = Path()
        p.move(to: at(0.5, 0.0123))
        p.addCurve(to: at(0, 0.5123),
                   control1: at(0.2237, 0.0123), control2: at(0, 0.2361))
        p.addCurve(to: at(0.3419, 0.9867),
                   control1: at(0, 0.7336), control2: at(0.1431, 0.9205))
        p.addCurve(to: at(0.3762, 0.9629),
                   control1: at(0.3669, 0.9911), control2: at(0.3762, 0.9761))
        p.addCurve(to: at(0.3756, 0.8698),
                   control1: at(0.3762, 0.9511), control2: at(0.3756, 0.9117))
        p.addCurve(to: at(0.2075, 0.8111),
                   control1: at(0.25, 0.8929), control2: at(0.2175, 0.8392))
        p.addCurve(to: at(0.1562, 0.7405),
                   control1: at(0.2019, 0.7967), control2: at(0.1775, 0.7523))
        p.addCurve(to: at(0.1556, 0.7073),
                   control1: at(0.1387, 0.7311), control2: at(0.1137, 0.7079))
        p.addCurve(to: at(0.2325, 0.7586),
                   control1: at(0.195, 0.7067), control2: at(0.2231, 0.7436))
        p.addCurve(to: at(0.3781, 0.7998),
                   control1: at(0.2775, 0.8342), control2: at(0.3494, 0.8129))
        p.addCurve(to: at(0.41, 0.7329),
                   control1: at(0.3825, 0.7673), control2: at(0.3956, 0.7455))
        p.addCurve(to: at(0.1825, 0.4861),
                   control1: at(0.2987, 0.7205), control2: at(0.1825, 0.6773))
        p.addCurve(to: at(0.2337, 0.343),
                   control1: at(0.1825, 0.4317), control2: at(0.2019, 0.3867))
        p.addCurve(to: at(0.2387, 0.2105),
                   control1: at(0.2287, 0.3305), control2: at(0.2113, 0.2792))
        p.addCurve(to: at(0.3763, 0.2618),
                   control1: at(0.2387, 0.2105), control2: at(0.2806, 0.1974))
        p.addCurve(to: at(0.5013, 0.2449),
                   control1: at(0.4163, 0.2505), control2: at(0.4587, 0.2449))
        p.addCurve(to: at(0.6263, 0.2618),
                   control1: at(0.5437, 0.2449), control2: at(0.5863, 0.2505))
        p.addCurve(to: at(0.7637, 0.2105),
                   control1: at(0.7219, 0.1968), control2: at(0.7637, 0.2105))
        p.addCurve(to: at(0.7687, 0.343),
                   control1: at(0.7913, 0.2792), control2: at(0.7737, 0.3305))
        p.addCurve(to: at(0.82, 0.4861),
                   control1: at(0.8006, 0.3867), control2: at(0.82, 0.4311))
        p.addCurve(to: at(0.5919, 0.7329),
                   control1: at(0.82, 0.6779), control2: at(0.7031, 0.7204))
        p.addCurve(to: at(0.6256, 0.8255),
                   control1: at(0.61, 0.7486), control2: at(0.6256, 0.7786))
        p.addCurve(to: at(0.625, 0.9629),
                   control1: at(0.6256, 0.8923), control2: at(0.625, 0.9461))
        p.addCurve(to: at(0.6593, 0.9867),
                   control1: at(0.625, 0.9761), control2: at(0.6344, 0.9917))
        p.addCurve(to: at(1, 0.5123),
                   control1: at(0.8569, 0.9205), control2: at(1, 0.7329))
        p.addCurve(to: at(0.5, 0.0123),
                   control1: at(1, 0.2361), control2: at(0.7763, 0.0123))
        p.closeSubpath()
        return p
    }
}

/// The mark on a live folder's own glyph, so the row says where its contents come from
/// without being unfolded. Orange when the last refresh failed — the folder is showing what
/// it had, not what there is.
struct LiveBadge: View {
    @ObservedObject var live: LiveFoldersState
    let folder: UUID
    /// A feed folder wears its site's favicon, not GitHub's mark.
    var feed: URL? = nil
    var showsArrivals = false

    var body: some View {
        Group {
            if showsArrivals {
                FolderArrivalDots().transition(Self.swap)
            } else if let feed {
                FeedMark(favicons: Favicons.cache(for: live.profileID), url: feed).transition(Self.swap)
            } else {
                GitHubMark().fill(.foreground).transition(Self.swap)
            }
        }
        .foregroundStyle(live.failing.contains(folder) ? Look.warning : Look.inkSecondary)
        .frame(width: Look.sourceBadge, height: Look.sourceBadge)
        .accessibilityHidden(true)       // the folder's value already says it is live
    }

    /// The dots and the mark shrink out and spring in, so the swap reads at badge size.
    private static let swap = AnyTransition.opacity.combined(with: .scale(scale: 0.5))
}

/// The site's favicon, the same one its rows wear; the feed glyph until it arrives.
private struct FeedMark: View {
    @ObservedObject var favicons: Favicons
    let url: URL

    var body: some View {
        if let icon = favicons.icon(for: url) {
            Image(nsImage: icon).resizable().scaledToFit().clipShape(.rect(cornerRadius: 2))
        } else {
            Image(systemName: "dot.radiowaves.up.forward").resizable().scaledToFit()
        }
    }
}

/// Arc's "Live Folder Created": a card hanging off the folder the click just made, saying
/// what is about to fill it. There is no sheet any more — the folder is simply there — so
/// this is the only thing that explains it, once, on the one occasion it is news.
///
/// A `ViewModifier` rather than another link in `FolderRow`'s chain, for the reason
/// `LiveFolderActions` is one: that chain is already at the type-checker's ceiling.
///
/// It goes on a click anywhere else — the popover's own dismissal — or after
/// `Look.calloutDuration`, whichever comes first. See `TabStore.announce(folder:)`.
struct LiveFolderCallout: ViewModifier {
    @ObservedObject var store: TabStore
    let folder: Folder

    func body(content: Content) -> some View {
        content.popover(isPresented: Binding(get: { store.announcing == folder.id },
                                             set: { if !$0 { store.announcing = nil } }),
                        arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: Look.captionGap) {
                HStack(spacing: Look.rowSpacing) {
                    GitHubMark().fill(Look.inkPrimary)
                        .frame(width: Look.tileIcon, height: Look.tileIcon)
                    Text("Live Folder Created").font(Look.heading)
                }
                Text(folder.live?.isIssues == true
                     ? "Issues involving you will show up here automatically"
                     : "Pull requests from you and your team will show up here automatically")
                    .font(Look.footnote).foregroundStyle(Look.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Look.paneMargin)
            .frame(width: Look.calloutWidth, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }
}

/// The two live-folder commands as accessibility actions, so the keyboard and VoiceOver
/// reach them the way they reach Rename and Delete.
///
/// A modifier rather than two more links in `FolderRow`'s chain: that chain is already at
/// the type-checker's ceiling, and two more closures in it stop the file compiling.
///
/// Nothing at all on an ordinary folder — an action VoiceOver offers and that does nothing
/// is worse than no action.
struct LiveFolderActions: ViewModifier {
    let store: TabStore
    let folder: Folder
    @Binding var editing: Bool

    func body(content: Content) -> some View {
        if folder.live == nil || store.isFolderLocked(folder.id) {
            content
        } else {
            content
                .accessibilityAction(named: "Refresh Now") {
                    LiveFoldersHooks.refreshNow(store.profileID, folder.id)
                }
                .accessibilityAction(named: "Edit Live Folder") { editing = true }
                .accessibilityAction(named: "Stop Keeping Filled") {
                    LiveFoldersHooks.stopKeepingFilled(store.profileID, folder.id, true)
                }
        }
    }
}
