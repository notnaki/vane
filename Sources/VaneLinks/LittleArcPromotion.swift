import AppKit
import vane

/// Little Vane's "Open in ▸": handing the floating page over to a Space and closing the
/// window, and the menu of Spaces the chevron and ⌥⌘O pop up. Moved out of vane's
/// LittleArc.swift; vane reaches it through `LinksHooks.moveLittle` / `pickSpace`, once
/// per click or ⌘O, never per frame.
extension LittleArc {
    /// Hand the page over to an ordinary window and close the Little Arc. The tab arrives on
    /// the same page with the same back/forward list and scroll offset — `park` + `resume`
    /// is the same pair a Space switch goes through — rather than as a fresh load of the
    /// url, which would lose wherever the user had clicked to.
    ///
    /// ponytail: the page is re-created in the target window rather than the live `Tab`
    /// being moved between stores. Moving it would keep the WebContent process, but every
    /// callback on that tab is bound to the store it was made in, so it is a rebind and a
    /// hand-off either way. Ceiling: the page reloads from its interaction state, so an
    /// unsubmitted form goes with it but a video restarts.
    package static func move(_ store: TabStore, to space: Space?) {
        // The page loads again where it lands, so it is asked as a close is.
        store.leaving(store.tabs) { moveNow(store, to: space) }
    }

    private static func moveNow(_ store: TabStore, to space: Space?) {
        // Nothing to hand over yet — ⌘O pressed before the first navigation committed. The
        // window stays, because closing it here would throw the link away.
        guard let page = page(of: store) else { return }
        // With no browser window the url goes into the one being opened for it, so it comes
        // up on the page instead of behind the new-tab bar; an existing window gets a tab.
        //
        // The window has to be the same kind as this one. A private page
        // goes to a Private Window of the same profile and, if none is up, to a fresh one;
        // it never falls through to an ordinary window, which would write the page into
        // history and keep its cookies.
        let isPrivate = store.isPrivate
        let profile: Profile
        if let space, !isPrivate {
            let manager = ProfileManager.shared
            guard let owner = manager.profiles.first(where: { $0.id == space.profileID }),
                  manager.spaces(for: owner.id).contains(where: { $0.id == space.id }) else { return }
            profile = owner
        } else {
            profile = store.profile
        }
        // The selected Space owns the destination's profile and website data, even when
        // the floating page came from another profile.
        let existing = Windows.current(in: profile.id, isPrivate: isPrivate)
        let target = existing ?? Windows.open(isPrivate: isPrivate, urls: [page.url],
                                              profile: profile, space: space)
        // A Private Window holds no Space, and `switchTo` refuses on one — so it is not
        // asked, rather than asked and quietly ignored.
        if let space, !isPrivate, target.currentSpaceID != space.id { target.switchTo(space: space) }
        let moved = existing == nil
            ? (target.tabs.first { $0.currentURL == page.url } ?? target.newBlankTab())
            : target.newBlankTab()
        hand(page, into: moved, of: target, from: store,
             saying: LittleArc.moved(to: space?.name, isPrivate: isPrivate))
        store.window?.close()
    }

    /// ⌥⌘O and the button: the Spaces this page can be dropped into, the current one ticked.
    /// ponytail: an NSMenu popped up by hand rather than a SwiftUI `Menu`, so the button and
    /// the shortcut open exactly the same list — SwiftUI has no way to open a `Menu` from a
    /// key press.
    package static func showSpaceMenu(_ store: TabStore) {
        // A private Little Vane has no Spaces to pick between, and its button draws no
        // chevron. ⌥⌘O still reaches here, and the one thing there is to do is the thing
        // ⌘O does — better than a menu with nothing in it, or a key that does nothing.
        guard !store.isPrivate else { return move(store, to: targetSpace(for: store)) }
        guard let window = store.window else { return }
        // Under the bar's trailing end, which is where the button is. In screen coordinates
        // (`in: nil`) rather than the content view's: an NSHostingView is flipped and the
        // same arithmetic would have put the menu at the other end of the window.
        let frame = window.frame
        let at = NSPoint(x: frame.maxX - Look.inset - menuWidth,
                         y: frame.maxY - Look.littleTopInset - Look.pillHeight)
        store.barHeld += 1
        defer { store.barHeld -= 1 }
        spaceMenu(store).popUp(positioning: nil, at: at, in: nil)
    }

    /// How far left of the window's trailing edge the menu is hung, so it drops under the
    /// button rather than off the side of the screen. ponytail: a number, not the button's
    /// measured frame — reading that back out of SwiftUI is an anchor preference and a
    /// coordinate space for one popover position. AppKit clamps it to the screen anyway.
    private static let menuWidth: CGFloat = 180

    package static func spaceMenu(_ store: TabStore) -> NSMenu {
        // Titled, because an untitled NSMenu is one VoiceOver announces as "menu": this is
        // the same sentence the button carries.
        let menu = NSMenu(title: "Open in")
        // Spaces only. There is no "Open in Window" row any more: a browser window is always
        // in a Space, so "put this in a window" and "put this in a Space" are the same
        // question, and the answer this window is offering is which Space. Include other
        // profiles too, in the same order as the sidebar's Space strip.
        let showing = targetSpace(for: store)?.id
        let spaces = ProfileManager.shared.allSpaces
        // Every row hands the page to an ordinary window, which is what this menu is for;
        // a private store never gets here (`showSpaceMenu` answers it before this is built).
        for space in spaces {
            let row = entry(space.name) { move(store, to: space) }
            // The Space's own glyph, as the sidebar and the Spaces menu draw it. The
            // description is what a screen reader reads, so the row is not "image, Work".
            row.image = Spaces.iconImage(space.icon ?? "cloud", description: space.name)
            row.state = space.id == showing ? .on : .off
            menu.addItem(row)
        }
        return menu
    }

    /// NSMenuItem needs an ObjC target and does not retain it. Menu.swift's version of this
    /// is private to that file, and one item type is not worth exporting.
    private static func entry(_ title: String, _ run: @escaping () -> Void) -> NSMenuItem {
        let act = MenuAction(run)
        let item = NSMenuItem(title: title, action: #selector(MenuAction.fire), keyEquivalent: "")
        item.target = act
        item.representedObject = act // NSMenuItem.target is weak; the menu owns its action.
        return item
    }

    /// The closure behind one of those items.
    @MainActor private final class MenuAction: NSObject {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
        @objc func fire() { run() }
    }
}
