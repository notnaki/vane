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
        animation.pinToDisplayRate(of: nil)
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
/// ponytail: found by walking the document's layers on each change; a shared layer-slide
/// helper, should the sidebar get one, could take this over.
@MainActor enum NativeSidebarFlipFollowers {
    private static var count: UInt64 = 0
    private final class Played {
        weak var layer: CALayer?
        let key: String
        init(_ layer: CALayer, _ key: String) { self.layer = layer; self.key = key }
    }
    /// One scroll view's slides still running, so a Space switch in its window or the
    /// user's own scroll there can end them; and the update's scroll clamp it gathers.
    @MainActor private final class Slides {
        var played: [Played] = []
        var clamp: Clamp?
        weak var viewport: SidebarViewportHeight?
        nonisolated(unsafe) var liveScroll: NSObjectProtocol?
        deinit { if let liveScroll { NotificationCenter.default.removeObserver(liveScroll) } }

        func play(_ animation: CAAnimation, on layer: CALayer, key: String) {
            played.removeAll { $0.layer?.animation(forKey: $0.key) == nil }
            layer.add(animation, forKey: key)
            played.append(Played(layer, key))
        }

        func cancel() {
            for slide in played { slide.layer?.removeAnimation(forKey: slide.key) }
            played.removeAll()
            clamp = nil
        }
    }
    private static var slidesKey: UInt8 = 0

    /// The slides of `scroll`, the sidebar's own; the user's scroll there takes over from them.
    private static func slides(of scroll: NSScrollView) -> Slides {
        if let slides = objc_getAssociatedObject(scroll, &slidesKey) as? Slides { return slides }
        let slides = Slides()
        objc_setAssociatedObject(scroll, &slidesKey, slides, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        slides.liveScroll = NotificationCenter.default.addObserver(forName: NSScrollView.willStartLiveScrollNotification,
                                                                   object: scroll, queue: .main) { [weak slides] _ in
            MainActor.assumeIsolated { slides?.cancel() }
        }
        return slides
    }

    static func attach(_ viewport: SidebarViewportHeight, to scroll: NSScrollView) {
        slides(of: scroll).viewport = viewport
    }

    /// The pointer left and the sidebar's held height is about to fall to `height`: carries
    /// the document along the scroll clamp that follows.
    static func release(_ scroll: NSScrollView, to height: CGFloat) {
        let clip = scroll.contentView.bounds
        let clamped = clip.minY - max(0, height - clip.height)
        guard !Motion.reduced, clamped > 0.5, let layer = scroll.documentView?.layer else { return }
        count &+= 1
        carry(layer, clamped: clamped, NativeSidebarFlip(approximating: Look.quick), slides(of: scroll),
              key: "vane.sidebarFlip.clamp.\(count)")
    }

    /// Lands everything the sidebar around `section` still carries where it rests.
    static func cancel(around section: NSView) {
        guard let scroll = section.enclosingScrollView,
              let slides = objc_getAssociatedObject(scroll, &slidesKey) as? Slides else { return }
        slides.cancel()
    }

    /// `edge` is the section's old bottom and `from` how far below their rest the
    /// followers were drawn, both in the section's points.
    /// `travel` is how far they rise or fall when that is less than the section's change
    /// in height (`from`): below a fold, from just under its strip.
    static func slide(below section: NSView, edge: CGFloat, from: CGFloat, travel: CGFloat? = nil, _ motion: NativeSidebarFlip) {
        guard abs(from) > 0.01, let scroll = section.enclosingScrollView, let document = scroll.documentView,
              let root = document.layer, let own = section.layer else { return }
        let slides = Self.slides(of: scroll)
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
            slides.play(motion.animation(keyPath: "position.y", from: (travel ?? from) * scale), on: layer,
                        key: "vane.sidebarFlip.follow.\(count)")
        }
        followClamp(scroll, slides, document: document, shrink: from, motion)
    }

    /// One structural update's change to the scroll content, gathered across every section
    /// and divider that reports it, measured against the geometry before any of them.
    private struct Clamp {
        let document: ObjectIdentifier
        let offset: CGFloat
        let height: CGFloat
        let viewport: CGFloat
        var shrink: CGFloat = 0
        var key: String
    }

    /// Content that shrinks while scrolled near its end makes AppKit clamp the scroll offset
    /// at once, and everything in view would jump by it. While SwiftUI animated the list,
    /// it carried that clamp along the list's own curve: the offset went from where it was
    /// to where it rests with the rows (so, scrolled to the end, the end stayed put). Draw
    /// the document there, on its layer, so the clamp is never seen.
    private static func followClamp(_ scroll: NSScrollView, _ slides: Slides, document: NSView, shrink: CGFloat,
                                    _ motion: NativeSidebarFlip) {
        guard let layer = document.layer else { return }
        let clip = scroll.contentView
        if slides.clamp?.document != ObjectIdentifier(document) {
            slides.clamp = Clamp(document: ObjectIdentifier(document), offset: clip.bounds.minY, height: document.frame.height,
                          viewport: clip.bounds.height, key: "vane.sidebarFlip.clamp.\(count)")
            // Every report of one update arrives before the next turn of the run loop.
            DispatchQueue.main.async { [weak slides] in MainActor.assumeIsolated { slides?.clamp = nil } }
        }
        guard var current = slides.clamp else { return }
        current.shrink += shrink
        slides.clamp = current
        layer.removeAnimation(forKey: current.key)
        // The content never falls below the viewport, or below the height held while the
        // pointer is over it (`SidebarViewportMinimumHeight`): then nothing clamps.
        let height = max(current.viewport, slides.viewport?.held ?? 0, current.height - current.shrink)
        let clamped = current.offset - min(current.offset, max(0, height - current.viewport))
        guard clamped > 0.5, current.shrink > 0 else { return }
        carry(layer, clamped: clamped, motion, slides, key: current.key)
    }

    /// Draws the document `clamped` points further down than AppKit now scrolls it, then to rest.
    private static func carry(_ layer: CALayer, clamped: CGFloat, _ motion: NativeSidebarFlip, _ slides: Slides, key: String) {
        guard let parent = layer.superlayer else { return }
        let scale = parent.convert(CGPoint(x: 0, y: 1), from: layer).y - parent.convert(CGPoint.zero, from: layer).y
        slides.play(motion.animation(keyPath: "position.y", from: -clamped * scale), on: layer, key: key)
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

/// What a folder row's decoration shows, which its own layer animates between.
enum NativeSidebarDecorationMotion: Equatable {
    /// The folder's outline, open or closed; the decoration's content paints its colour.
    case folder(open: Bool)
    /// The content turned by this many degrees, clockwise.
    case turn(degrees: Double)
}

/// A folder row's icon or chevron: SwiftUI draws it only where it rests, and Core
/// Animation plays its motion on the decoration's own layer — the chevron turning about
/// its centre, the folder's outline through the very shapes `FolderArtwork` draws.
///
/// In SwiftUI those animations re-rendered the whole row owner on every frame, and with
/// it the sidebar's layout: a hosting view anywhere inside the sidebar hands each of its
/// updates up to the sidebar's own, however it is nested.
struct NativeSidebarDecoration<Content: View>: NSViewRepresentable {
    let motion: NativeSidebarDecorationMotion
    let reduced: Bool
    let content: Content

    init(_ motion: NativeSidebarDecorationMotion, reduced: Bool, @ViewBuilder content: () -> Content) {
        self.motion = motion
        self.reduced = reduced
        self.content = content()
    }

    final class Host: NSHostingView<AnyView> {
        var motion: NativeSidebarDecorationMotion?
        /// The outline a folder's colour shows through, and the steps it last played.
        private var outline: CAShapeLayer?
        private var played: [CGPath] = []
        private var playedSteps: [Int] = []

        required init(rootView: AnyView) {
            super.init(rootView: rootView)
            sizingOptions = []
            safeAreaRegions = []
            wantsLayer = true
            setAccessibilityElement(false)
        }
        @MainActor required dynamic init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override var acceptsFirstResponder: Bool { false }

        /// Reduced motion lands a turn or an unfolding already under way where it rests.
        func cutMotion() {
            layer?.removeAllAnimations()
            outline?.removeAnimation(forKey: "vane.folder")
        }

        override func layout() {
            super.layout()
            guard let outline, case .folder(let open)? = motion else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            outline.frame = bounds
            outline.path = place(FolderArtwork.outline(step: open ? FolderArtwork.steps : 0))
            CATransaction.commit()
        }

        /// The outline in this layer's space: `FolderArtwork`'s 16-point box, centred.
        private func place(_ path: CGPath) -> CGPath {
            let box = Look.tileIcon
            var transform = isFlipped
                ? CGAffineTransform(a: box / 16, b: 0, c: 0, d: box / 16,
                                    tx: (bounds.width - box) / 2, ty: (bounds.height - box) / 2)
                : CGAffineTransform(a: box / 16, b: 0, c: 0, d: -box / 16,
                                    tx: (bounds.width - box) / 2, ty: (bounds.height + box) / 2)
            return path.copy(using: &transform) ?? path
        }

        func show(_ next: NativeSidebarDecorationMotion, animated: Bool) {
            let last = motion
            motion = next
            guard let layer else { return }
            switch next {
            case .folder(let open):
                let outline = self.outline ?? {
                    let mask = CAShapeLayer()
                    mask.fillColor = .black
                    layer.mask = mask
                    self.outline = mask
                    return mask
                }()
                let target = open ? FolderArtwork.steps : 0
                // Where an interrupted motion is drawn now; otherwise the other end.
                let shown = outline.presentation()?.path
                let current = played.indices.first { played[$0] === shown }.map { playedSteps[$0] }
                    ?? (open ? 0 : FolderArtwork.steps)
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                outline.frame = bounds
                outline.path = place(FolderArtwork.outline(step: target))
                outline.removeAnimation(forKey: "vane.folder")
                played = []; playedSteps = []
                if animated, case .folder(let was)? = last, was != open, current != target {
                    playedSteps = Array(stride(from: current, through: target, by: current < target ? 1 : -1))
                    played = playedSteps.map { place(FolderArtwork.outline(step: $0)) }
                    let curve = open ? FolderMotion.opening : FolderMotion.closing
                    let animation = CAKeyframeAnimation(keyPath: "path")
                    animation.values = played
                    // Discrete: each frame shows one of the outlines SwiftUI would draw.
                    animation.calculationMode = .discrete
                    animation.keyTimes = (0...played.count).map { NSNumber(value: Double($0) / Double(played.count)) }
                    animation.timingFunction = CAMediaTimingFunction(controlPoints: Float(curve.x1), Float(curve.y1),
                                                                     Float(curve.x2), Float(curve.y2))
                    animation.duration = UIAnimation.feedback.duration(curve.duration)
                    animation.pinToDisplayRate(of: window?.screen)
                    outline.add(animation, forKey: "vane.folder")
                }
                CATransaction.commit()
            case .turn(let degrees):
                guard animated, case .turn(let was)? = last, was != degrees else { return }
                // Additive, so a turn that interrupts another continues from where it's drawn.
                let anchor = layer.anchorPoint
                let centre = CGPoint(x: bounds.width * (0.5 - anchor.x), y: bounds.height * (0.5 - anchor.y))
                let clockwise: CGFloat = superview?.isFlipped == false ? -1 : 1
                let offset = CGFloat((was - degrees) * .pi / 180) * clockwise
                let count = 24
                let animation = CAKeyframeAnimation(keyPath: "transform")
                animation.values = (0..<count).map { index in
                    let angle = offset * (1 - CGFloat(index) / CGFloat(count - 1))
                    return NSValue(caTransform3D: CATransform3DConcat(
                        CATransform3DConcat(CATransform3DMakeTranslation(-centre.x, -centre.y, 0),
                                            CATransform3DMakeRotation(angle, 0, 0, 1)),
                        CATransform3DMakeTranslation(centre.x, centre.y, 0)))
                }
                animation.isAdditive = true
                animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animation.duration = Look.quickSeconds
                animation.pinToDisplayRate(of: window?.screen)
                layer.add(animation, forKey: "vane.turn.\(CACurrentMediaTime())")
            }
        }
    }

    private func root(_ context: Context) -> AnyView {
        // The environment stays live, so setting it again reads as no change and the content
        // keeps its first ink. The mode, copied out, is what tells it to draw again.
        AnyView(content.environment(\.self, context.environment)
            .environment(\.colorScheme, context.environment.colorScheme)
            .transaction { $0.animation = nil; $0.disablesAnimations = true })
    }

    func makeNSView(context: Context) -> Host {
        let host = Host(rootView: root(context))
        host.show(motion, animated: false)
        return host
    }

    func updateNSView(_ host: Host, context: Context) {
        host.rootView = root(context)
        if reduced { host.cutMotion() }
        guard host.motion != motion else { return }
        host.show(motion, animated: !reduced && !context.transaction.disablesAnimations && host.window != nil)
    }

    /// It fills the box its caller lays out for it.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Host, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }
}

/// Where a non-native row of the sidebar's stack comes or goes in a list change (the Tidy
/// divider): placed on the row just below it, it slides that row and everything under it
/// by `extent` on layers, from where they were drawn, as the list's curve did in SwiftUI.
struct NativeSidebarFlipInsertion: NSViewRepresentable {
    let present: Bool
    let extent: CGFloat

    final class Anchor: NSView {
        var present = false
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.wantsLayer = true
        anchor.setAccessibilityElement(false)
        anchor.present = present
        return anchor
    }

    func updateNSView(_ anchor: Anchor, context: Context) {
        guard anchor.present != present else { return }
        anchor.present = present
        // Measured where everything is still drawn: before SwiftUI lays out the change.
        guard let flip = context.transaction.nativeSidebarFlip, anchor.window != nil else { return }
        NativeSidebarFlipFollowers.slide(below: anchor, edge: 0, from: present ? -extent : extent, flip)
    }
}
