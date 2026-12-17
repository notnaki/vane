import SwiftUI
import vane

extension LinksHooks {
    /// Called once at launch (and by the test bundle) from `installFeatures()`.
    @MainActor package static func install() {
        openURLs = { URLHandling.openReady($0) }
        moveLittle = { LittleArc.move($0, to: $1) }
        pickSpace = { LittleArc.showSpaceMenu($0) }
        externalAppCard = { prompt, answer in AnyView(ExternalAppCard(prompt: prompt, answer: answer)) }
    }
}
