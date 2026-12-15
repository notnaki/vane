import AppKit
import SwiftUI

/// The sidebar under an open Library stays enabled. Flipping `.disabled` walked every
/// sidebar control, 30–60 ms with a full profile, in the first frame of each open and
/// close. It is inert instead: the panel covers it, hit testing and accessibility follow
/// `libraryOpen`, the keyboard leaves it as the Library opens, the native row hosts
/// refuse focus, and the one form with Return and Escape buttons checks for itself
/// (`CreateSpaceForm`). A hidden sidebar is inert the same way (`SidebarSlideDriver`).
@MainActor final class LibrarySidebarCover {
    /// Whether `window`'s sidebar is under an open Library or hidden (sliding out included).
    static func hidesSidebar(in window: NSWindow?) -> Bool {
        guard let window else { return false }
        return TabStore.all.contains {
            $0.window === window && $0.profileVisible && ($0.libraryOpen || !$0.sidebarShown && !$0.sidebarPeeking)
        }
    }

    /// AppKit is about to hand `responder` the keyboard in `window`; false refuses it.
    /// Rows are native hosts whose inner key views answer for themselves: under an open
    /// Library they are refused here.
    static func admits(_ responder: NSResponder?, in window: NSWindow) -> Bool {
        guard let view = responder as? NSView,
              TabStore.all.contains(where: { $0.window === window && $0.profileVisible && $0.libraryOpen })
        else { return true }
        return !NativeSidebarNavigation.owns(view)
    }

    /// `libraryOpen` changed.
    func follow(_ store: TabStore) {
        guard store.libraryOpen, let window = store.window else { return }
        Self.releaseSidebarFocus(in: window, store: store)
    }

    /// Where the keyboard goes as an opening starts: out of the sidebar, before the
    /// Library's search field asks for it. A page keeps it until then, as before.
    private static func releaseSidebarFocus(in window: NSWindow, store: TabStore) {
        guard store.palette == nil, window.attachedSheet == nil, NSApp.modalWindow == nil,
              let responder = window.firstResponder, responder !== window else { return }
        var view = ((responder as? NSTextView)?.delegate as? NSView) ?? (responder as? NSView)
        while let current = view {
            if current is WebHost { return }
            view = current.superview
        }
        window.makeFirstResponder(nil)
    }
}
