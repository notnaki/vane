import VaneUpdater
import VaneDevices

/// Connects every feature module to the hooks `vane` declares for it. Called before launch,
/// and by the test bundle before its first test. See docs/agents/modules.md.
@MainActor public func installFeatures() {
    Updater.install()
    DeviceAccess.install()
}
