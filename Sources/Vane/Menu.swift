import AppKit
import UniformTypeIdentifiers
import VaneCore
import WebKit

/// Leave website-priority keys in the responder chain while keeping explicit menu
/// activation available. Validation must not disable an otherwise usable menu command.
/// Stays in vane: its `performKeyEquivalent` runs on every key press. The menu bar itself is
/// built in VaneMenu (Sources/VaneMenu/Menu.swift).
@MainActor package final class ShortcutMenu: NSMenu {
    override package func performKeyEquivalent(with event: NSEvent) -> Bool {
        let chord = Keybinding(event: event), plain = Keybinding(event: event, plain: true)
        let window = event.window
        if MainActor.assumeIsolated({
            guard let chord, let plain else { return false }
            return Keybindings.keepsKeyForResponder(Keybindings.recorded(chord, plain: plain), in: window ?? NSApp.keyWindow)
        }) { return false }
        return super.performKeyEquivalent(with: event)
    }
}

/// Menu items whose action is just a closure. NSMenuItem needs an ObjC target, so this is
/// the smallest thing that gives one; each item retains its own target.
/// Stays in vane beside `ShortcutMenu`: AppKit validates and fires it from the key-equivalent
/// path.
@MainActor package final class Act: NSObject, NSMenuItemValidation {
    package let run: () -> Void
    /// Asked by `NSMenu.autoenablesItems`, which otherwise enables anything whose target
    /// answers the action — that is every item here. Nil means "always live", which is what
    /// nearly all of them want; `validated` sets it for the ones that do not.
    package var enabled: (() -> Bool)?
    package init(_ run: @escaping () -> Void) { self.run = run }
    @objc package func fire() {
        // Spaces manages enabled states itself, so validation alone cannot protect the
        // browser behind the welcome. Recheck when any closure-backed item executes.
        guard !FirstLaunch.isPresenting,
              Keybindings.runs(modal: NSApp.modalWindow != nil, sheet: Keybindings.sheetIsUp) else { return }
        run()
    }
    package func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // AppKit still offers key equivalents to the main menu while a modal session is up,
        // and a closure-backed item answers its own action — so without this, ⌘W and ⌘T still
        // fired behind the "Quit Vane?" card after the key monitor had stood down. See
        // `Keybindings.runs`.
        guard !FirstLaunch.isPresenting,
              Keybindings.runs(modal: NSApp.modalWindow != nil, sheet: Keybindings.sheetIsUp) else { return false }
        return enabled?() ?? true
    }
}

/// One-line text prompt. ponytail: an NSAlert with an accessory field, not a window — a
/// name is one string and this is not the settings surface.
/// Not private: the sidebar's "Rename Space…" is the same prompt, and two copies of an
/// alert is exactly how two prompts drift apart.
@MainActor package func askForName(_ title: String, _ initial: String = "") -> String? {
    let alert = NSAlert()
    alert.messageText = title
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
    field.stringValue = initial
    field.setAccessibilityLabel(title)
    alert.accessoryView = field
    alert.addButton(withTitle: "OK")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let name = field.stringValue.trimmingCharacters(in: .whitespaces)
    return name.isEmpty ? nil : name
}

@MainActor package enum PageSaving {
    package static func save(_ tab: Tab) {
        guard tab.easelID == nil, let url = tab.currentURL, let web = tab.existingWeb else { return }
        let document = tab.readingDocumentGeneration
        let itself = NSSelectorFromString("_getMainResourceDataWithCompletionHandler:")
        let pdf = web.responds(to: itself) ? tab.navigationState.suggestedFilename(for: url) : nil
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name(title: TidyTitles.title(for: tab), host: url.host, pdf: pdf)
        // Keeps the extension on a name typed over the whole of the offered one.
        panel.allowedContentTypes = [pdf == nil ? .webArchive : .pdf]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        // Pages reload and move on behind the panel, and half a PDF is no PDF.
        let changed = tab.existingWeb !== web || tab.readingDocumentGeneration != document
        guard !changed, pdf == nil || !web.isLoading else {
            Toasts.show("Couldn’t save page", kind: .error,
                        detail: changed ? "It changed before it was saved." : "It is still loading.")
            return
        }
        func write(_ result: Result<Data, any Error>) {
            // Atomic, so a failed write leaves a replaced file as it was; and said, not silent.
            do { try result.get().write(to: destination, options: .atomic) }
            catch { Toasts.show("Couldn’t save page", kind: .error, detail: error.localizedDescription) }
        }
        guard pdf != nil else { web.createWebArchiveData { write($0) }; return }
        let reply: @convention(block) (NSData?, NSError?) -> Void = { data, error in
            MainActor.assumeIsolated {
                guard let data, data.length > 0 else { return write(.failure(error ?? (CocoaError(.fileReadUnknown) as NSError))) }
                write(.success(data as Data))
            }
        }
        web.perform(itself, with: unsafeBitCast(reply, to: AnyObject.self))
    }

    /// The name the panel offers. A PDF (`pdf`, the site's name for it) is saved as itself, not
    /// in an archive only a browser opens. Cut to what a disk takes, or Save would only complain
    /// that the name is too long: a post's title can be the whole post.
    package nonisolated static func name(title: String, host: String?, pdf: String?) -> String {
        let (stem, ext) = FileName.parts(pdf.map { FileName.safe($0) } ?? (title.isEmpty ? host ?? "Page" : title) + ".webarchive")
        return stem + ext
    }
}

/// Menus carry live state (checkmarks, the bookmarks and history lists), so they are
/// rebuilt rather than mutated in place. The building lives in VaneMenu.
@MainActor package func rebuild() { MenuHooks.rebuild() }
