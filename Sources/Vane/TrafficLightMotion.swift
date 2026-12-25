import AppKit
import SwiftUI

/// One interpolation drives both the sidebar and the native titlebar buttons.
/// Separate animation branches can land a display pass apart during dismissal.
struct SidebarTrafficLightMotion: AnimatableModifier {
    let store: TabStore
    var slide: CGFloat
    var inset: CGFloat
    /// The lights' own inset, so they can settle on the row while the panel keeps its gap.
    var lightsInset: CGFloat
    var visibility: CGFloat
    let libraryOpen: Bool
    let peeking: Bool
    /// View › Show Toolbar: the lights stay when the sidebar goes, stepping into the card's
    /// toolbar strip (as far in and down as the strip's own top row), or following a
    /// peeking panel's inset while it is out. A fraction, so the lights travel with the
    /// strip as it slides in or out rather than jumping ahead of it.
    var stay: CGFloat = 0
    var pageGap: CGFloat
    /// Tabs across the top: the lights stay, risen to the bar's centre line. Takes the
    /// place of `stay`; the toolbar below the bar then leaves them no room.
    var strip = false
    /// How far the lights have risen toward the bar's centre line. Animated with the
    /// sidebar, so the lights glide up as the bar arrives rather than jumping.
    var lift: CGFloat = 0

    private var stayingOffset: CGPoint {
        let shift = MainToolbar.lightsShift(pageGap: pageGap)
        return CGPoint(x: lightsInset + (1 - visibility) * shift.width,
                       y: lightsInset + (1 - visibility) * shift.height)
    }

    nonisolated var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>,
                                                   AnimatablePair<AnimatablePair<CGFloat, CGFloat>,
                                                                  AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>>>> {
        get { AnimatablePair(AnimatablePair(slide, inset),
                             AnimatablePair(AnimatablePair(lightsInset, visibility),
                                            AnimatablePair(stay, AnimatablePair(pageGap, lift)))) }
        set {
            slide = newValue.first.first; inset = newValue.first.second
            lightsInset = newValue.second.first.first; visibility = newValue.second.first.second
            stay = newValue.second.second.first
            pageGap = newValue.second.second.second.first; lift = newValue.second.second.second.second
        }
    }

    func body(content: Content) -> some View {
        content
            .padding(inset)
            // Translate the resolved sidebar as one surface. Without this boundary,
            // each interpolated offset places its unchanged content again.
            .geometryGroup()
            .offset(x: slide)
            .opacity(visibility)
            .background {
                LibraryLightsPlacement(store: store, gesture: store.libraryGesture, libraryOpen: libraryOpen,
                    // Under the bar the lights never ride the panel: they glide between the
                    // bar's line and a peeking panel's row, which slides in beneath them.
                    offset: libraryOpen ? CGPoint(x: 0, y: -lift)
                        : CGPoint(x: strip ? lightsInset : slide + lightsInset, y: lightsInset - lift),
                    visibility: libraryOpen || strip ? 1 : visibility,
                    stay: libraryOpen || strip ? 0 : stay, stayingOffset: stayingOffset, peeking: peeking)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
    }
}

/// Follows the Library swipe with the finger, and glides on a button or shortcut. Its own
/// view, so a swipe's frames re-evaluate the lights alone, not the sidebar around them.
/// The glide plays on the render server (`TrafficLightPlacementView`), not through SwiftUI.
private struct LibraryLightsPlacement: View {
    let store: TabStore
    @ObservedObject var gesture: LibraryGesture
    let libraryOpen: Bool
    let offset: CGPoint
    let visibility: CGFloat
    let stay: CGFloat
    let stayingOffset: CGPoint
    let peeking: Bool

    var body: some View {
        TrafficLightPlacement(store: store, offset: offset, visibility: visibility, stay: stay,
                              stayingOffset: stayingOffset, peeking: peeking,
                              // Under a finger, the finger's phase, as the panel follows it.
                              library: gesture.progress ?? (libraryOpen ? 1 : 0),
                              swiping: gesture.progress != nil)
    }
}

private struct TrafficLightPlacement: NSViewRepresentable {
    let store: TabStore
    let offset: CGPoint
    let visibility: CGFloat
    let stay: CGFloat
    let stayingOffset: CGPoint
    let peeking: Bool
    /// The Library's share of the placement: Arc lowers its lights onto the Library's
    /// search field and nudges them 4pt right. A fraction, so a finger carries them there.
    let library: CGFloat
    /// A swipe owns the Library share: under a finger the lights follow it, and its
    /// animated settle glides them.
    let swiping: Bool

    func makeNSView(context: Context) -> TrafficLightPlacementView { TrafficLightPlacementView() }
    func updateNSView(_ view: TrafficLightPlacementView, context: Context) {
        view.store = store
        view.offset = offset
        view.library = library
        view.visibility = visibility
        view.stay = stay
        view.stayingOffset = stayingOffset
        view.peeking = peeking
        view.following = swiping && context.transaction.animation == nil
        view.sidebarGlide = context.transaction.sidebarServerSlide?.timing
        view.place()
    }
}

final class TrafficLightPlacementView: NSView {
    weak var store: TabStore? {
        didSet {
            guard store !== oldValue else { return }
            // The Library's slide leads at the click; the lights leave on the same clock.
            store?.librarySwipeMonitor.slide.lights = { [weak self] library, begin, timing in
                guard let self else { return }
                // A swipe's landing leads from under the finger the lights were following.
                self.following = false
                self.library = library
                self.place(begin: begin, timing: timing)
            }
        }
    }
    var offset = CGPoint.zero
    var visibility: CGFloat = 1
    var stay: CGFloat = 0
    var stayingOffset = CGPoint.zero
    var peeking = false
    var library: CGFloat = 0
    var following = false
    /// A sidebar slide on the render server (`SidebarServerSlide`): the lights glide with it.
    var sidebarGlide: LayerSlide.Timing?
    /// The Library share the lights were last placed at.
    private var placedLibrary: CGFloat?
    /// Where they were last placed, for a sidebar slide's glide.
    private var placedOffset: CGPoint?
    /// Measured on Arc: its Library lights sit 4pt right of the sidebar's and centred on
    /// the Library's search field.
    static var libraryLift: CGPoint { CGPoint(x: 4, y: Look.libraryHead + Look.libraryField / 2 - Look.lightsCentre) }
    private var fullScreenObservers: [NSObjectProtocol] = []

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        fullScreenObservers.forEach(NotificationCenter.default.removeObserver)
        fullScreenObservers = []
        // A nil object would observe every window's full screen.
        guard let window else { return }
        fullScreenObservers = [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification]
            .map { NotificationCenter.default.addObserver(forName: $0, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.place() }
            } }
        // Mac style moves the top row; a Library lift is measured from it.
        fullScreenObservers.append(NotificationCenter.default.addObserver(
            forName: Look.macStyleChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.place() }
        })
        place()
    }

    /// Where the lights go, blending the sidebar's own placement into the toolbar's by
    /// `stay`. Full screen keeps the sidebar's: macOS owns the lights there, in its own
    /// titlebar over the menu bar, and the strip leaves them no spacer.
    static func resolve(offset: CGPoint, visibility: CGFloat, stay: CGFloat, staying: CGPoint,
                        fullScreen: Bool) -> (offset: CGPoint, visibility: CGFloat) {
        let s = fullScreen ? 0 : stay
        return (CGPoint(x: offset.x + (staying.x - offset.x) * s, y: offset.y + (staying.y - offset.y) * s),
                visibility + (1 - visibility) * s)
    }

    /// `begin` is when a glide starts (`CACurrentMediaTime()` clock); 0 starts it at commit.
    func place(begin: CFTimeInterval = 0, timing: LayerSlide.Timing = .easeOut(Look.appearDuration)) {
        // Parked profile graphs can still update. Only the mounted owner may
        // position this window's controls.
        guard let store, store.profileVisible, let window = window as? VaneWindow,
              store.window === window else { return }
        let fullScreen = window.styleMask.contains(.fullScreen)
        // Not in full screen: macOS owns the lights there, in its own strip over the menu bar.
        let lift = fullScreen ? 0 : library
        // The Library's share overrides the toolbar's: a slide leading at the click still carries
        // the closed placement (a split's strip keeps `stay` at 1), and blending the lift under
        // that left the glide nowhere to go, so SwiftUI's update snapped the lights instead.
        let closed = Self.resolve(offset: offset, visibility: visibility, stay: stay, staying: stayingOffset,
                                  fullScreen: fullScreen)
        let place = (offset: CGPoint(x: closed.offset.x + (Self.libraryLift.x - closed.offset.x) * lift,
                                     y: closed.offset.y + (Self.libraryLift.y - closed.offset.y) * lift),
                     visibility: closed.visibility + (1 - closed.visibility) * lift)
        // Not on a full-screen change: the lights snap there, in macOS's own strip.
        let moved = !fullScreen && placedLibrary.map { abs($0 - library) > 0.01 } ?? false
        placedLibrary = library
        let sidebarGlide = self.sidebarGlide
        self.sidebarGlide = nil
        let slid = !fullScreen && sidebarGlide != nil && placedOffset.map {
            abs($0.x - place.offset.x) > 0.01 || abs($0.y - place.offset.y) > 0.01
        } ?? false
        placedOffset = place.offset
        // A change of Library share off a finger glides on the render server, so a main
        // thread busy with the Library's own update cannot step it.
        // The Library slide's own glide (`begin` set) keeps moving in Battery Saver, as the slide does.
        let still = begin != 0 ? Motion.spaceReduced : Motion.reduced || BatterySaver.shared.isActive
        guard moved || slid, !following, !still, !Motion.isInstant else {
            window.placeTrafficLights(offset: place.offset, visibility: place.visibility, peeking: peeking)
            return
        }
        window.glideTrafficLights(begin: begin, timing: moved ? timing : sidebarGlide ?? timing) {
            window.placeTrafficLights(offset: place.offset, visibility: place.visibility, peeking: peeking)
        }
    }
}
