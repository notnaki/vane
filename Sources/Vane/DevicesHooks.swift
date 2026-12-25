// How `vane` reaches the web device APIs, File System Access, link handlers, EyeDropper and local fonts in VaneDevices; see docs/agents/modules.md.
import AppKit
import WebKit

/// Filled by `VaneDevices.install()`. Each runs on a page load, a user action or a
/// background sweep, never per frame.
@MainActor package enum DevicesHooks {
    /// The kinds of device a site can be given, as Site Control lists them.
    package enum Kind { case serial, hid, usb, bluetooth }

    /// One row of Settings → Site Permissions for a device a site was given.
    package struct Listed: Identifiable {
        package let id: String
        package let origin: String
        package let text: String
        package let name: String
        package let forget: @MainActor () -> Void
        package init(id: String, origin: String, text: String, name: String, forget: @escaping @MainActor () -> Void) {
            self.id = id; self.origin = origin; self.text = text; self.name = name; self.forget = forget
        }
    }

    /// Adds the page scripts to a new web view configuration.
    package static var install: (WKUserContentController) -> Void = { _ in }
    /// Points the bridges at `web` for this tab.
    package static var attach: (Tab, WKWebView) -> Void = { _, _ in }
    /// Takes the bridges off a web view the tab no longer uses.
    package static var detach: (WKWebView) -> Void = { _ in }
    /// Handles a user-gesture message; false when the message is not one of theirs.
    package static var gesture: (WKScriptMessage, Tab) -> Bool = { _, _ in false }
    package static var forgetPrivate: (_ tabID: UUID) -> Void = { _ in }
    package static var endDocument: (_ tabID: UUID, _ navigationStarted: Bool) -> Void = { _, _ in }
    /// A profile is going, or Reset Permissions (every profile when nil).
    package static var forgetAll: (_ profileID: UUID?) -> Void = { _ in }
    /// A tab talking to hardware is busy, however long it has been in the background.
    package static var inUse: (_ tabID: UUID) -> Bool = { _ in false }
    /// The device chooser or file access question open in this window, if any.
    package static var prompt: (NSWindow) -> SitePermissionPrompt? = { _ in nil }
    /// The names of the devices of this kind the site was given.
    package static var grantNames: (Kind, SitePermissions.Scope?) -> [String] = { _, _ in [] }
    /// Forgets the `index`th device of `grantNames`, if it is still there.
    package static var forget: (Kind, SitePermissions.Scope?, _ index: Int) -> Void = { _, _, _ in }
    /// Every device this profile's sites were given, and every kind of link they open.
    package static var listed: (_ profileID: UUID) -> [Listed] = { _ in [] }
    /// Where a link opens when this profile let a site have its scheme (`registerProtocolHandler`).
    package static var linkAddress: (_ url: URL, _ profileID: UUID) -> URL? = { _, _ in nil }
    /// The kinds of link this tab's site opens, may not open, or asks to open.
    package static var linkHandlers: (Tab) -> [SiteControlModel.LinkHandler] = { _ in [] }
    package static var toggleLinkHandler: (_ scheme: String, Tab) -> Void = { _, _ in }
    /// The page is entering, in or leaving full screen. On entering, WebKit's window is not on screen yet.
    package static var fullscreenChanged: (Tab, WKWebView) -> Void = { _, _ in }
    /// The page's view went into a window, perhaps another one than before.
    package static var windowChanged: (WKWebView) -> Void = { _ in }
    /// What becomes of a key a page in full screen locked: `nil` when it did not, else the
    /// event to go on with, past every shortcut, or none when it is dealt with.
    package static var lockedKey: (NSEvent) -> NSEvent?? = { _ in nil }
    /// Whether the page locked Escape, so that only holding it leaves full screen.
    package static var holdsEscape: (WKWebView) -> Bool = { _ in false }
}
