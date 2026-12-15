import VaneApp

/// Called by the test bundle's load-time constructor (Tests/NativeTestHostBootstrap), on the
/// main thread before any test runs, so code in `vane` reaches the real feature modules.
@_cdecl("VaneTestsInstallFeatures")
func vaneTestsInstallFeatures() {
    MainActor.assumeIsolated { installFeatures() }
}
