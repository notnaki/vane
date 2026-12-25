import AppKit
import SwiftUI
import Synchronization

/// Vane's look, in one place, so views built in parallel come out matching. Every number a
/// view would otherwise invent lives here. The numbers are Arc's, measured off the reference
/// screenshots at 2x (scratchpad `ARC-LOOK.md`): fills are white-over-ground alphas, type
/// sizes were matched by rendering the same strings with SF and comparing widths.
package enum Look {
    /// The hazard tape round a Developer Mode page, and its "DEV" tag.
    static let developerYellow = Color(red: 1.0, green: 0.82, blue: 0.0)
    package static let sidebarWidth: CGFloat = 228
    /// Interface style: Default, Streamlined — a denser sidebar and command bar — or Mac, set as one
    /// style rather than separate presets. All three switch live: SwiftUI follows `InterfaceStyle`,
    /// and browser windows re-seat their traffic lights when Mac comes or goes.
    package static let interfaceStyleKey = "interfaceStyle"
    /// Interface style › Mac: Safari-like chrome — Liquid Glass buttons in a roomier top row,
    /// Finder's folder icon, a hairline beside a frameless page — on Streamlined's density.
    /// See `MacStyle.swift`.
    package static var mac: Bool { interfaceStyle.mac }

    /// SwiftUI tracks the same choice that native layout and hit testing read.
    /// Geometry helpers also run off the main actor; keep their reads synchronous.
    @Observable package final class InterfaceStyle: Sendable {
        /// 0 Default, 1 Streamlined, 2 Mac.
        private let style = Atomic(InterfaceStyle.code(UserDefaults.vane.string(forKey: Look.interfaceStyleKey)))

        private static func code(_ style: String?) -> UInt8 {
            switch style { case "mac": 2; case "streamlined": 1; default: 0 }
        }

        /// Mac shares Streamlined's density.
        var streamlined: Bool {
            access(keyPath: \.streamlined)
            return style.load(ordering: .relaxed) != 0
        }

        var mac: Bool {
            access(keyPath: \.mac)
            return style.load(ordering: .relaxed) == 2
        }

        @MainActor package func update(_ style: String) {
            let next = Self.code(style), old = self.style.load(ordering: .relaxed)
            guard next != old else { return }
            let density = (next != 0) != (old != 0), mac = (next == 2) != (old == 2)
            // Notify only the readers whose value changes; store inside so they see it.
            switch (density, mac) {
            case (true, true):
                withMutation(keyPath: \.streamlined) {
                    withMutation(keyPath: \.mac) { self.style.store(next, ordering: .relaxed) }
                }
            case (true, false): withMutation(keyPath: \.streamlined) { self.style.store(next, ordering: .relaxed) }
            case (false, true): withMutation(keyPath: \.mac) { self.style.store(next, ordering: .relaxed) }
            case (false, false): self.style.store(next, ordering: .relaxed)
            }
            guard mac else { return }
            NotificationCenter.default.post(name: Look.macStyleChanged, object: nil)
            // The lights sit on the top row's centre line, in browser and Little Vane windows.
            for window in NSApp?.windows ?? [] { (window as? VaneWindow)?.centreTrafficLights() }
        }
    }

    /// Posted on the main actor after Mac style comes or goes, for chrome AppKit places by
    /// hand: the Library's lifted lights and hidden Space-swipe previews.
    package static let macStyleChanged = Notification.Name("VaneMacStyleChanged")

    package static let interfaceStyle = InterfaceStyle()
    static var streamlined: Bool { interfaceStyle.streamlined }

    /// Settings cards, the find bar, and compact popovers. Arc's card corner is tight —
    /// 5–6pt fitted to the 2x corner profile — while their rows are round; they are not one
    /// family.
    package static let cardRadius: CGFloat = 6
    /// Floating sidebar and page are sibling surfaces with matching corners.
    static let floatingSidebarRadius: CGFloat = pageRadius
    /// Equal clearance from the window edges, independent of the page card spacing.
    static let floatingSidebarGap: CGFloat = 5
    /// How far past a peeking sidebar the pointer goes before it slides away (Arc-like).
    static let peekReleaseDistance: CGFloat = 80
    /// How long the pointer stays out of the window before a peeking sidebar slides away,
    /// so flicking past the window's edge and back does not flash it open and shut.
    static let peekLeaveDelay: Duration = .milliseconds(400)
    /// A defined rim separates the floating Space surface from the page beneath it.
    static let floatingSidebarStroke = Color.white.opacity(0.4)
    static let floatingSidebarStrokeWidth: CGFloat = 1
    /// The page card — the sheet a page is drawn on, and the outline standing where one will
    /// go. Its own number, and a generous one: it is the only corner in the window that is
    /// read *against* the window's own, which macOS 26 rounds hard, and a settings card's
    /// 6pt inside that reads as a pinch rather than as a corner. Arc's is 8–10.
    package static let pageRadius: CGFloat = 10
    /// A dark rim stays visible over even the brightest Space wash. The soft outline
    /// shadow belongs to the card shape, so empty and loaded pages have the same edge.
    static let pageRim = Color.black.opacity(0.12)
    static let pageShadow = Color.black.opacity(0.24)
    static let pageShadowRadius: CGFloat = 3
    /// The address pill, favourites tiles, sidebar rows, buttons. Fitted at 12 (a 24px arc
    /// at 2x); 10 undershot every sample.
    package static let pillRadius: CGFloat = 12
    /// The sidebar's three heights, one family: a row, the address pill above it, and a
    /// favourites tile — Arc's, measured off the reference at 2x (36 on a 41 pitch, 36, 46).
    /// Mac style sits between the two, on a roomier pitch than Streamlined's, the way
    /// Safari's sidebar spaces its tabs.
    package static var rowHeight: CGFloat { mac ? 34 : streamlined ? 30 : 36 }
    /// Between rows, so a selected fill never touches its neighbour's. `rowHeight + rowGap`
    /// is the 41pt pitch the whole sidebar is laid out on (Vesta 474 → NoNote 556 → … every
    /// row 82px apart in ref 1).
    package static var rowGap: CGFloat { mac ? 4 : streamlined ? 2 : 5 }
    package static let pillHeight: CGFloat = 36
    package static let tileHeight: CGFloat = 46
    /// The go-home badge in a favourite tile's top-right corner: disc, glyph, and inset.
    static let goHomeBadge: CGFloat = 16
    static let goHomeBadgeGlyph: CGFloat = 8
    static let goHomeBadgeInset: CGFloat = 3
    static let goHomeBadgeDelay: Duration = .milliseconds(600)
    /// The sidebar's side padding, and the gap between a pill's edge and the card.
    package static let inset: CGFloat = 8
    /// Clearance around the page card on its top, trailing and bottom edges. Arc's, measured
    /// at 2x beside it: 20px from page to window edge.
    package static let cardGap: CGFloat = 10
    /// Inside a row: from its fill to the favicon, and from the favicon to the title.
    /// Mac style gives the favicon more room from the row's edge, as Safari's sidebar does.
    package static var rowInset: CGFloat { mac ? 14 : 10 }
    package static var rowSpacing: CGFloat { mac ? 10 : streamlined ? 9 : 11 }
    /// A wandered pin's Return tile draws around the ordinary favicon slot.
    static var returnTileSize: CGFloat { rowHeight }
    static let returnMarkerGap: CGFloat = 3
    static let returnMarkerWidth: CGFloat = 4
    /// From a row's fill to its trailing edge: the close ×'s target on a tab row, and simply
    /// where the title's box stops on the rows that have no glyph at all — New Tab, and the
    /// Space preview's rows in `SpacesUI`. Left where it was when the × grew a target
    /// (`rowTarget`), which is a square around a much smaller glyph: the × now reads a few
    /// points further in than it did, and buying that back by trimming the inset would move
    /// the trailing edge of every row in the app, including the ones with nothing in it.
    package static let rowTrailingInset: CGFloat = 12
    /// Tab controls sit near the pill edge while keeping their full press target.
    package static let tabRowTrailingInset: CGFloat = 6
    /// A row's trailing glyphs — the speaker and the close × — are pressable squares, not
    /// bare glyphs. `rowGlyph` draws an × 15×13 in a 36pt row: a third of the row's height
    /// to aim at, and a near miss is not nothing, because the row answers a click of its
    /// own by *showing* the tab. Missing the × switches to the tab you were closing, which
    /// is why "the × doesn't really work" is what it feels like. A control's worth of square
    /// is the target; the glyph is only what you can see of it.
    static let rowTarget: CGFloat = control
    /// From the address pill's fill to its host text.
    package static let pillInset: CGFloat = 14
    /// Between the pill's glyphs and the host between them. An action badge is sized against
    /// it: a badge wider than its icon plus this gap would touch the glyph beside it.
    static let pillGlyphGap: CGFloat = 8
    /// How far the pill's trailing glyphs sit out past `pillInset`: Arc keeps the Site
    /// Controls box 10.5pt from the pill's edge, not the host's 14pt plus the control's slack.
    static let pillGlyphOutset: CGFloat = 7.5
    /// The Tidy | Clear divider row, with half of `sectionGap` on either side.
    static let tidyRow: CGFloat = 13
    /// How far the divider moves what follows it in the sidebar's row stack: the row, its
    /// padding (`sectionGap / 2 - rowGap` either side; see `SidebarTidySurface`) and one gap.
    static var tidyPitch: CGFloat { tidyRow + 2 * (sectionGap / 2 - rowGap) + rowGap }
    /// How many Today tabs a Space has to hold before Tidy and Clear are offered at all.
    /// Below it there is no pile: five tabs fit in the strip and the one you want is the one
    /// you can already see, so two housekeeping actions over them are noise on every new
    /// Space, every window, every morning. Arc's number, and the same six `TidyTabs`
    /// defaults its own threshold to.
    ///
    /// A count, not a size, but it lives here because it is a rule about what the sidebar
    /// *shows* — the row's height above is meaningless without it.
    package static let tidyThreshold = 6
    /// The spinner that stands in for the word "Tidy" while the model is grouping. AppKit's
    /// smallest indeterminate spinner is 16pt across and this row is 13pt tall, so it is
    /// scaled to sit inside the line rather than pushing the list down by three points.
    static let tidySpinnerScale: CGFloat = 0.7
    package static var sectionGap: CGFloat { streamlined ? 12 : 18 }

    // The command bar. The one surface allowed rows taller than `rowHeight`: it is a
    // centred sheet the user is typing into, not a dense list they are scanning. The
    // numbers are Arc's, measured off the reference screenshots at 2x.
    package static let barWidth: CGFloat = 760
    /// The address editor opens over the sidebar and extends a little into the page.
    static let sidebarSearchWidth: CGFloat = 350
    package static let barRadius: CGFloat = 12
    /// Rows are `barRowHeight` tall on a `barRowHeight + barRowGap` pitch, so a selection
    /// fill has a sliver of ground on every side instead of touching its neighbours.
    static var barRowHeight: CGFloat { streamlined ? 38 : 46 }
    package static var barRowGap: CGFloat { streamlined ? 2 : 4 }
    /// How many rows the bar draws before the rest are a scroll away.
    package static let barVisibleRows = 8
    /// Search Settings can show more or fewer rows; never fewer than the bar at rest needs.
    package static let barVisibleRowsKey = "searchBarVisibleRows"
    package static let barVisibleRowsRange = (barEmptyTabs + 1)...12
    package static func clampedVisibleRows(_ n: Int) -> Int {
        min(max(n, barVisibleRowsRange.lowerBound), barVisibleRowsRange.upperBound)
    }
    /// Where the search bar's top edge sits, as a fraction of the window's height. A
    /// quarter down is where a full list of `barVisibleRows` used to centre itself.
    package static let barTopKey = "searchBarTop"
    /// Off makes the bar change at once: rows, height and scope chips stop easing.
    package static let barAnimationsKey = "searchBarAnimations"
    package static let barTop = 0.25
    package static let barTopRange = 0.05...0.5
    static func clampedBarTop(_ f: Double) -> CGFloat {
        CGFloat(min(max(f, barTopRange.lowerBound), barTopRange.upperBound))
    }
    /// How many of this window's tabs the bar lists with nothing typed. Arc's ⌘T opens on a
    /// short most-recently-used list rather than the whole strip: the tab you want is nearly
    /// always the one you were just on, and anything further back is one typed letter away.
    ///
    /// A count, not a size, but it is a rule about what the bar *shows* — and it has to be
    /// read against the row count above, which is the only reason either number is a number.
    package static let barEmptyTabs = 5
    /// The text field's row, which is deliberately taller than any result row.
    package static var barFieldHeight: CGFloat { streamlined ? 52 : 62 }
    /// From the bar's edge to a row's fill, and to the ends of the field's divider.
    package static let barInset: CGFloat = 9
    /// From a row fill's edge to its icon. `barInset + barRowInset + rowIcon / 2` is the
    /// icon column's centre line (30), which the field's own icon sits on too.
    package static let barRowInset: CGFloat = 13
    /// From a bar row's icon to its title.
    package static let barRowSpacing: CGFloat = 13
    /// Favicon / symbol slot at the leading edge of a row. Sidebar artwork is inset
    /// within this slot; command bar icons keep their own sizing.
    package static let rowIcon: CGFloat = 16
    /// The "→" square on a row that has a trailing label: what Return will press.
    package static let chip: CGFloat = 24
    package static let chipRadius: CGFloat = 6
    /// The magnifying glass beside it, and the symbols standing in for favicons on rows —
    /// Arc's are small (24px at 2x) and regular weight.
    package static let fieldIcon = Font.system(size: 13)

    // Find bar. A strip over the page card rather than a sheet: small type, a field wide
    // enough for a phrase, and a fixed slot for "128 of 250" so stepping through the
    // matches never shuffles the buttons beside it a pixel at a time.
    package static let findFieldWidth: CGFloat = 180
    package static let findCountWidth: CGFloat = 64

    // Split view. Arc's panes are separate sheets inside the one card with a hairline down
    // the gap between them, and the gap is what there is to aim the divider drag at: a 1pt
    // target between two web views is not a target.
    package static let splitDivider: CGFloat = 1
    package static let splitGap: CGFloat = 9
    /// A pane's own corner: the page card's. Panes sit flush against the card's edge, and a
    /// tighter corner pulled away from the card's rim there, so the rim read thinner in
    /// every outer corner.
    static let paneRadius: CGFloat = pageRadius
    /// The frame round the pane the keyboard is in, and the band a drop will land in. The
    /// accent rather than `ink`: it is the one thing on the page that is the app talking.
    static let paneFrame = Color.accentColor.opacity(0.5)
    static let paneFrameWidth: CGFloat = 2
    /// How much of the card's edge takes a dragged tab as a new pane.
    static let splitDropBand: CGFloat = 0.25

    // Settings. Arc's rows are 43 (86px), its link rows 34, its list rows 32 on a 40 pitch.
    package static let settingsRow: CGFloat = 43
    /// Settings fields and search share a comfortable height, independently of compact browser chrome.
    package static let settingsControl: CGFloat = 32
    package static let settingsSearch: CGFloat = 36
    package static let settingsPicker: CGFloat = 200
    /// From a card's edge to its row content, and where its dividers start and stop.
    package static let cardInset: CGFloat = inset + 6
    /// A row that is only a title and an arrow ("Your Data and Settings").
    package static let linkRow: CGFloat = 34
    /// A row of the Profiles list: its fill, and the vertical margin that makes the pitch.
    package static let listRow: CGFloat = 32
    package static let listRowGap: CGFloat = 4
    /// The coloured glyph square on a link row.
    package static let iconTile: CGFloat = 24
    package static let iconTileRadius: CGFloat = 6
    /// Side margin of a settings pane.
    package static let paneMargin: CGFloat = inset * 4
    /// The saved-account list under a login form's username field, for when the field is
    /// narrower than the usernames it holds.
    static let chooserWidth: CGFloat = 280
    static let passwordChooserHeader: CGFloat = 52
    static let passwordChooserRow: CGFloat = 56
    static let passwordChooserFooter: CGFloat = 40
    static let passwordChooserInset: CGFloat = 4
    /// The save-password card at the top of the page. Fixed, so a long host does not make
    /// the card breathe in and out between one site and the next.
    static let offerWidth: CGFloat = 340

    /// The sidebar's two fixed strips: traffic lights and navigation above, library and
    /// spaces below. Arc's top strip is 45 tall with the lights and glyphs centred at 22.5;
    /// its footer glyphs sit 24 above the window's bottom edge.
    static var topRow: CGFloat { mac ? 36 : 28 }
    /// Above the top row, so its centre line is `lightsCentre` below the window's edge — the
    /// line the traffic lights are brought down to in `VaneWindow`. The lights move to the
    /// row, not the row to the lights.
    static let topInset: CGFloat = 9
    /// The traffic lights' centre line, and so the top row's.
    static var lightsCentre: CGFloat { topInset + topRow / 2 }
    /// A light's disc: AppKit's own, which fills its 14pt button edge to edge. Ours is laid
    /// exactly over it — a point smaller and the grey underneath shows as a halo.
    package static let lightDisc: CGFloat = 14
    /// The ring around a resting light: the window's one-point line, in the light's colour.
    static let lightRing: CGFloat = 1
    /// Little Arc: a small floating window with one page and one row of chrome. Arc's is
    /// roughly 1000×700 and it is a size, not a proportion — the point is that it is
    /// obviously not your browser window.
    static let littleWidth: CGFloat = 1000
    static let littleHeight: CGFloat = 700
    /// The biggest window a page can ask `window.open` for and still be read as a popup
    /// rather than as another page — a sign-in sheet, a share dialog, a payment frame. Every
    /// OAuth popup on the web is well inside this: Google's is 451×600, Microsoft's 483×600,
    /// Apple's 600×600, Stripe's 450×700. Anything larger is a page, and pages are tabs.
    /// See Popups.swift.
    ///
    /// Preserve the established dialog-versus-page threshold. Website dialog windows
    /// honor their requested dimensions, clamped to the visible screen.
    package static let popupWidth: CGFloat = 800
    package static let popupHeight: CGFloat = littleHeight
    /// Above Little Arc's bar. Its row is the address pill's own height rather than the
    /// sidebar's `topRow`, so the padding that puts that row's centre on the traffic
    /// lights' line is a different number — the same line, arrived at from a taller row.
    package static var littleTopInset: CGFloat { lightsCentre - pillHeight / 2 }
    /// Mac style's is a full-width glass dock, a little taller than Arc's strip.
    package static var footer: CGFloat { mac ? 34 : 28 }
    /// Matching end controls keep the Space strip centered in the sidebar.
    package static let footerControl: CGFloat = 32
    /// Under the footer.
    static let footerInset: CGFloat = 10
    /// A favourite tile's icon slot: the same 16pt as a row's.
    package static let tileIcon: CGFloat = 16
    /// The line a drop will land on: before or after a tile, above or below a row.
    static let dropLine: CGFloat = 2
    static let dropRing: CGFloat = 8
    /// The half of a row a dropped tab will take when the two go side by side. The same
    /// accent as `paneFrame` and well down from it: this one is painted behind a row's title,
    /// which still has to be readable through it, and the ring round the row is what says
    /// "split" — this only says which half.
    static let dropHalf = Color.accentColor.opacity(0.22)
    /// How far a folder's contents step in from the rows around them. Enough to read as
    /// nesting at a glance, and small enough that three levels still leave a title room in
    /// a 250pt sidebar — which is the same reason `Pins.maxDepth` stops where it does.
    static var folderIndent: CGFloat { streamlined ? 10 : 14 }

    /// Arc's 340pt square pad, with a 24pt preset row below it.
    package static let themeWidth: CGFloat = 356
    package static let themeCanvas: CGFloat = 340
    package static let themeGrid: CGFloat = 4.25
    package static let themeGridDot: CGFloat = 0.5
    package static let swatch: CGFloat = 24
    package static let swatchPage = 9
    /// The grain dial: the knob, the dotted ring round it, and how many dots the ring has.
    package static let themeDial: CGFloat = 46
    package static let themeDialRing: CGFloat = 74
    package static let themeDialDots = 32
    /// Its pointer: a pill out on the dotted ring, at the angle the knob is turned to.
    package static let themeMarker = CGSize(width: 14, height: 7)
    /// The slider's thumb and the dial's pointer. `ink`, not white: Arc's popover is
    /// always dark, and a white pill on a Space pinned to light is a thumb nobody can see.
    package static let themeThumbInk = ink(0.9)
    /// A popover's own ground. NSPopover hands its content a translucent material, so a panel
    /// that draws nothing of its own has the window's wash streaking through it. Opaque and
    /// appearance-following, which no `ink` alpha over nothing can be.
    package static let panelFill = Color(nsColor: .windowBackgroundColor)

    /// The card that asks whether a link may leave for another app: “Open “Zoom”?”.
    /// Wide enough for Cancel, Always Allow and Allow on one line beside a `paneMargin`
    /// on each side, which is what stops the three buttons stacking.
    package static let appPrompt: CGFloat = 400
    /// The handler’s icon on it, at the size macOS draws an app icon in a dialog of its own.
    package static let appIcon: CGFloat = 48

    /// The Site Control Center popover: Arc's width. It grows taller when Permissions opens,
    /// never wider — it hangs off the address pill, not off the window.
    package static let siteWidth: CGFloat = 240
    /// One tile in its action and extension grids, four to a row like Arc's.
    package static let siteTile: CGFloat = 36
    /// The disc a Settings entry wears, Arc's size.
    package static let siteDisc: CGFloat = 32
    package static let siteTileGap: CGFloat = 6
    /// The mark on the pill's site glyph when the site holds a permission, and how far
    /// outside the glyph's box it sits: a badge on the lock, not a second glyph beside it.
    static let badge: CGFloat = 5
    static let badgeOffset: CGFloat = 3
    /// An extension action's badge — a count drawn *on* its icon rather than a glyph beside
    /// it, so a pinned extension costs the pill one glyph's width and not two. Never taller
    /// than `rowIcon` and never wider than the gap to the next glyph, so "99+" cannot reach
    /// its neighbour; the type shrinks inside that width instead of the capsule growing.
    static let badgeHeight: CGFloat = 11
    static let badgeInset: CGFloat = 3
    static let badgeWidth: CGFloat = 20
    static let badgeShrink: Double = 0.6
    /// A live folder's source mark, in the corner of the folder's own glyph: the GitHub mark
    /// on a folder, so a folded folder still says where its contents come from. Smaller than
    /// the glyph it sits on, and pushed out by less than its own width, so it reads as a
    /// badge *on* the folder rather than as a second glyph beside it.
    static let sourceBadge: CGFloat = 9
    static let sourceBadgeOffset: CGFloat = 3
    /// Arc's "Live Folder Created" card, hanging off the folder that was just made: wide
    /// enough for its two lines of explanation, and gone again after this long.
    static let calloutWidth: CGFloat = 250
    static let calloutDuration: Double = 6
    /// What a button that is drawn but cannot be pressed fades to: an extension action its
    /// own extension has disabled for this page, or a pinned glyph on a pill with no tab.
    package static let dimmed: Double = 0.4
    /// Between a title and the caption under it — a site row and the popover's header.
    package static let captionGap: CGFloat = 2
    /// A site row's vertical padding. Derived so a row with one line of title is exactly
    /// `rowHeight` tall with a `control` in it, and a row with a caption grows from there.
    package static var rowPadding: CGFloat { (rowHeight - control) / 2 }
    /// The zoom stepper: a square −/+ a step inside `control` so it is never taller than
    /// the popup buttons beside it, the gap around the label, and the label's own width,
    /// fixed at "100%" so stepping does not shift the buttons under the pointer.
    package static let step: CGFloat = control - 4
    package static let stepGap: CGFloat = 2
    package static let stepLabel: CGFloat = 38

    /// Text uses the same system face and metrics in SwiftUI and AppKit. Keep SF Symbols
    /// separate: their optical size and weight belong to the icon, not to its label.
    package enum Typography {
        package struct Style {
            package let size: CGFloat
            let weight: NSFont.Weight

            package var native: NSFont { .systemFont(ofSize: size, weight: weight) }
            package var font: Font { Font(native) }
        }

        static let body = Style(size: 13, weight: .regular)
        static let sidebar = Style(size: 14, weight: .regular)
        static let sidebarHeading = Style(size: 14, weight: .semibold)
        static let caption = Style(size: 11, weight: .regular)
        package static let secondary = Style(size: 12, weight: .regular)
        static let heading = Style(size: 13, weight: .semibold)
        static let result = Style(size: 13, weight: .medium)
        /// The sidebar URL editor keeps the sidebar's scale inside its compact field row.
        static let addressInput = Style(size: 14, weight: .medium)
        package static let input = Style(size: 18, weight: .medium)
        package static let featureHeading = Style(size: 16, weight: .semibold)
        static let compactCaption = Style(size: 10, weight: .semibold)
        static let dialog = Style(size: 20, weight: .semibold)
        package static let shortcut = Style(size: 12, weight: .semibold)
        static let badge = Style(size: 8, weight: .semibold)
        static let tileLabel = Style(size: 10, weight: .medium)
    }

    package static let text = Typography.body.font
    /// A sidebar row's title and New Tab: Arc sets these a point larger than
    /// body ("Vesta macOS Terminal" is 288px wide at 2x — 14 regular to the pixel).
    private static let defaultRowTitle = Typography.sidebar.font
    package static var rowTitle: Font { streamlined ? text : defaultRowTitle }
    /// Space headers are compact; folder names keep the row size. Both are semibold.
    package static let spaceTitle = Typography.heading.font
    private static let defaultFolderTitle = Typography.sidebarHeading.font
    package static var folderTitle: Font { streamlined ? spaceTitle : defaultFolderTitle }
    package static let caption = Typography.caption.font
    /// Tidy | Clear: a point under caption, heavy, so the pair stays narrow.
    static let sectionCaption = Typography.compactCaption.font
    /// A settings footnote. Arc's are 12, a step under the rows they explain.
    package static let footnote = Typography.secondary.font
    package static let heading = Typography.heading.font
    package static let dialogTitle = Typography.dialog.font
    package static let shortcut = Typography.shortcut.font
    /// Secondary type: the find field, a download's name, the current space's dot.
    package static let small = Typography.secondary.font
    /// The sidebar's symbol buttons: the top row and the footer (16 medium: sidebar.left
    /// 37×29px, arrow.left 30×24, plus 28×28).
    package static let icon = Font.system(size: 16, weight: .medium)
    /// The top row's glyphs: Mac style draws them lighter, as Safari's toolbar does.
    static var headerIcon: Font { mac ? Font.system(size: 15, weight: .regular) : icon }
    /// The address pill's two glyphs, a step smaller than the top row's (link 29×29px).
    static let pillGlyph = Font.system(size: 14, weight: .medium)
    /// A split's row: one row-height container with a pill per pane in it. The inset is what
    /// makes the pills read as things *in* a row rather than rows of their own, and the
    /// nested radius follows from it — a corner inside a corner is the outer one less the
    /// gap between them, or the two curves fight.
    static let paneInset: CGFloat = 4
    static let paneGap: CGFloat = 6
    static var panePillRadius: CGFloat { rowRadius - paneInset }
    /// A sidebar row's highlight: Mac style's capsule, Arc's rounded rectangle.
    static var rowRadius: CGFloat { mac ? rowHeight / 2 : pillRadius }

    /// The space's icon at the head of the list (cloud 32×22px).
    package static let spaceIcon = Font.system(size: 14)
    /// A symbol standing in a `rowIcon` box where a favicon would be: bar rows, pickers.
    package static let symbol = Font.system(size: 13)
    /// The digits in an extension action's badge. Small enough that "99+" still leaves the
    /// icon under it recognisable.
    static let badgeText = Typography.badge.font
    /// A glyph inside a small tile: a link row's coloured square.
    package static let glyph = Font.system(size: 12, weight: .semibold)
    /// The "→" in a chip.
    static let chipGlyph = Font.system(size: 13, weight: .medium)
    /// The glyphs a row grows on hover — the close "×", the speaker (xmark 20×20px = 13).
    static let rowGlyph = Font.system(size: 13)
    /// Command bar rows: a step heavier than body, the way Arc sets them, so a title reads
    /// at a glance against the grey trailing label.
    static let rowText = Typography.result.font

    /// White in dark, black in light, at one strength. Keyed off the *window's* appearance
    /// rather than SwiftUI's colour scheme, so a space pinned to dark gets white ink even
    /// when the system is light. `Color.primary.opacity(x)` was not this: primary is itself
    /// 85 % white, so every fill came out 15 % weaker than its number said.
    package static func ink(_ alpha: Double) -> Color { Color(nsColor: nsInk(alpha)) }

    /// The same ink as AppKit's own colour. The traffic lights are drawn with `NSBezierPath`
    /// in a view of AppKit's titlebar, where there is no SwiftUI to hand a `Color` to.
    static func nsInk(_ alpha: Double) -> NSColor {
        NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(white: dark ? 1 : 0, alpha: alpha)
        }
    }

    /// Arc's four strengths of type on the sidebar: a tab title (#D4D5D4 on its ground),
    /// the glyphs and the host, the space name and New Tab, and Tidy | Clear.
    package static let inkPrimary = ink(0.80)
    package static let inkSecondary = ink(0.60)
    package static let inkTertiary = ink(0.45)
    package static let inkQuiet = ink(0.30)
    /// Marks drawn straight on the sidebar's ground: the drop line and the split grip. Arc's
    /// white in dark, and the title ink in light, where white on a pale ground is invisible.
    static let marker = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .white : NSColor(white: 0, alpha: 0.8)
    })
    /// A disabled glyph (Arc's forward arrow with nowhere to go: 115 on 66).
    package static let inkDisabled = ink(0.26)

    /// One surface at graded strengths, so the pill, a tile, a hovered row and a selected row
    /// read as the same material rather than four different greys. Arc: rest and hover are
    /// one step (84 on 66), the selection two (102 on 66), and a hovered pill or tile takes
    /// the selection's step because it is a button, not a row among rows.
    static let hoveredAlpha = 0.10
    package static let hovered = ink(hoveredAlpha)
    static let pillFill = ink(hoveredAlpha)
    static let selectedAlpha = 0.19
    package static let selected = ink(selectedAlpha)
    /// A selection that belongs to the user's accent rather than to the surface: the
    /// Profiles list, where the selected row is the one whose controls are shown. Arc's is
    /// a whisper of blue (29,34,46 on 27).
    static let accentSelected = Color.accentColor.opacity(0.10)
    /// Multi-select: every ticked row wears `selected`, so the one actually being shown
    /// needs something the others do not have. A hairline in the accent rather than a
    /// brighter fill — a third step of grey between `selected` and white would read as a
    /// different material, while the accent is already the window's word for "this one".
    static let selectedEdge = Color.accentColor.opacity(0.55)

    /// Something is wrong with the page rather than with the chrome: a connection that is
    /// not secure. The one colour in the window that is not `ink` or the user's accent,
    /// because a warning set in the same grey as everything else is not a warning.
    package static let warning = Color.orange

    /// The one-pixel lines: dividers, field borders.
    package static let hairline = ink(0.08)
    /// Settings cards: barely lifted from the window (30 on 27), with a stroke that does the
    /// separating (52 on 27).
    static let cardFillAlpha = 0.015
    package static let cardFill = ink(cardFillAlpha)
    package static let cardStroke = ink(0.11)
    /// The page area with no page in it. Arc still draws the sheet a page will land on —
    /// the same corner and the same gap as a live card — so a window with nothing open
    /// shows you where the next thing goes instead of a flat wall of sidebar colour. A tone
    /// over the ground rather than a panel: lifted further than a settings card so it reads
    /// on the space's own wash, quieter than a hovered row so it is never mistaken for one.
    static let emptyPaneFillAlpha = 0.05
    static let emptyPaneFill = ink(emptyPaneFillAlpha)
    /// The loading pill, as Arc draws it: 48×4 in the 10pt margin above the card, 3pt from
    /// the window's top so it sits in the middle of that margin. A long load stretches it
    /// to `loadingWide`.
    static let loadingPill = CGSize(width: 48, height: 4)
    static let loadingWide: CGFloat = 128
    /// The plus that fills at the sidebar's edge during a pull past the last Space.
    static let pullPlus: CGFloat = 32
    static let loadingInset: CGFloat = 3
    /// The pill and the sweep, and the wide phase's unlit track — Arc's strengths over its
    /// chrome on a dark Space. The sweep is drawn over the track, as Arc's is.
    static let loadingFill = ink(0.74)
    static let loadingTrack = ink(0.23)

    /// What the page area is before a page has painted anything of its own. A WKWebView
    /// shows white until its first paint, so on a dark Space every switch and every load
    /// flashed headlights.
    ///
    /// Not the Space's ground. `ground` is the Space's own colour — hue kept, tinted by its
    /// slider — laid over the blurred desktop at `groundOpacity` with the grain on top, so
    /// it is translucent, coloured and textured. This one is a flat opaque grey: neutral,
    /// no tint, no grain, nothing behind it. It borrows only `ground`'s two brightnesses,
    /// 14 % in dark and 96 % in light, so the two read as the same room. A page is opaque
    /// the moment it paints, so anything translucent under it would be a frame of one thing
    /// and then another; and the colour goes onto the web view itself, which has no Space to
    /// ask. Ceiling: a heavily tinted Space shows a hair of neutral for that one frame.
    package static let pageGround = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return NSColor(white: dark ? 0.14 : 0.96, alpha: 1)
    }

    /// A settings button or popup's fill (45 on 30), 24 tall.
    package static let controlFill = ink(0.08)
    package static let control: CGFloat = 24
    /// The top row's buttons: Mac style seats them on 32pt glass, as roomy as Safari's.
    static var headerControl: CGFloat { mac ? macHeaderControl : control }
    static let macHeaderControl: CGFloat = 32
    /// Inside Mac style's glass capsules: from the capsule's end to its first target, and
    /// between targets, so a hover circle never meets the capsule's edge.
    static let macCapsuleInset: CGFloat = 3
    static let macCapsuleGap: CGFloat = 2
    /// A footer dot for a space that is not the current one (101 on 66, 16px).
    static let dotFill = ink(0.20)

    /// The traffic lights have three faces, and these are the two Vane draws itself.
    ///
    /// At rest in the key window: a disc barely lifted off the chrome behind it — a hair
    /// above a settings card, under a hovered row — with a ring of its own colour at
    /// `lightRingOpacity`, enough to tell × from − from ⤢ and no more. Ink, so the disc
    /// takes the space's own wash the way every other surface in the window does.
    static let lightRestAlpha = 0.09
    static let lightRest = nsInk(lightRestAlpha)
    static let lightRingOpacity = 0.25
    /// In a window that has not got the keyboard: the system's own plain grey, and no
    /// colour at rest. The pointer reaching them still brings AppKit's full lights in, as in
    /// every other background Mac window.
    static let lightInactiveAlpha = 0.16
    static let lightInactive = nsInk(lightInactiveAlpha)
    static let lightInactiveRingOpacity = 0.0
    /// The third face is AppKit's own buttons at full strength — the red, yellow and green
    /// with their glyphs, every other Mac app's — which the two above are faded out to
    /// reveal the moment the pointer reaches any of the three.
    package static let lightHoverAlpha = 1.0
    /// Close, minimise, zoom — in AppKit's own button order, so the ring on each disc is
    /// the colour that light comes up in. macOS's own three.
    static let lightColours = [
        NSColor(srgbRed: 1.00, green: 0.37, blue: 0.34, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.74, blue: 0.18, alpha: 1),
        NSColor(srgbRed: 0.16, green: 0.78, blue: 0.25, alpha: 1),
    ]

    /// Arc's four pages, converted from its colour catalog into Display P3. Hex keys are
    /// compatibility fallbacks only; the editor and saved palette keep the unclipped values.
    package static let themeSwatches = [
        "#F2EAE4", "#F29BBB", "#A6729D", "#F25E6B", "#FF8558", "#F8D558", "#34E895", "#6CBAD9", "#666789", "#FEFBFA", "#FFE9F3", "#F1D1EC", "#FFCBD1", "#FFE0D3", "#FFF9E5", "#DEFDEB", "#DCF3FC", "#C5C6E5", "#4E3A5A", "#693558", "#8F4042", "#B16D40", "#D7B35D", "#CDCCA4", "#7AA982", "#226149", "#26456B", "#FFFFFF", "#E6E6E6", "#CCCCCC", "#B2B2B2", "#808080", "#666666", "#333333", "#1A1A1A", "#000000"
    ]
    package static let themePresetColors: [String: ThemeColor] = [
        "#F2EAE4": ThemeColor(red: 0.9444217085838318, green: 0.9190871715545654, blue: 0.8967581987380981),
        "#F29BBB": ThemeColor(red: 0.9014095664024353, green: 0.6234707236289978, blue: 0.7293687462806702),
        "#A6729D": ThemeColor(red: 0.6209162473678589, green: 0.45569396018981934, blue: 0.6063727736473083),
        "#F25E6B": ThemeColor(red: 0.8808955550193787, green: 0.4071536660194397, blue: 0.4333076477050781),
        "#FF8558": ThemeColor(red: 0.9377320408821106, green: 0.5472549796104431, blue: 0.3847135007381439),
        "#F8D558": ThemeColor(red: 0.949999988079071, green: 0.8399999737739563, blue: 0.42800000309944153),
        "#34E895": ThemeColor(red: 0.45100000500679016, green: 0.8970000147819519, blue: 0.6119999885559082),
        "#6CBAD9": ThemeColor(red: 0.4959999918937683, green: 0.7210000157356262, blue: 0.8379999995231628),
        "#666789": ThemeColor(red: 0.4009999930858612, green: 0.40400001406669617, blue: 0.5270000100135803),
        "#FEFBFA": ThemeColor(red: 0.9940000176429749, green: 0.984000027179718, blue: 0.9810000061988831),
        "#FFE9F3": ThemeColor(red: 0.9850000143051147, green: 0.9169999957084656, blue: 0.9509999752044678),
        "#F1D1EC": ThemeColor(red: 0.9240000247955322, green: 0.824999988079071, blue: 0.9179999828338623),
        "#FFCBD1": ThemeColor(red: 0.9679999947547913, green: 0.8040000200271606, blue: 0.8220000267028809),
        "#FFE0D3": ThemeColor(red: 0.9800000190734863, green: 0.8820000290870667, blue: 0.8339999914169312),
        "#FFF9E5": ThemeColor(red: 0.9959999918937683, green: 0.9769999980926514, blue: 0.906000018119812),
        "#DEFDEB": ThemeColor(red: 0.8939999938011169, green: 0.9879999756813049, blue: 0.9259999990463257),
        "#DCF3FC": ThemeColor(red: 0.8799999952316284, green: 0.949999988079071, blue: 0.984000027179718),
        "#C5C6E5": ThemeColor(red: 0.7739999890327454, green: 0.7760000228881836, blue: 0.8880000114440918),
        "#4E3A5A": ThemeColor(red: 0.2939999997615814, green: 0.23100000619888306, blue: 0.3449999988079071),
        "#693558": ThemeColor(red: 0.3840000033378601, green: 0.2199999988079071, blue: 0.3370000123977661),
        "#8F4042": ThemeColor(red: 0.5220000147819519, green: 0.2669999897480011, blue: 0.2669999897480011),
        "#B16D40": ThemeColor(red: 0.6549999713897705, green: 0.4390000104904175, blue: 0.28200000524520874),
        "#D7B35D": ThemeColor(red: 0.8199999928474426, green: 0.7059999704360962, blue: 0.41600000858306885),
        "#CDCCA4": ThemeColor(red: 0.8040000200271606, green: 0.800000011920929, blue: 0.6589999794960022),
        "#7AA982": ThemeColor(red: 0.5180000066757202, green: 0.6589999794960022, blue: 0.5220000147819519),
        "#226149": ThemeColor(red: 0.20399999618530273, green: 0.37599998712539673, blue: 0.2939999997615814),
        "#26456B": ThemeColor(red: 0.17599999904632568, green: 0.2669999897480011, blue: 0.40799999237060547),
        "#FFFFFF": ThemeColor(red: 1.0, green: 1.0, blue: 1.0),
        "#E6E6E6": ThemeColor(red: 0.8999999761581421, green: 0.8999999761581421, blue: 0.8999999761581421),
        "#CCCCCC": ThemeColor(red: 0.800000011920929, green: 0.800000011920929, blue: 0.800000011920929),
        "#B2B2B2": ThemeColor(red: 0.699999988079071, green: 0.699999988079071, blue: 0.699999988079071),
        "#808080": ThemeColor(red: 0.5, green: 0.5, blue: 0.5),
        "#666666": ThemeColor(red: 0.4000000059604645, green: 0.4000000059604645, blue: 0.4000000059604645),
        "#333333": ThemeColor(red: 0.20000000298023224, green: 0.20000000298023224, blue: 0.20000000298023224),
        "#1A1A1A": ThemeColor(red: 0.10000000149011612, green: 0.10000000149011612, blue: 0.10000000149011612),
        "#000000": ThemeColor(red: 0.0, green: 0.0, blue: 0.0),
    ]

    /// The strength a space's colour has before anyone touches the slider.
    package static let defaultTint = 0.8

    // MARK: The ground

    /// The usual glass wash, with a smooth stronger range at the slider's upper end.
    /// A fixed 62% ceiling visibly muted colours compared with Arc at maximum intensity.
    /// Glass follows this until the user sets a transparency of their own.
    static func groundOpacity(dark: Bool, strength: Double = defaultTint) -> Double {
        let base = dark ? 0.62 : 0.78
        return base + (0.9 - base) * ThemeIntensity.boost(strength)
    }

    /// A tile of static noise, laid over the ground at `grain` × `grainMax`. Arc's themes
    /// have a faint film grain over the wash; this is that, and nothing else.
    ///
    /// ponytail: one 256pt tile of white pixels at a fixed pseudo-random alpha, generated
    /// once and tiled by the image view. Deliberately *static* — a per-frame shader would be
    /// a real graphics project, and grain that crawls is a distraction rather than a texture.
    /// 256 and not 64: a 64pt tile repeated across a window reads as a pattern — the eye
    /// finds the same clump every 64pt — and at 256pt it does not.
    @MainActor static let grain: NSImage = {
        let n = 256
        // The context owns its own buffer: a Swift array's pointer is only valid inside
        // `withUnsafeMutableBytes`, and `makeImage()` reads it after that closure returns.
        guard let ctx = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = ctx.data?.bindMemory(to: UInt8.self, capacity: ctx.bytesPerRow * n)
        else { return NSImage() }
        // A fixed seed, so the tile is the same every launch and never flickers between two
        // windows drawing it at once.
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        for y in 0..<n {
            for x in 0..<n {
                // splitmix64, not a bare LCG: an LCG's neighbouring outputs are correlated
                // enough that the noise showed faint diagonal streaks.
                seed &+= 0x9E37_79B9_7F4A_7C15
                var z = seed
                z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
                z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
                z ^= z >> 31
                let v = UInt8(truncatingIfNeeded: z >> 56)
                // Premultiplied white: the alpha is the noise, so the tile lightens the
                // ground where it is bright and leaves it alone where it is not.
                for c in 0..<4 { pixels[y * ctx.bytesPerRow + x * 4 + c] = v }
            }
        }
        guard let image = ctx.makeImage() else { return NSImage() }
        return NSImage(cgImage: image, size: CGSize(width: n, height: n))
    }()

    /// How much of the noise a `grain` of 1 actually shows. Past this it stops reading as a
    /// texture on the wash and starts reading as a broken screen.
    static let grainMax: Double = 0.05

    /// `#RRGGBB` → hue (0…1), saturation, brightness. Nil for anything else.
    package nonisolated static func hsb(hex: String) -> (h: Double, s: Double, b: Double)? {
        var v: UInt64 = 0
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, Scanner(string: digits).scanHexInt64(&v) else { return nil }
        let r = Double((v >> 16) & 0xFF) / 255, g = Double((v >> 8) & 0xFF) / 255, b = Double(v & 0xFF) / 255
        let hi = max(r, g, b), lo = min(r, g, b), d = hi - lo
        guard hi > 0, d > 0 else { return (0, 0, hi) }
        var h: Double
        if hi == r { h = (g - b) / d } else if hi == g { h = 2 + (b - r) / d } else { h = 4 + (r - g) / d }
        h /= 6
        if h < 0 { h += 1 }
        return (h, d / hi, hi)
    }

    package nonisolated static func rgb(h: Double, s: Double, b: Double) -> (r: Double, g: Double, b: Double) {
        let i = Int(h * 6) % 6, f = h * 6 - Double(Int(h * 6))
        let p = b * (1 - s), q = b * (1 - s * f), t = b * (1 - s * (1 - f))
        switch i {
        case 0: return (b, t, p)
        case 1: return (q, b, p)
        case 2: return (p, b, t)
        case 3: return (p, q, b)
        case 4: return (t, p, b)
        default: return (b, p, q)
        }
    }

    // MARK: Floating surfaces

    /// Dims the page behind the command bar, so what is being typed reads as the only live
    /// thing on screen. Black rather than a material: it must darken, not blur again.
    /// Light: Arc hardly dims the page, and the bar's own shadow does most of the lifting.
    static let scrimOpacity = 0.12
    /// Small floating surfaces keep their dark fill. The command bar uses CommandInk.
    static let barFill = Color(white: 0.08).opacity(0.96)
    /// The one blur allowed on a floating surface, *under* `barFill`. Arc's bar is flat —
    /// no Liquid Glass, no specular rim, no refraction — but the page behind it is still
    /// softened rather than merely dimmed, which is what this does and all it does.
    package static let barMaterial = AnyShapeStyle(Material.regular)
    /// The bar's stroke (74 on 20): brighter than a hairline because it sits on the darkest
    /// surface in the app and has a shadow outside it to hold against.
    package static let barStroke = Color.white.opacity(0.22)
    /// Command bar row fills (42 on 20). Quieter than the sidebar's: the bar's ground is
    /// already dark, and a strong grey block there reads as a button, not a highlight.
    package static let barSelected = Color.white.opacity(0.10)
    static let barHovered = Color.white.opacity(0.05)
    /// The selected result row with no Space colour: Arc's grey (58 on 20). Opaque, because
    /// the selected row's arrow is drawn in it on a white chip.
    package static let barHighlight = Color(white: 0.23)
    /// The "→" chip (32 on 20) on rows that are not selected; the selected row's is solid
    /// white, with its arrow in the row's colour.
    static let chipFill = Color.white.opacity(0.05)
    /// The bar's type: a title (208 on 20), the placeholder (149), a trailing verb (97), and
    /// the selected row's, which is white.
    package static let barText = Color.white.opacity(0.80)
    package static let barPlaceholder = Color.white.opacity(0.55)
    static let barTrailing = Color.white.opacity(0.33)
    package static let barGlyph = Color.white.opacity(0.68)
    package static let barSelectedText = Color.white
    static let barShadow = Color.black.opacity(0.5)
    static let barShadowRadius: CGFloat = 30
    static let barShadowY: CGFloat = 12
    /// The small floaters inside the card — find, the save-password prompt. Lighter and
    /// tighter than the bar's: they sit on the page, not over the whole window.
    package static let floatShadow = Color.black.opacity(0.3)
    package static let floatShadowRadius: CGFloat = 12
    package static let floatShadowY: CGFloat = 4
    /// How far down the slot a lifted row leaves goes: still a row, plainly not the one in
    /// your hand.
    static let lifted: Double = 0.3
    // Motion. Short and easing out: a fill should arrive under the pointer, never chase it.
    /// Hover and selection fills.
    static var quickSeconds: Double { UIAnimation.feedback.duration(0.15) }
    package static var quick: Animation { .easeOut(duration: quickSeconds) }
    /// The address pill crossfades its host while the search prompt slides in from the left.
    static var pillChange: Animation { .easeOut(duration: UIAnimation.feedback.duration(0.18)) }
    static let pillPromptTravel: CGFloat = 16
    /// Frequent pointer feedback should finish before the next action begins.
    package static var feedback: Animation { .easeOut(duration: UIAnimation.feedback.duration(0.12)) }
    /// A floating surface appearing: scale from `appearScale` and fade, together. The
    /// duration is spelled out because a surface that is a *window* of its own — a Peek —
    /// has to stay alive for exactly as long as its own fade, and `Animation` will not say.
    static var appearDuration: Double { UIAnimation.surfaces.duration(0.15) }
    static var appear: Animation { .easeOut(duration: appearDuration) }
    /// Peek keeps its opening spring while following the floating-panel speed.
    static var peekAppear: Animation {
        .spring(duration: UIAnimation.surfaces.duration(0.28), bounce: 0.12)
    }
    static var sidebarAnimation: Animation { .easeOut(duration: UIAnimation.sidebar.duration(0.2)) }
    /// Keep a small spring on reveal and dismissal without the pronounced edge rebound.
    static var floatingSidebarAnimation: Animation {
        .spring(duration: UIAnimation.sidebar.duration(0.18), bounce: 0.08)
    }
    static let appearScale: CGFloat = 0.97
    /// Arc grows a Peek out of the link: this small at the click, full size centred.
    static let peekOriginScale: CGFloat = 0.08
    /// ⌘O: the card fills the page area about as fast as Arc's (~one frame at 15fps).
    static var peekExpand: Animation { .easeOut(duration: UIAnimation.surfaces.duration(0.18)) }
    /// The Peek's page stays over the new tab a beat past the expansion so the tab
    /// underneath has resumed by the time it is uncovered.
    static var peekExpandHold: Double { UIAnimation.surfaces.duration(0.18) + 0.25 }
    /// The tab list changing shape: a row arriving, leaving, or moving between sections. A
    /// touch of spring, the way Arc's rows settle, but short enough that ⌘W ⌘W ⌘W never
    /// queues up behind itself.
    /// The duration is spelled out because the row you are dragging glides into its slot
    /// when you let go, and the real row can only come back once it has arrived.
    static let defaultListSeconds: Double = 0.28
    static var listSeconds: Double { UIAnimation.tabList.duration(defaultListSeconds) }
    package static var list: Animation { .spring(duration: listSeconds, bounce: 0.12) }
    /// Closing should finish near the departing row's fade, without a reorder spring's tail.
    static var tabCloseSeconds: Double { UIAnimation.tabClosing.duration(0.14) }
    package static var tabClose: Animation { .easeOut(duration: tabCloseSeconds) }
    /// Today rows fade away before their neighbours finish sliding into the gap.
    static var tabRemovalFade: Animation { .easeOut(duration: UIAnimation.tabClosing.duration(0.08)) }
    /// The status bar: how long a link is hovered before its url appears, and how fast the
    /// capsule fades either way.
    static let statusDelay: Double = 1.5
    static var statusFade: Animation { .easeOut(duration: UIAnimation.status.duration(0.18)) }
    /// The status capsule's inset from the card's corner, its height, and the longest url it
    /// shows before the middle is elided.
    static let statusInset: CGFloat = 8
    static let statusHeight: CGFloat = 24
    static let statusMaxChars = 72
    /// A favourite tile appearing or leaving the grid grows in place rather than sliding.
    static let tileAppearScale: CGFloat = 0.6

    // The AI rename shimmer: a pinned row's long page title being replaced by the short name
    // the on-device model came back with. The old name fades and the new one is wiped
    // in from the left, because a row
    // that renames itself silently, seconds after the page loaded, reads as the wrong tab.
    //
    // Only ever for a *model* answer. An ordinary title change — a page navigating, a
    // single-page app swapping its `<title>` — is not an event about the row and gets none
    // of this. See `Tab.noteAITitle`.
    /// How long the new name takes to be wiped in, left to right.
    static let shimmerDuration: Double = 0.5
    static let shimmerSweep = Animation.easeOut(duration: shimmerDuration)
    /// How soft the wiping edge is, as a fraction of the title's own width: a hard edge
    /// reads as clipping, a wide one as a fade with no direction in it.
    static let shimmerEdge: CGFloat = 0.16
    /// The old name leaving. Shorter than the wipe, so the two overlap rather than queue.
    static let shimmerFadeDuration: Double = 0.18
    static let shimmerFade = Animation.easeOut(duration: shimmerFadeDuration)

    // The recent tab switcher (⌃⇥): up to five cards in a row over the page, a favicon
    // over two lines of title each.
    static let switcherCard: CGFloat = 120
    static let switcherCardHeight: CGFloat = 92
    static let switcherIcon: CGFloat = 24
    /// ⌃ held shorter than this is a tap — switch, but never draw the row.
    static let switcherDelay: Double = 0.15
    /// A press held this long on back or forward opens that direction's history instead of
    /// stepping once. Long enough that an ordinary click never opens a menu, short enough
    /// that holding does not feel like waiting for something broken.
    static let holdDelay: Double = 0.4

    // The mini audio player: Arc's black 210×32 pill above the sidebar's footer, measured
    // off Arc's own screenshots — five equal columns, 15pt glyphs, no stroke or shadow.
    static let trayHeight: CGFloat = 32
    /// The hover row holding the title, picture-in-picture and close; a point taller than
    /// the transport row in Arc.
    static let trayTitleHeight: CGFloat = 33
    static let trayRadius: CGFloat = 7.5
    static let trayGlyph = Font.system(size: 15)
    static let trayTitle = Font.system(size: 14)
    /// A hovered button's square: Arc's is 24pt, white at 8% on the black pill.
    static let trayHover = Color.white.opacity(0.08)
    /// Smaller than this on screen and a video is a thumbnail, a hero loop or an ad, not
    /// what the user was watching: auto picture-in-picture leaves those alone rather than
    /// filling the corner of the screen with junk on every tab switch. Arc's rule by eye.
    static let minAutoPiP = CGSize(width: 200, height: 120)

    // Toasts: a pill above the sidebar's footer, gone after `Prefs.toastSeconds` —
    // `toastDuration` is where that starts — unless the pointer is holding it there.
    package static let toastHeight: CGFloat = 32
    static let toastDuration: Double = 3
    /// Quit confirmation: a dark glass card, with room outside its hosting view's content
    /// for the soft shadow to fade instead of being cut at the card's bounds.
    package static let quitDialogWidth: CGFloat = 440
    package static let quitDialogIcon: CGFloat = 48
    package static let quitDialogRadius: CGFloat = 20
    package static let quitShadowInset: CGFloat = 64
    package static let quitCardFill = Color(red: 0.065, green: 0.07, blue: 0.08)
    /// The scrim under the card: how much it darkens the page, and how far it blurs it.
    /// The window remains recognizable, while page text recedes behind the question.
    package static let quitScrim: CGFloat = 0.50
    package static let quitBlur: CGFloat = 14
    /// The scrim blurs a picture of the window rather than the window itself, and takes it
    /// this much smaller than the window is: a quarter of the pixels is a quarter of the
    /// work, and the blur drawn back over them hides every one that shrinking lost.
    package static let quitBlurScale: CGFloat = 2
    /// How much of the space's colour washes over the pill's dark ground.
    static let toastTint: Double = 0.45

    // Peek: a floating page centered inside the browser's content area.
    /// Of the content area, each way; a narrow page also leaves room for the button rail.
    /// Measured off Arc: 81% of the page area's width, centred, and all but 2pt of its height.
    static let peekFraction: CGFloat = 0.81
    static let peekVerticalInset: CGFloat = 2
    static let peekButtonSize: CGFloat = 32
    static let peekButtonGap: CGFloat = 11
    static let peekButtonGlyph = Font.system(size: 14, weight: .semibold)
    /// Arc's corner badge on a favourite a Peek came out of, measured off its tile.
    static let peekBadgeSize: CGFloat = 18
    static let peekBadgeIcon: CGFloat = 12
    static let peekBadgeRadius: CGFloat = 5
    /// Its scrim. Deliberately not `Look.scrimOpacity`: that one sits under a 760pt bar in the
    /// middle of the window, where the page around it is plainly still there. A Peek covers
    /// four fifths of the window, so the strip left over has to read as *behind* on its own,
    /// and at 0.12 it read as a page that had simply gone a shade darker.
    static let peekScrim = Color.black.opacity(0.3)
    /// How long after a Peek closes Archive ▸ Reopen Last Peek still offers it. Long
    /// enough for the Escape you did not mean, short enough that it is never a surprise.
    static let peekReopen: Double = 8
    /// How long after a tab closes ⌘Z still reopens it (Arc's undo-close). See
    /// `Keybindings.undoesClose`.
    static let undoClose: Double = 10
}

extension Color {
    /// `#RRGGBB` as written in a Profile or a Space. ponytail: no alpha, no short form — the
    /// only producers of these strings are `Look.themeSwatches` and `ProfileManager.palette`.
    package init?(hex: String) {
        var v: UInt64 = 0
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, Scanner(string: digits).scanHexInt64(&v) else { return nil }
        self.init(.sRGB,
                  red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255)
    }
}

/// Behind-window blur for the window and floating sidebar — the desktop shows through
/// either sidebar presentation. This is the only blur treatment in the window chrome:
/// every control on top of it is a flat fill from `Look`, the way Arc's are. Floating
/// surfaces add `Look.barMaterial` under `Look.barFill`, or Liquid Glass when the user asks
/// for it (`SidebarToolPreferences.glassKey`).
/// `.fullScreenUI` because it is the most transparent material AppKit has (44 % opaque in a
/// probe over white and black; `.underWindowBackground` read as good as opaque), and the
/// whole point is the wallpaper reading through the Space's ground on top of it.
package struct WindowGlass: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .fullScreenUI
    package init(material: NSVisualEffectView.Material = .fullScreenUI) { self.material = material }
    package func makeNSView(context: Context) -> NSVisualEffectView { Self.surface(material: material) }
    package func updateNSView(_ v: NSVisualEffectView, context: Context) { v.material = material }

    /// `appearance` pins it light or dark; nil follows the window.
    static func surface(_ appearance: NSAppearance.Name? = nil,
                        material: NSVisualEffectView.Material = .fullScreenUI) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        v.appearance = appearance.flatMap(NSAppearance.init(named:))
        return v
    }
}

/// A one-pixel horizontal rule in the hairline colour. `Divider()` picks its own colour
/// and the card stroke would not match it.
package struct Hairline: View {
    package init() {}
    package var body: some View { Rectangle().fill(Look.hairline).frame(height: 1) }
}

extension View {
    /// The 1px line around a card, a field, the command bar. `strokeBorder` keeps the whole
    /// pixel inside the shape, so it never blurs against the fill's antialiased edge.
    package func hairline(radius: CGFloat, _ color: Color = Look.hairline) -> some View {
        overlay { RoundedRectangle(cornerRadius: radius).strokeBorder(color, lineWidth: 1) }
    }
}
