import AppKit
import SwiftUI
import vane

extension EaselHooks {
    package static func install() {
        page = { session, store in EaselHostingView(rootView: EaselWorkspace(session: session, browser: store)) }
        libraryPane = { AnyView(GlobalEaselsPane()) }
        capture = { tab, fullPage in PageCapture.start(tab, fullPage: fullPage) }
        captureChecks = PageCapture.check
        screenshotsOn = { Screenshots.isOn }
        chooseScreenshots = Screenshots.choose
        turnOffScreenshots = Screenshots.turnOff
        captureToEasel = { EaselWindow.capture(in: $0) }
    }
}
typealias Tab = vane.Tab
