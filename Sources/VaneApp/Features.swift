import VaneUpdater
import VaneSync
import VaneDevices
import vane
import VaneAI
import VaneImport
import VaneEasel
import VanePasswords
import VaneExtensions
import VaneSettings
import VaneLiveFolders
import VaneWindows
import VaneTools
import VaneReader
import VaneBlocker
import VaneLockedFolders
import VaneTranslation
import VaneDownloads
import VaneProfiles
import VaneMenu
import VaneSpaceTools
import VaneCommands
import VaneLibrary
import VaneMedia
import VaneLinks
import VaneControl

/// Connects every feature module to the hooks `vane` declares for it. Called before launch,
/// and by the test bundle before its first test. See docs/agents/modules.md.
@MainActor public func installFeatures() {
    SyncHooks.install()
    Updater.install()
    DeviceAccess.install()
    AIHooks.install()
    TidyHooks.install()
    ImportHooks.install()
    EaselHooks.install()
    PasswordsHooks.install()
    ExtensionHooks.install()
    ExtensionContentHooks.install()
    SettingsHooks.install()
    VanePagesHooks.install()
    LiveFoldersHooks.install()
    WindowsHooks.install()
    ToolsHooks.install()
    PermissionsHooks.install()
    StorageHooks.install()
    ReaderHooks.install()
    BlockerHooks.install()
    LockedFoldersHooks.install()
    TranslationHooks.install()
    DownloadsHooks.install()
    ProfilesHooks.install()
    MenuHooks.install()
    SpaceToolsHooks.install()
    SidebarToolsHooks.install()
    CommandsHooks.install()
    LibraryHooks.install()
    MediaHooks.install()
    LinksHooks.install()
    QuitHooks.install()
    ControlServer.install()
}
