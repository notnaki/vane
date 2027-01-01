import SwiftUI
import XCTest
@testable import Vane

/// With Reduce Motion on, a change lands at once everywhere `motionPolicy` is applied.
@MainActor final class MotionPolicyTests: XCTestCase {
    @Observable final class Model {
        var on = false
        var path: [Int] = []
        @ObservationIgnored var steps: [Double] = []
        /// The value last drawn: 0 once on screen, 1 once the change has landed.
        @ObservationIgnored var drawn: Double?
    }

    /// Notes each in-between value it is drawn with: none unless the change animated.
    private struct Probe: View, @MainActor Animatable {
        let model: Model
        var animatableData: Double
        var body: some View {
            if animatableData > 0, animatableData < 1 { model.steps.append(animatableData) }
            model.drawn = animatableData
            return Color.red.opacity(animatableData)
        }
    }
    private struct Content: View {
        let model: Model
        var implicit = false
        var body: some View {
            Probe(model: model, animatableData: model.on ? 1 : 0)
                .animation(implicit ? .linear(duration: 0.5) : nil, value: implicit && model.on)
        }
    }
    private struct Pushed: View {
        @Bindable var model: Model
        var body: some View {
            NavigationStack(path: $model.path) { Color.clear.navigationDestination(for: Int.self) { _ in Content(model: model).motionPolicy() } }
        }
    }

    /// How many in-between frames a change in `view` is drawn with.
    private func frames(_ view: some View, _ model: Model, still: Bool = true, implicit: Bool = false, push: Bool = false) async throws -> Int {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view.environment(\._accessibilityReduceMotion, still))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        if push { model.path = [1] }
        try await drawn(0, model)
        if implicit { model.on = true } else { withAnimation(.linear(duration: 0.5)) { model.on = true } }
        try await drawn(1, model)
        return model.steps.count
    }

    private func drawn(_ value: Double, _ model: Model) async throws {
        let end = ContinuousClock.now + .seconds(15)
        while model.drawn != value {
            guard .now < end else { throw XCTestError(.timeoutWhileWaiting) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testAChangeLandsAtOnceOnlyWithReduceMotion() async throws {
        for implicit in [false, true] {
            var model = Model()
            let moving = try await frames(Content(model: model, implicit: implicit).motionPolicy(), model, still: false, implicit: implicit)
            XCTAssertGreaterThan(moving, 0, "The probe sees an animation")
            model = Model()
            let still = try await frames(Content(model: model, implicit: implicit).motionPolicy(), model, implicit: implicit)
            XCTAssertEqual(still, 0)
        }
    }

    func testASheetAndAPushedScreenFollowTheirOwn() async throws {
        for still in [false, true] {
            let sheet = Model()
            let inSheet = try await frames(Color.clear.sheet(isPresented: .constant(true)) { NavigationStack { List { Content(model: sheet) } }.motionPolicy() }, sheet, still: still)
            XCTAssertEqual(inSheet == 0, still)
            let pushed = Model()
            let onPushed = try await frames(Pushed(model: pushed), pushed, still: still, push: true)
            XCTAssertEqual(onPushed == 0, still)
        }
    }
}
