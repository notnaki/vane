import AppKit
import Security
import SwiftUI

// MARK: - The chooser on the page

/// Everything that can happen to the account list once it is up. One enum and one function,
/// so "when does it close" is a table that can be read and asserted rather than a handful of
/// clears scattered across a delegate.
enum ChooserEvent: Equatable {
    /// The username or password field took focus.
    case focus
    /// It lost focus, the user clicked elsewhere on the page, or the page scrolled.
    case blur, click, scroll, input
    /// The page went somewhere, the window stopped being key, or another tab came forward.
    case navigate, resign, tabSwitch
    /// Escape, or a row was picked and the fields are filled.
    case escape, filled

    /// What the page's own dismiss messages mean. A string on the wire rather than four
    /// message names, and one place that turns it back into a case — an unknown reason
    /// still closes the list, because the page only ever sends one to say "not any more".
    init(page reason: String) {
        switch reason {
        case "blur": self = .blur
        case "scroll": self = .scroll
        case "input": self = .input
        case "navigate": self = .navigate
        default: self = .click
        }
    }
}

/// Chromium drops a list of saved accounts under a login form's username field when a site
/// has more than one; Arc shows Chromium's. This is Vane's: a flat card of rows, the site's
/// own favicon on each, the account in primary ink and eight bullets after it — the same
/// shape as a row of Settings ▸ Passwords, so the two read as one feature.
///
/// Drawn as an overlay on the *pane's* web view rather than on the window's card, so a split
/// shows it over the page it belongs to instead of across its neighbour.
package struct PasswordChooser: View {
    @ObservedObject var tab: Tab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    package var body: some View {
        GeometryReader { geo in
            if let generation = tab.passwordGeneration,
               let at = PasswordChooser.place(anchor: generation.anchor, in: geo.size, height: 280) {
                PasswordGenerationCard(website: generation.origin.url.absoluteString,
                    problem: tab.passwordGenerationProblem, use: { tab.useGeneratedPassword($0) },
                    dismiss: { tab.closeChooser(.escape) })
                    .frame(width: min(320, geo.size.width), height: 280, alignment: .top)
                    .offset(x: min(at.x, max(0, geo.size.width - 320)), y: at.y)
                    .onHover { tab.chooserHovered = $0 }
                    .transition(reduced ? .identity : .opacity)
            }
            if let choice = tab.passwordChoice {
                if let at = PasswordChooser.place(
                    anchor: choice.anchor, in: geo.size,
                    height: PasswordChooser.height(rows: choice.accounts.count, in: geo.size)) {
                    PasswordChooserCard(choice: choice, profileID: tab.profileID,
                        width: PasswordChooser.width(of: choice.anchor, in: geo.size),
                        height: PasswordChooser.height(rows: choice.accounts.count, in: geo.size),
                        fill: {
                            guard choice.armed() else { return }
                            tab.fillChosen(host: choice.host, account: $0, port: choice.port, target: choice.target)
                        },
                        manage: {
                            tab.closeChooser(.escape)
                            VanePages.open(.settings(.passwords), profileID: tab.profileID,
                                           from: VanePages.store(of: tab))
                        })
                        .offset(x: at.x, y: at.y)
                        .onHover { tab.chooserHovered = $0 }
                        .transition(reduced ? .identity
                                    : .opacity.combined(with: .scale(scale: Look.appearScale,
                                                                     anchor: .topLeading)))
                } else {
                    // The pane resized, or a split closed, under an anchor that is no longer
                    // on it. Open and invisible is the state this must never sit in.
                    Color.clear.onAppear { tab.closeChooser(.resign) }
                }
            }
        }
        .animation(reduced ? nil : Look.appear, value: tab.passwordChoice == nil)
        .animation(reduced ? nil : Look.appear, value: tab.passwordGeneration == nil)
        // A click on the page, a blur and a scroll all come back from the page itself
        // (see Autofill.script). These two do not, because they never reach it.
        .onReceive(NotificationCenter.default.publisher(
            for: NSWindow.didResignKeyNotification)) { _ in tab.closeChooser(.resign) }
        .onReceive(NotificationCenter.default.publisher(
            for: NSWindow.didResizeNotification)) { _ in tab.closeChooser(.resign) }
        .onChange(of: tab.passwordChoice == nil) { if tab.passwordChoice == nil {
            tab.chooserHovered = false
        } }
    }
}

struct PasswordChooserCard: View {
    let choice: PasswordChoice
    let profileID: UUID
    let width: CGFloat
    let height: CGFloat
    let fill: (String) -> Void
    let manage: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text(choice.accounts.count == 1 ? "Saved password" : "Saved passwords")
                    .font(Look.text.weight(.medium)).foregroundStyle(Look.inkPrimary)
                Text(PasswordOrigin(host: choice.host, port: choice.port).url.absoluteString).font(Look.caption).foregroundStyle(Look.inkSecondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, Look.rowInset + Look.passwordChooserInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: Look.passwordChooserHeader)
            .overlay(alignment: .bottom) { Hairline() }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(choice.accounts.enumerated()), id: \.offset) { i, account in
                            ChooserRow(account: account, host: choice.host,
                                website: PasswordOrigin(host: choice.host, port: choice.port).url.absoluteString,
                                profileID: profileID, selected: i == choice.selected) { fill(account) }
                                .id(i)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: height - PasswordChooser.chromeHeight)
                .onChange(of: choice.selected) { proxy.scrollTo(choice.selected) }
                .onAppear { proxy.scrollTo(choice.selected) }
            }
            .padding(.vertical, Look.passwordChooserInset)
            Button(action: manage) {
                HStack(spacing: Look.inset) {
                    Image(systemName: "key.horizontal").font(Look.rowGlyph)
                    Text("Manage passwords…").font(Look.caption)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(Look.caption)
                }
                .foregroundStyle(Look.inkSecondary)
                .padding(.horizontal, Look.rowInset + Look.passwordChooserInset)
                .frame(height: Look.passwordChooserFooter)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .overlay(alignment: .top) { Hairline() }
        }
        .frame(width: width, alignment: .leading)
        .background(Look.panelFill, in: .rect(cornerRadius: Look.pillRadius))
        .hairline(radius: Look.pillRadius)
        .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius, y: Look.floatShadowY)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Saved logins for \(choice.host)")
        // It appears under the field with no focus change, so say so — and say only the
        // usernames, which is all this view ever knows.
        .onAppear { axAnnounce("\(choice.accounts.count) saved logins for \(choice.host). "
                              + "Up and Down to choose, Return to fill, Escape to dismiss.") }
    }
}

// MARK: chooser rules

extension PasswordChooser {
    static var chromeHeight: CGFloat {
        Look.passwordChooserHeader + Look.passwordChooserFooter + Look.passwordChooserInset * 2
    }
    /// How long after a fill a focus event is ignored. Filling takes the focus out of the
    /// page and hands it back, which is another `focusin` — without this, the list the user
    /// just chose from reopens on top of the form they wanted to submit.
    static let refillGrace: TimeInterval = 1

    /// The dismiss rule, whole, in one place. Focus is the only thing that opens the list;
    /// everything else closes it — except the blur caused by pressing a row, which is the
    /// mouse-*down* of the click that is about to pick that row. Closing on it loses every
    /// click the list exists for, so a blur with the pointer inside the list is ignored.
    static func opens(_ event: ChooserEvent, sinceFill: TimeInterval,
                      pointerInside: Bool = false) -> Bool {
        switch event {
        case .focus: sinceFill >= refillGrace
        case .blur: pointerInside
        case .click, .scroll, .input, .navigate, .resign, .tabSwitch, .escape, .filled: false
        }
    }

    /// The rows plus the footer. Fixed per account, so nothing shifts as the list is walked,
    /// and known before the list is drawn — `Engine` needs it to decide whether the list
    /// would be on screen at all.
    static func height(rows: Int, in viewport: CGSize = CGSize(width: 800, height: 600)) -> CGFloat {
        guard rows > 0 else { return 0 }
        let available = max(1, floor((viewport.height - chromeHeight) / Look.passwordChooserRow))
        return chromeHeight + min(CGFloat(rows), 4, available) * Look.passwordChooserRow
    }

    /// As wide as the field it hangs off, so it reads as part of the form — but never
    /// narrower than a username needs, and never wider than the pane it is drawn in.
    static func width(of anchor: CGRect, in viewport: CGSize) -> CGFloat {
        min(max(anchor.width, Look.chooserWidth), max(0, viewport.width))
    }

    /// Where the list actually goes: under the field, and never outside the page.
    ///
    /// Nil for an anchor that is not on screen at all. A page can put its input anywhere,
    /// including far off the viewport, and a list pinned to nothing is one the user cannot
    /// see to dismiss and cannot tell is there.
    static func place(anchor: CGRect, in viewport: CGSize, height: CGFloat) -> CGPoint? {
        guard viewport.width.isFinite, viewport.height.isFinite,
              anchor.minX.isFinite, anchor.minY.isFinite, anchor.width.isFinite,
              anchor.width >= 0, height.isFinite, height > 0,
              viewport.width > 0, viewport.height >= height,
              anchor.minX >= 0, anchor.minY >= 0,
              anchor.minX <= viewport.width, anchor.minY <= viewport.height else { return nil }
        let w = width(of: anchor, in: viewport)
        return CGPoint(x: min(max(0, anchor.minX), max(0, viewport.width - w)),
                       y: min(max(0, anchor.minY), max(0, viewport.height - height)))
    }

    /// ↑↓ inside the list. Wraps, because it is a menu-shaped popup of two or three rows and
    /// every menu on the Mac wraps; the settings list, which can be long, clamps instead.
    static func step(_ index: Int, by delta: Int, of count: Int) -> Int {
        guard count > 0 else { return 0 }
        return ((index + delta) % count + count) % count
    }

    /// ↑↓ and Return while the list is up, taken before Peek's and the keybinding registry's
    /// — it is the newest thing on screen. Escape is *not* here: it goes through the
    /// window's own Escape order, with the multi-select and the stop. See `VaneWindow`.
    @MainActor package static func handleKey(_ event: NSEvent) -> Bool {
        // Only the modifiers a *chord* would use. An arrow key carries .function and
        // .numericPad of its own, so testing the whole device-independent mask rejects every
        // arrow there is — which is exactly how this went unnoticed the first time.
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
              let tab = WebsitePopupWindow.tab(in: event.window)
                ?? TabStore.all.first(where: { $0.window === event.window })?.active,
              tab.passwordChoice != nil else { return false }
        // This monitor sees every key in the app. A list that a focus in the page opened
        // answers only keys typed into that page: Return in Find or the command bar is not
        // a choice of account, and the page may have focused its login to wait for one.
        if tab.chooserFollowsFocus, !tab.pageHoldsKeyboard {
            tab.closeChooser(.input)
            return false
        }
        if event.modifierFlags.contains(.shift), [126, 125, 36, 76].contains(event.keyCode) { return false }
        // A held Return auto-repeating into a list that just opened on its own (say the page
        // got the keyboard back when the command bar closed) is not a choice of account.
        if event.isARepeat, tab.chooserFollowsFocus, [36, 76].contains(event.keyCode) { return true }
        switch event.keyCode {
        case 126: tab.moveChoice(-1)
        case 125: tab.moveChoice(1)
        case 36, 76:
            // Swallowed, not passed on: the page focused its login for this very key.
            if tab.passwordChoice?.armed() == true { tab.fillSelected() }
        default:
            tab.closeChooser(.input)
            return false // let the original key reach the field
        }
        return true
    }

    /// Native events also cover clicks in browser chrome and pages that suppress DOM
    /// events. Preserve clicks inside the card so its buttons still receive mouse-up.
    @MainActor package static func handlePointer(_ event: NSEvent) {
        guard [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) else { return }
        let groups = TabStore.all.filter { $0.window === event.window }.map(\.everyTab)
            + (WebsitePopupWindow.tab(in: event.window).map { [[$0]] } ?? [])
        for tabs in groups {
            for tab in tabs where tab.existingWeb?.window === event.window {
                guard let web = tab.existingWeb else { continue }
                if let generation = tab.passwordGeneration {
                    let size = web.bounds.size
                    let point = web.convert(event.locationInWindow, from: nil)
                    let topPoint = CGPoint(x: point.x, y: web.isFlipped ? point.y : size.height - point.y)
                    let at = place(anchor: generation.anchor, in: size, height: 280)
                    let inside = at.map {
                        CGRect(x: min($0.x, max(0, size.width - 320)), y: $0.y, width: min(320, size.width), height: 280).contains(topPoint)
                    } ?? false
                    if !inside { tab.closeChooser(.click) }
                }
                guard let choice = tab.passwordChoice else { continue }
                let size = web.bounds.size
                let point = web.convert(event.locationInWindow, from: nil)
                let topPoint = CGPoint(x: point.x, y: web.isFlipped ? point.y : size.height - point.y)
                let height = height(rows: choice.accounts.count, in: size)
                let at = place(anchor: choice.anchor, in: size, height: height)
                let inside = at.map {
                    CGRect(origin: $0, size: CGSize(width: width(of: choice.anchor, in: size), height: height))
                        .contains(topPoint)
                } ?? false
                if !inside { tab.closeChooser(.click) }
            }
        }
    }

    /// Escape, taken before anything else on the window: the list is the most recent thing
    /// on screen, so it is what Escape means. Returns true when it acted, so the caller
    /// swallows the key — see `VaneWindow.sendEvent`.
    @MainActor static func dismiss(in window: NSWindow?) -> Bool {
        guard let tab = WebsitePopupWindow.tab(in: window)
                ?? TabStore.all.first(where: { $0.window === window })?.active,
              tab.passwordChoice != nil || tab.passwordGeneration != nil else { return false }
        tab.closeChooser(.escape)
        return true
    }
}

private struct ChooserRow: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let account: String
    let host: String
    let website: String
    let profileID: UUID
    let selected: Bool
    let fill: () -> Void
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    var body: some View {
        Button(action: fill) {
            HStack(spacing: Look.inset) {
                PasswordSiteIcon(host: host, profileID: profileID)
                VStack(alignment: .leading, spacing: 3) {
                    Text(account.isEmpty ? "No username" : account)
                        .font(Look.text.weight(.medium)).foregroundStyle(Look.inkPrimary)
                        .lineLimit(1).truncationMode(.middle)
                    Text(website).font(Look.caption).foregroundStyle(Look.inkSecondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Image(systemName: "return").font(Look.caption)
                    .foregroundStyle(Look.inkSecondary).opacity(selected || hovered ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Look.rowInset)
            .frame(height: Look.passwordChooserRow)
            .background(fill(for: selected, hovered: hovered),
                        in: .rect(cornerRadius: Look.chipRadius))
            .padding(.horizontal, Look.passwordChooserInset)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: hovered)
        .accessibilityLabel(account.isEmpty ? "Fill saved password for \(host)"
                            : "Fill \(account) for \(host)")
        .accessibilityValue("Password hidden")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// Hover wins over the selection, so the row under the pointer is always the one that
    /// looks like it will be clicked.
    private func fill(for selected: Bool, hovered: Bool) -> Color {
        hovered ? chromeTheme.hovered : (selected ? chromeTheme.accentSelected : .clear)
    }
}

// MARK: - The save offer

/// Asking before storing a credential is the whole trust boundary here — never silent.
///
/// A card, not a toast: it carries a decision with three answers, so it is shaped like the
/// rest of Vane's floating surfaces (Look.cardRadius, the panel fill, a hairline and the
/// float shadow) and hangs at the top of the page card where the address pill points.
struct PasswordOffer: View {
    @ObservedObject var tab: Tab
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    var body: some View {
        Group {
            if let offer = tab.pendingSave {
                PasswordOfferCard(offer: offer, profileID: tab.profileID,
                    problem: tab.passwordSaveProblem,
                    dismiss: { tab.pendingSave = nil }, save: { tab.confirmSaveAsync() },
                    never: { tab.neverSaveHere() },
                    saveReviewed: { tab.confirmSaveAsync(origin: $0, account: $1, password: $2) })
                    .id(offer.id)
                    .transition(reduceMotion || batterySaver.isActive ? .identity
                        : .opacity.combined(with: .scale(scale: Look.appearScale, anchor: .topTrailing)))
            }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.appear, value: tab.pendingSave?.id)
    }
}

struct PasswordOfferCard: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let offer: PendingSave
    let profileID: UUID
    var problem: String? = nil
    let dismiss: () -> Void
    let save: () -> Void
    let never: () -> Void
    var saveReviewed: ((PasswordOrigin, String, String) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @State private var reviewing = false
    /// A script-submitted login raises this card unasked, and Review… turns into Save/Update
    /// under the pointer: neither press counts until the button has been there a moment.
    @State private var armedAt = ContinuousClock.now
    @State private var draftAccount = ""
    @State private var draftPassword = ""
    @State private var revealRequest = UUID()
    @State private var revealProblem: String?
    /// Revealing what is about to be saved is a check on Vane, not a secret being handed
    /// out — it is the user's own password, which they just typed into the page.
    @State private var revealed = false

    var body: some View {
        VStack(alignment: .leading, spacing: Look.cardInset) {
            header
            if reviewing {
                VStack(alignment: .leading, spacing: Look.inset) {
                    Text("Website").font(Look.caption).foregroundStyle(Look.inkSecondary)
                    Text(offer.origin.url.absoluteString).textSelection(.enabled)
                    Text("Username").font(Look.caption).foregroundStyle(Look.inkSecondary)
                    TextField("Username (optional)", text: $draftAccount).textFieldStyle(.roundedBorder)
                    PasswordDraftField(text: $draftPassword)
                }
            } else { credential }
            if let revealProblem { Text(revealProblem).font(Look.caption).foregroundStyle(Look.warning) }
            Text("Submitted password · Sign-in success is unverified")
                .font(Look.caption).foregroundStyle(Look.inkSecondary)
            if let problem {
                Text(problem).font(Look.caption).foregroundStyle(Look.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Label("Saved on this Mac", systemImage: "lock")
                    .font(Look.caption).foregroundStyle(Look.inkSecondary)
                Spacer(minLength: 0)
            }
            buttons
        }
            .padding(Look.cardInset)
            .frame(maxWidth: Look.offerWidth, alignment: .leading)
            .background(Look.panelFill, in: .rect(cornerRadius: Look.pillRadius))
            .hairline(radius: Look.pillRadius)
            .shadow(color: Look.floatShadow, radius: Look.floatShadowRadius,
                    y: Look.floatShadowY)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(offer.title)
            .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: reviewing)
            // A credential decision is the first thing in the window worth reaching, not the
            // last. Not .isModal, though: the page underneath stays usable.
            .accessibilitySortPriority(2)
            // It appears on its own, with no focus change and no sound — say so.
            .onAppear { axAnnounce(offer.title) }
            .onDisappear { revealRequest = UUID(); revealed = false; draftPassword = "" }
            .task(id: revealed) {
                guard revealed else { return }
                try? await Task.sleep(for: PasswordValue.revealFor)
                if !Task.isCancelled { revealed = false }
            }
    }

    private var header: some View {
        HStack(spacing: Look.inset) {
            PasswordSiteIcon(host: offer.host, profileID: profileID)
            VStack(alignment: .leading, spacing: 4) {
                Text(offer.update ? "Update password?" : "Save password?")
                    .font(Look.heading).foregroundStyle(Look.inkPrimary)
                Text(offer.origin.url.absoluteString).font(Look.caption).foregroundStyle(Look.inkSecondary)
                    .lineLimit(1).truncationMode(.middle)
                // A sign-in embedded from another site is saved for that site, not this page.
                if let page = offer.page {
                    Text("Signed in through \(page.host)").font(Look.caption).foregroundStyle(Look.inkTertiary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark").font(Look.glyph)
                    .frame(width: Look.control, height: Look.control)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain).foregroundStyle(Look.inkTertiary)
            .help("Not now")
            .accessibilityLabel("Not now")
        }
    }

    /// What is about to be stored, so "Save" is never a blind yes: the account, and the
    /// password as bullets until the eye is used.
    private var credential: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Username").font(Look.caption).foregroundStyle(Look.inkSecondary)
                Text(offer.account.isEmpty ? "No username" : offer.account)
                    .font(Look.text).foregroundStyle(Look.inkPrimary)
                    .lineLimit(1).truncationMode(.middle)
            }
            .padding(Look.rowInset)
            Hairline().padding(.horizontal, Look.rowInset)
            HStack(spacing: Look.inset) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Password").font(Look.caption).foregroundStyle(Look.inkSecondary)
                    PasswordValue(value: revealed ? offer.password : nil)
                }
                Spacer(minLength: 0)
                PasswordEyeButton(revealed: revealed) {
                    if revealed { revealed = false; return }
                    revealRequest = UUID()
                    let request = revealRequest
                    Passwords.authenticate("show the submitted password for \(offer.host)") { ok in
                        guard revealRequest == request else { return }
                        if ok { revealed = true; revealProblem = nil }
                        else { revealProblem = "Authentication was not completed. Try again with your Mac login password." }
                    }
                }
            }
            .padding(Look.rowInset)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(chromeTheme.controlFill, in: .rect(cornerRadius: Look.chipRadius))
        // The password is the user's own and is on its way into their keychain, but it is
        // still not something VoiceOver should read out unprompted.
        .accessibilityElement(children: .contain)
    }

    private var buttons: some View {
        HStack(spacing: Look.inset) {
            Spacer(minLength: 0)
            Button("Never", action: never).buttonStyle(.bordered)
                .help("Never save passwords for \(offer.host)")
                .accessibilityLabel("Never save passwords for \(offer.host)")
            Button(reviewing ? (offer.update ? "Update" : "Save") : "Review…") {
                guard ContinuousClock.now - armedAt >= SitePermissionPrompt.armDelay else { return }
                armedAt = .now
                if !reviewing {
                    draftAccount = offer.account
                    draftPassword = offer.password
                    reviewing = true
                } else {
                    if let saveReviewed { saveReviewed(offer.origin, draftAccount, draftPassword) }
                    else { save() }
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(reviewing && draftPassword.isEmpty)
        }
        .controlSize(.large)
    }
}

package struct PasswordEyeButton: View {
    let revealed: Bool
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    package init(revealed: Bool, action: @escaping () -> Void) {
        self.revealed = revealed
        self.action = action
    }

    package var body: some View {
        Button(action: action) {
            Image(systemName: "eye")
                .overlay {
                    Rectangle().frame(width: 1.5, height: 20).rotationEffect(.degrees(-45))
                        .scaleEffect(y: revealed ? 1 : 0)
                        .id(reduceMotion || batterySaver.isActive)
                }
                .font(Look.rowGlyph)
                .frame(width: 28, height: 28).contentShape(.rect)
        }
        .buttonStyle(CompactControlStyle(size: 28)).foregroundStyle(Look.inkSecondary)
        .help(revealed ? "Hide password" : "Show password")
        .accessibilityLabel(revealed ? "Hide password" : "Show password")
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: revealed)
        .vaneMotionPolicy()
    }
}

package struct PasswordDraftField: View {
    @Binding var text: String
    /// Off inside a labelled `SettingsRow`, which already says "Password".
    var labeled = true
    @State private var revealed = false
    @State private var options = PasswordGenerator.Options()
    @State private var configuring = false
    @State private var revealRequest = UUID()
    @State private var revealProblem: String?

    package init(text: Binding<String>, labeled: Bool = true) {
        _text = text
        self.labeled = labeled
    }

    package var body: some View {
        VStack(alignment: .leading, spacing: Look.inset) {
            if labeled { Text("Password").font(Look.caption).foregroundStyle(Look.inkSecondary) }
            HStack(spacing: Look.inset) {
                Group {
                    if revealed { TextField("Password", text: $text) }
                    else { SecureField("Password", text: $text) }
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13, design: .monospaced))
                PasswordEyeButton(revealed: revealed) {
                    if revealed { revealed = false; return }
                    revealRequest = UUID()
                    let request = revealRequest
                    Passwords.authenticate("show this password") { ok in
                        guard revealRequest == request else { return }
                        if ok { revealed = true; revealProblem = nil }
                        else { revealProblem = "Authentication was not completed. Try again with your Mac login password." }
                    }
                }
            }
            if let revealProblem { Text(revealProblem).font(Look.caption).foregroundStyle(Look.warning) }
            Button { configuring.toggle() } label: {
                Label("Generate password…", systemImage: "sparkles")
            }.buttonStyle(.plain).font(Look.caption).foregroundStyle(Color.accentColor)
                .popover(isPresented: $configuring) {
                    VStack(alignment: .leading, spacing: Look.cardInset) {
                        PasswordGeneratorOptions(options: $options)
                        Button("Use generated password") {
                            text = PasswordGenerator.generate(options: options)
                            configuring = false
                        }.disabled(!options.hasCharacters)
                    }.padding(Look.cardInset).frame(width: 280)
                }
        }
        .onDisappear { revealRequest = UUID(); revealed = false }
        .task(id: revealed) {
            guard revealed else { return }
            try? await Task.sleep(for: PasswordValue.revealFor)
            if !Task.isCancelled { revealed = false }
        }
    }
}

/// Fixed-length masking is shared by the manager and both page popups. Revealed, it is
/// monospaced with digits and symbols tinted apart from letters, the way Safari shows a
/// password, so l/1/I and O/0 can be told apart. VoiceOver hears the plain value.
package struct PasswordValue: View {
    let value: String?
    package enum Kind: Equatable { case letter, digit, symbol }

    package init(value: String?) { self.value = value }

    package var body: some View {
        Group {
            if let value { Text(Self.styled(value)) }
            else { Text(PasswordValue.dots).tracking(1.5).foregroundStyle(Look.inkPrimary) }
        }
        .font(.system(size: 14, weight: .medium, design: .monospaced))
        .lineLimit(1).truncationMode(.tail)
        .accessibilityLabel("Password")
        .accessibilityValue(PasswordValue.spoken(value))
    }

    static func kind(_ character: Character) -> Kind {
        character.isLetter ? .letter : character.isNumber ? .digit : .symbol
    }

    static func styled(_ value: String) -> AttributedString {
        var out = AttributedString()
        for character in value {
            var run = AttributedString(String(character))
            switch kind(character) {
            case .letter: run.foregroundColor = Look.inkPrimary
            case .digit: run.foregroundColor = Color(nsColor: .systemBlue)
            case .symbol: run.foregroundColor = Color(nsColor: .systemPink)
            }
            out += run
        }
        return out
    }
}

package struct PasswordSiteIcon: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let host: String
    let profileID: UUID

    package init(host: String, profileID: UUID) {
        self.host = host
        self.profileID = profileID
    }

    package var body: some View {
        CachedFavicon(cache: Favicons.cache(for: profileID), url: URL(string: "https://" + host)) {
            SiteIcon(icon: $0, fallback: "key.fill", size: Look.rowIcon)
        }
            .frame(width: 32, height: 32)
            .background(chromeTheme.controlFill, in: .rect(cornerRadius: Look.chipRadius))
            .accessibilityHidden(true)
    }
}

extension PasswordValue {
    /// What a hidden password looks like. Eight bullets whatever the real length — the
    /// length of a password is itself worth not leaking.
    package static let dots = "\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}\u{2022}"
    /// How long a revealed password stays on screen. Long enough to type it somewhere,
    /// short enough that a settings window left open is not a password on a wall.
    package static let revealFor: Duration = .seconds(60)
    /// What VoiceOver is allowed to say about a row: the password only while it is on
    /// screen, which means only after the user authenticated to put it there.
    package static func spoken(_ revealed: String?) -> String { revealed ?? "Password hidden" }
}
