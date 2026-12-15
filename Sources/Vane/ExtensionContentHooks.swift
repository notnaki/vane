// Hooks the VaneExtensions module fills (`ExtensionContentHooks.install()`); see docs/agents/modules.md.

/// uBlock's static filter lists (ExtensionFilterBridge) and `chrome.userScripts`' scripts
/// (ExtensionUserScripts): `vane` keeps their state, VaneExtensions builds them. Each runs when
/// an extension loads or unloads, its access or filters change, or it registers scripts;
/// never per frame.
@MainActor package enum ExtensionContentHooks {
    package static var refreshFilters: @MainActor (ExtensionFilterBridge) async -> Void = { _ in }
    package static var watchFilters: (ExtensionFilterBridge) -> Void = { _ in }
    package static var applyUserScripts: (ExtensionUserScripts) -> Void = { _ in }
}
