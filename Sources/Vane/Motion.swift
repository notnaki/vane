import AppKit
import SwiftUI

/// How the tab list moves. A Today row fades out while its neighbours slide up into the
/// gap, a new one grows in under New Tab, a pin lifts a row out
/// of Today and settles it under the space's name. Clear removes Today as one batch.
/// Rearrangements use `Look.list`; closing uses the shorter `Look.tabClose`,
/// plus the transitions below on the rows themselves.
///
/// ponytail: `withAnimation` at the mutation, not `.animation(value:)` on the list. The
/// list's identity is a set of tabs, and there is no single value that says "changed" —
/// wrapping the writes is what makes an archive from ⌘W, the menu, the × and the auto-archive
/// sweep all move the same way without any of them knowing about the sidebar.
@MainActor package enum Motion {
    /// Run `body` with the list animation — or without any, when the user asked for less
    /// motion. Every write to the strip goes through here.
    package static func list<T>(_ body: () throws -> T) rethrows -> T {
        try animate(Look.list, body)
    }

    package static func animate<T>(_ animation: Animation, _ body: () throws -> T) rethrows -> T {
        guard reduced else {
            VaneWindow.deferKeyViewLoops(through: keyViewLoopDeferral)
            return try withAnimation(animation, body)
        }
        return try instant(body)
    }

    /// A list change that also moves the selection, as one transaction: the list's spring
    /// goes straight to the native sidebar sections, which play it on layers, and nothing
    /// SwiftUI draws animates — the selection included. Separately the two writes look the
    /// same: `nativeSidebarFlipMotion` takes the spring out of the sidebar's own content,
    /// and the selection is written unanimated. Written as two transactions in one
    /// turn, SwiftUI has to flush the first synchronously, a whole extra window update.
    /// False, without running `body`, where SwiftUI still draws the list's motion itself;
    /// use `list` and write the selection after it then.
    static func listSelecting(_ body: () -> Void) -> Bool {
        guard !reduced, NativeCachedSidebarBatchesExperiment.enabled,
              let flip = NativeSidebarFlip(list: Look.list) else { return false }
        VaneWindow.deferKeyViewLoops(through: keyViewLoopDeferral)
        var transaction = Transaction(animation: nil)
        transaction.nativeSidebarFlip = flip
        withTransaction(transaction, body)
        return true
    }

    /// Acknowledgement and policy cancellation must also override an inherited spring.
    package static func instant<T>(_ body: () throws -> T) rethrows -> T {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        instantDepth += 1
        defer { instantDepth -= 1 }
        return try withTransaction(transaction, body)
    }
    private static var instantDepth = 0
    /// Inside `instant`: work that animates outside SwiftUI should not start either.
    static var isInstant: Bool { instantDepth > 0 }

    /// Long enough for a list spring (`Look.list`) to settle visually.
    static var keyViewLoopDeferral: TimeInterval { Look.listSeconds + 0.15 }

    /// System-wide Reduce Motion. Read from AppKit rather than the SwiftUI environment
    /// because the writes this guards happen in the model, where there is no environment.
    package static var reduced: Bool {
        spaceReduced || BatterySaver.shared.isActive
    }

    /// Space navigation stays continuous in Battery Saver, including its landing tail.
    static var spaceReduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    fileprivate struct SpaceTransition: TransactionKey {
        static let defaultValue = false
    }

    fileprivate struct SpaceHandoff: TransactionKey {
        static let defaultValue = false
    }

    /// The native sidebar owns visible travel. Descendant Space transitions must keep
    /// the covered live content replacement immediate, including in Battery Saver.
    static func spaceHandoff<T>(_ body: () throws -> T) rethrows -> T {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        transaction[SpaceHandoff.self] = true
        return try withTransaction(transaction, body)
    }

    static func space<T>(_ animation: Animation,
                         completionCriteria: AnimationCompletionCriteria = .logicallyComplete,
                         _ body: () throws -> T, completion: @escaping () -> Void = {}) rethrows -> T {
        if !spaceReduced { VaneWindow.deferKeyViewLoops(through: keyViewLoopDeferral) }
        var transaction = Transaction(animation: spaceReduced ? nil : animation)
        transaction.disablesAnimations = spaceReduced
        transaction[SpaceTransition.self] = true
        transaction.addAnimationCompletion(criteria: completionCriteria, completion)
        return try withTransaction(transaction, body)
    }
}

extension Transaction {
    var isSpaceHandoff: Bool { self[Motion.SpaceHandoff.self] }
    var isSpaceTransition: Bool { self[Motion.SpaceTransition.self] }
}

extension View {
    /// An outer animated transaction must not re-enable motion in a descendant.
    /// Observe both policies so an already-visible interface responds to changes.
    package func vaneMotionPolicy() -> some View { modifier(VaneMotionPolicy()) }
}

private struct VaneMotionPolicy: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    func body(content: Content) -> some View {
        content.transaction {
            if reduceMotion || (batterySaver.isActive && !$0[Motion.SpaceTransition.self]) {
                $0.animation = nil
                $0.disablesAnimations = true
            }
        }
    }
}

extension AnyTransition {
    /// Incoming rows retain their full layout height while fading in. Starting them at
    /// zero height makes LazyVStack realize offscreen folder children to fill its viewport,
    /// stalling the opening animation. The list transaction moves neighbouring rows.
    /// Departing rows still collapse; negative padding consumes the list's gap too.
    static var rowCollapse: AnyTransition {
        .asymmetric(insertion: .opacity,
                    removal: .modifier(active: RowCollapse(collapsed: true),
                                       identity: RowCollapse(collapsed: false)))
    }

    /// Keep departing Today content at full size during its brief fade. The list's
    /// transaction still slides the surviving rows up with `Look.list`.
    static var todayRow: AnyTransition {
        .asymmetric(insertion: .rowCollapse,
                    removal: .opacity.animation(Look.tabRemovalFade))
    }

    /// A favourite tile: the grid re-flows its columns as one comes or goes, so the tile
    /// itself just grows into (or shrinks out of) its cell.
    static var tileGrow: AnyTransition {
        .scale(scale: Look.tileAppearScale).combined(with: .opacity)
    }
}

private struct RowCollapse: ViewModifier {
    let collapsed: Bool
    func body(content: Content) -> some View {
        content
            .frame(height: collapsed ? 0 : Look.rowHeight)
            .padding(.bottom, collapsed ? -Look.rowGap : 0)
            .clipped()
            .opacity(collapsed ? 0 : 1)
    }
}

// MARK: - check
