import WebKit

/// Boost's content world and message name, which the tab's web view setup names. The
/// scripts themselves are in VaneReader (`SiteBoostRuntime.swift`).
@MainActor package enum SiteBoostScripts {
    package static let world = WKContentWorld.world(name: "Vane.SiteBoosts")
    package static let messageName = "vaneBoost"
}
