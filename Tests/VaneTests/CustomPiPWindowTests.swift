import AppKit
import XCTest
@testable import vane

@MainActor final class CustomPiPWindowTests: XCTestCase {
    func testReturnToTabNeedsARealClick() {
        XCTAssertTrue(PictureInPicture.followsAClick(secondsSinceMouseUp: 0.2), "the user hit ⤢")
        XCTAssertFalse(PictureInPicture.followsAClick(secondsSinceMouseUp: 30), "the page left PiP on its own")
        XCTAssertFalse(PictureInPicture.followsAClick(secondsSinceMouseUp: 0.2, secondsSinceBrowserMouseUp: 0.2),
                       "the click was on a tab in the sidebar, not on the PiP panel")
        XCTAssertTrue(PictureInPicture.followsAClick(secondsSinceMouseUp: 0.2, secondsSinceBrowserMouseUp: 4))
    }

    func testReturnToTabNeedsTheClickOnThePiPPanel() {
        let panel = NSRect(x: 100, y: 100, width: 320, height: 180)
        XCTAssertTrue(PictureInPicture.lands(NSPoint(x: 120, y: 260), onAnyOf: [panel]))
        XCTAssertFalse(PictureInPicture.lands(NSPoint(x: 600, y: 600), onAnyOf: [panel]), "the click was in another app")
        XCTAssertFalse(PictureInPicture.lands(NSPoint(x: 120, y: 120), onAnyOf: []), "no panel is up")
    }

    func testLiveAndMalformedPlaybackRangesAreHandled() {
        let live = PictureInPicture.Playback(from: ["playing": true, "position": 42.0, "duration": Double.infinity,
                                                   "ranges": [[30.0, 50.0], [70.0, 90.0], [5.0, 2.0]]])
        XCTAssertNil(live?.duration)
        XCTAssertEqual(live?.ranges, [30.0...50.0, 70.0...90.0])
        XCTAssertNil(PictureInPicture.Playback(from: ["playing": false, "position": Double.nan, "ranges": []]))
    }

    func testFlightMapsTheVideoOntoItsPathWithoutDistortion() {
        let box = NSRect(x: 100, y: 200, width: 800, height: 600)
        let fitted = CustomPiPWindow.fitted(NSSize(width: 480, height: 270), in: box)
        XCTAssertEqual(fitted.width / fitted.height, 480.0 / 270, accuracy: 0.001)
        XCTAssertEqual(fitted.width, box.width, accuracy: 0.001)
        XCTAssertEqual(fitted.midY, box.midY, accuracy: 0.001)
        let frame = NSRect(x: 40, y: 30, width: 480, height: 270)
        for anchor in [CGPoint.zero, CGPoint(x: 0.5, y: 0.5)] {
            let layer = CALayer()
            layer.anchorPoint = anchor
            let transform = CustomPiPWindow.transform(of: layer, at: frame, to: fitted)
            let affine = CATransform3DGetAffineTransform(transform)
            func map(_ point: CGPoint) -> CGPoint {
                let a = CGPoint(x: frame.minX + anchor.x * frame.width, y: frame.minY + anchor.y * frame.height)
                let p = CGPoint(x: point.x - a.x, y: point.y - a.y).applying(affine)
                return CGPoint(x: a.x + p.x, y: a.y + p.y)
            }
            let low = map(CGPoint(x: frame.minX, y: frame.minY)), high = map(CGPoint(x: frame.maxX, y: frame.maxY))
            XCTAssertEqual(low.x, fitted.minX, accuracy: 0.001)
            XCTAssertEqual(low.y, fitted.minY, accuracy: 0.001)
            XCTAssertEqual(high.x, fitted.maxX, accuracy: 0.001)
            XCTAssertEqual(high.y, fitted.maxY, accuracy: 0.001)
        }
        XCTAssertTrue(CATransform3DIsIdentity(CustomPiPWindow.transform(of: CALayer(), at: frame, to: frame)))
    }

    func testPlayerRecoversWhenItsDisplayDisappears() {
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let onScreen = NSRect(x: 350, y: 260, width: 480, height: 270)
        XCTAssertEqual(CustomPiPWindow.recoverFrame(onScreen, screens: [screen]), onScreen)
        let lost = NSRect(x: 2000, y: 300, width: 480, height: 270)
        let recovered = CustomPiPWindow.recoverFrame(lost, screens: [screen])
        XCTAssertTrue(screen.contains(recovered))
        XCTAssertEqual(recovered.size, lost.size)
        XCTAssertEqual(CustomPiPWindow.recoverFrame(lost, screens: []), lost)
        let tiny = CustomPiPWindow.initialFrame(NSRect(x: 100, y: 100, width: 150, height: 80), saved: nil, screens: [screen])
        XCTAssertGreaterThanOrEqual(tiny.width, 280)
        XCTAssertGreaterThanOrEqual(tiny.height, 160)
        XCTAssertEqual(tiny.width / tiny.height, 150.0 / 80, accuracy: 0.001)
        let landscape = NSRect(x: 100, y: 125, width: 1200, height: 675)
        let portrait = CustomPiPWindow.initialFrame(NSRect(x: 0, y: 0, width: 360, height: 640),
                                                   saved: landscape, screens: [screen])
        XCTAssertTrue(screen.contains(portrait), "Aspect changes must not put bottom controls offscreen")
        XCTAssertEqual(portrait.width / portrait.height, 9.0 / 16, accuracy: 0.001)
        let smallerScreen = NSRect(x: 0, y: 0, width: 800, height: 600)
        let resized = CustomPiPWindow.recoverFrame(landscape, screens: [smallerScreen])
        XCTAssertTrue(smallerScreen.contains(resized))
        XCTAssertEqual(resized.width / resized.height, landscape.width / landscape.height, accuracy: 0.001)
    }
}
