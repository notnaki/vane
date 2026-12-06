import AppKit
import QuartzCore
import SwiftUI

/// The sidebar list's motion, played by Core Animation rather than by SwiftUI.
///
/// A list change (a folder opening or closing, a tab arriving or leaving) used to animate
/// each native section's extent in SwiftUI. Every frame of that curve laid out the section,
/// placed its row owners again, and moved every row below it — and with them every drop
/// target, hover region, tooltip and press anchor they carry — far past a 120 Hz budget.
///
/// Now SwiftUI applies the change once, immediately, where it ends, and the same curve is
/// played on layers (FLIP): each native row owner from where it was drawn, the section's
/// extent as a clip, and whatever the sidebar draws below the section by the distance the
/// section grew or shrank. The main thread does nothing more until the motion ends; hits
/// land where the rows rest.
struct NativeSidebarFlip: Equatable {
    enum Curve: Equatable {
        case spring(duration: Double, bounce: Double)
        case easeOut(duration: Double)
    }
    let curve: Curve
    /// The SwiftUI animation it stands for, for rows SwiftUI must still move itself.
    let animation: Animation

    /// The list's own animations, which the sidebar always hands to Core Animation.
    init?(list animation: Animation) {
        if animation == Look.list { self.init(curve: .spring(duration: Look.listSeconds, bounce: 0.12), animation: animation) }
        else if animation == Look.tabClose { self.init(curve: .easeOut(duration: Look.tabCloseSeconds), animation: animation) }
        else { return nil }
    }

    /// Any animation a structural update arrives with; one Core Animation cannot name plays
    /// as the list's own spring.
    init(approximating animation: Animation) {
        if let list = Self(list: animation) { self = list }
        else if animation == Look.quick { self.init(curve: .easeOut(duration: Look.quickSeconds), animation: animation) }
        else { self.init(curve: .spring(duration: Look.listSeconds, bounce: 0.12), animation: animation) }
    }

    private init(curve: Curve, animation: Animation) {
        self.curve = curve
        self.animation = animation
    }

    /// Until the motion has come to rest.
    var duration: Double {
        switch curve {
        case let .spring(duration, bounce): CASpringAnimation(perceptualDuration: duration, bounce: bounce).settlingDuration
        case let .easeOut(duration): duration
        }
    }

    /// An additive animation of `keyPath` from `from` to rest. SwiftUI's `spring(duration:
    /// bounce:)` is `CASpringAnimation(perceptualDuration:bounce:)`, and its `easeOut` is
    /// Core Animation's, so rows follow exactly the curve SwiftUI drew them on. Additive, so
    /// a motion that interrupts another adds to it and the layer continues from where it
    /// is drawn, at the speed it had.
    func animation(keyPath: String, from: CGFloat) -> CAAnimation {
        let animation: CABasicAnimation
        switch curve {
        case let .spring(duration, bounce):
            let spring = CASpringAnimation(perceptualDuration: duration, bounce: bounce)
            spring.duration = spring.settlingDuration
            animation = spring
        case let .easeOut(duration):
            animation = CABasicAnimation()
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        }
        animation.keyPath = keyPath
        animation.fromValue = from
        animation.toValue = 0
        animation.isAdditive = true
        return animation
    }
}

private struct NativeSidebarFlipKey: TransactionKey {
    static let defaultValue: NativeSidebarFlip? = nil
}

extension Transaction {
    /// A list change the native sidebar sections play in Core Animation.
    var nativeSidebarFlip: NativeSidebarFlip? {
        get { self[NativeSidebarFlipKey.self] }
        set { self[NativeSidebarFlipKey.self] = newValue }
    }
}

extension View {
    /// Inside the sidebar's scroll content, a list change lands immediately: its animation
    /// is taken out of the transaction and handed to the native sections, which play it
    /// for their rows and for everything below them. Space navigation keeps its own.
    func nativeSidebarFlipMotion() -> some View {
        transaction { transaction in
            guard transaction.nativeSidebarFlip == nil, !transaction.disablesAnimations,
                  !transaction.isSpaceHandoff, !transaction.isSpaceTransition,
                  let animation = transaction.animation, let flip = NativeSidebarFlip(list: animation),
                  MainActor.assumeIsolated({ NativeCachedSidebarBatchesExperiment.enabled }) else { return }
            transaction.animation = nil
            transaction.nativeSidebarFlip = flip
        }
    }
}

/// Slides whatever the sidebar's scroll content draws below a native section along with
/// that section's changing extent: the layers SwiftUI and AppKit draw there, found by
/// where they lie, carried from where they were drawn to where they now rest.
///
/// TODO: replace with LayerSlide.swift
@MainActor enum NativeSidebarFlipFollowers {
    private static var count: UInt64 = 0

    /// `edge` is the section's old bottom and `from` how far below their rest the
    /// followers were drawn, both in the section's points.
    static func slide(below section: NSView, edge: CGFloat, from: CGFloat, _ motion: NativeSidebarFlip) {
        guard abs(from) > 0.01, let document = section.enclosingScrollView?.documentView,
              let root = document.layer, let own = section.layer else { return }
        let line = root.convert(CGPoint(x: 0, y: edge), from: own).y
        let down = root.convert(CGPoint(x: 0, y: edge + 1), from: own).y - line
        guard abs(down) > 0.5 else { return }
        var extents: [ObjectIdentifier: CGRect] = [:]
        _ = extent(of: root, in: root, into: &extents)
        var ancestors = Set<ObjectIdentifier>()
        var ancestor: CALayer? = own
        while let layer = ancestor { ancestors.insert(ObjectIdentifier(layer)); ancestor = layer.superlayer }
        var followers: [CALayer] = []
        collect(root, own: own, ancestors: ancestors, extents: extents, line: line, down: down > 0, into: &followers)
        count &+= 1
        for layer in followers {
            guard let parent = layer.superlayer else { continue }
            let scale = parent.convert(CGPoint(x: 0, y: 1), from: own).y - parent.convert(CGPoint.zero, from: own).y
            layer.add(motion.animation(keyPath: "position.y", from: from * scale), forKey: "vane.sidebarFlip.follow.\(count)")
        }
    }

    private static func collect(_ layer: CALayer, own: CALayer, ancestors: Set<ObjectIdentifier>,
                                extents: [ObjectIdentifier: CGRect], line: CGFloat, down: Bool,
                                into followers: inout [CALayer]) {
        guard layer !== own, !layer.isHidden else { return }
        if !ancestors.contains(ObjectIdentifier(layer)) {
            // Nothing drawn, or wholly above the section's edge: it stays.
            guard let box = extents[ObjectIdentifier(layer)] else { return }
            if down ? box.minY >= line - 0.5 : box.maxY <= line + 0.5 { followers.append(layer); return }
            if down ? box.maxY <= line + 0.5 : box.minY >= line - 0.5 { return }
        }
        // Straddles the edge: a background spanning the whole strip stays, its parts follow.
        for sublayer in layer.sublayers ?? [] {
            collect(sublayer, own: own, ancestors: ancestors, extents: extents, line: line, down: down, into: &followers)
        }
    }

    /// The layer's drawn extent with its sublayers', in `root`'s space; nil when empty.
    private static func extent(of layer: CALayer, in root: CALayer, into extents: inout [ObjectIdentifier: CGRect]) -> CGRect? {
        guard !layer.isHidden else { return nil }
        var box: CGRect?
        if layer.bounds.width > 0, layer.bounds.height > 0 { box = root.convert(layer.bounds, from: layer) }
        for sublayer in layer.sublayers ?? [] {
            guard let inner = extent(of: sublayer, in: root, into: &extents), !layer.masksToBounds else { continue }
            box = box.map { $0.union(inner) } ?? inner
        }
        if let box { extents[ObjectIdentifier(layer)] = box }
        return box
    }
}

/// A row decoration with animations of its own (a folder's icon, its chevron), hosted on
/// its own so their frames re-render the decoration alone, not the native row owner of
/// eight rows around it. It lays out, draws and animates exactly as it would inline; it
/// takes the row's environment and transaction, and lets every click and hover through.
struct NativeSidebarDecoration<Content: View>: NSViewRepresentable {
    let content: Content
    init(_ content: Content) { self.content = content }

    final class Host: NSHostingView<AnyView> {
        var revision: UInt64 = 0
        required init(rootView: AnyView) {
            super.init(rootView: rootView)
            sizingOptions = []
            safeAreaRegions = []
            setAccessibilityElement(false)
        }
        @MainActor required dynamic init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        /// Each animation frame asks for a constraints pass, and AppKit hands that to the
        /// containing row owner, which would lay out all its rows again. The decoration
        /// is sized by SwiftUI and has no constraints; its own layout pass still runs.
        override var needsUpdateConstraints: Bool {
            get { false }
            set {}
        }
        override var acceptsFirstResponder: Bool { false }
    }

    private func root(_ context: Context, revision: UInt64) -> AnyView {
        // A hosting view's root doesn't carry the caller's transaction; replay it.
        let transaction = context.transaction
        return AnyView(content.environment(\.self, context.environment)
            .transaction(value: revision) { $0 = transaction })
    }

    func makeNSView(context: Context) -> Host { Host(rootView: root(context, revision: 0)) }

    func updateNSView(_ host: Host, context: Context) {
        host.revision &+= 1
        host.rootView = root(context, revision: host.revision)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Host, context: Context) -> CGSize? {
        // ponytail: the decorations are fixed-size, so their ideal size is their size.
        nsView.fittingSize
    }
}
