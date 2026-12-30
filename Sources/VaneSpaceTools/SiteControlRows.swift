// What the Site Controls popover lists for a site: its rows and its Settings section.
// Built only while the popover is open; the address pill reads the model's glyph and
// connection, which stay in vane.
import Foundation
import vane

extension SiteControlModel {
    /// Which row, so the view can act on one without matching on its title.
    package enum RowID: Hashable, Sendable {
        case camera, microphone, location, popups, notifications, localFonts, windowManagement, midi, midiSysex, pictureInPicture, zoom, blocker, blockerSettings, reader, translate, translateOffers, actAsChrome, capture, boost, clearData, developer
        /// The index into `extensions`, which is also the index into the host's contexts.
        case ext(Int)
        /// The index into `apps`: one remembered "Always Allow" for another app.
        case app(Int)
        /// One kind of link the site opens or asks to, by scheme: a page can ask for another
        /// one while the popover is up, and an index would then turn on the wrong one.
        case links(String)
        /// The index into `serialPorts`: one device picked in the serial port chooser.
        case serial(Int)
        /// The index into `hidDevices`: one device picked in the HID device chooser.
        case hid(Int)
        /// The index into `usbDevices`.
        case usb(Int)
        /// The index into `bluetoothDevices`.
        case bluetooth(Int)
    }

    /// What sits at the trailing edge of a row.
    package enum Control: Equatable, Sendable {
        case toggle(Bool)
        /// Allow / Block / Ask. A permission has three answers, and collapsing the third
        /// into "off" is the lie this case exists to avoid.
        case permission(Bool?)
        /// The zoom stepper's current label ("100%", "125%").
        case zoom(String)
        /// The row is the button: Clear Site Data.
        case action
    }

    package struct Row: Identifiable, Equatable, Sendable {
        package let id: RowID
        package let title: String
        package let glyph: String
        package let control: Control
        /// A second line under the title, for when a row does less than its name promises.
        package var note: String?
        /// Greyed and unclickable. `note` says why.
        package var inert = false
        /// A mark on the row's icon: an extension action's badge.
        package var badge: String?
        /// The icon is drawn dim and the row's tap does nothing, but the row is not inert —
        /// its switch still works. A disabled extension action, and only that.
        package var dim = false
    }

    /// The rows, in Arc's order: what the page may do, then how it is shown, then what can
    /// be taken away from it, and the developer switch last.
    package var rows: [Row] {
        guard !siteless else { return [] }
        var out: [Row] = [
            Row(id: .camera, title: "Camera", glyph: "camera", control: .permission(camera),
                note: cameraOnce ? "Allowed once, until this tab navigates or closes." : nil),
            Row(id: .microphone, title: "Microphone", glyph: "mic",
                control: .permission(microphone),
                note: microphoneOnce ? "Allowed once, until this tab navigates or closes." : nil),
            Row(id: .popups, title: "Pop-ups", glyph: "macwindow.on.rectangle",
                control: .permission(popups),
                note: "Pop-ups you click open either way. Ask blocks the rest and offers to open them."),
            Row(id: .notifications, title: "Notifications", glyph: "bell",
                control: .permission(notifications),
                note: notificationsOnce ? "Allowed once, until this tab navigates or closes." : nil),
            Row(id: .localFonts, title: "Fonts", glyph: "textformat",
                control: .permission(localFonts),
                note: localFontsOnce ? "Allowed once, until this tab navigates or closes." : nil),
            // ponytail: the switch is offered whatever the page holds, because whether
            // there is a detachable video is a question only the page can answer and only
            // asynchronously — `window.__vanePiP()` returns 'unsupported' and the switch
            // springs back. Upgrade path: publish that answer onto `Tab` from the same
            // script that already reports the mode, and this row gets `inert` like Reader's.
            Row(id: .pictureInPicture, title: "Picture in Picture", glyph: "pip",
                control: .toggle(pictureInPicture)),
            Row(id: .zoom, title: "Zoom", glyph: "textformat.size",
                control: .zoom(PillState.zoomLabel(zoom) ?? "100%")),
            Row(id: .blocker, title: "Block Ads", glyph: "shield",
                control: .toggle(blocking),
                note: adsAllowedOnce ? "Ads allowed once, until this tab leaves the site or closes."
                    : profileBlocking ? "This exact host in this profile. Changing it reloads the page." : "Blocking is off for this profile. Enable it in Privacy settings.",
                inert: !profileBlocking),
            Row(id: .blockerSettings, title: "Filter Lists and Diagnostics", glyph: "list.bullet.rectangle",
                control: .action),
            Row(id: .reader, title: "Reader Mode", glyph: "doc.plaintext",
                control: .toggle(reader),
                note: reader || readerAvailable ? nil : "This page has no article to read.",
                inert: !(reader || readerAvailable)),
            Row(id: .translate, title: "Translate Page", glyph: "translate",
                control: .toggle(translated)),
        ]
        if let offersTranslation {
            out.append(Row(id: .translateOffers, title: "Offer to Translate", glyph: "character.bubble",
                           control: .toggle(offersTranslation),
                           note: offersTranslation ? nil : "Never translate this site is on."))
        }
        for (i, ext) in extensions.enumerated() {
            out.append(Row(id: .ext(i), title: ext.name,
                           // The fallback only: the view draws the action's own icon when
                           // WebKit can load one, which is nearly always.
                           glyph: "puzzlepiece.extension",
                           control: .toggle(ext.allowed),
                           note: ext.requested && !ext.allowed ? "Asks for access to this site."
                               : ext.enabled ? nil : "Not available on this page.",
                           badge: ext.badge, dim: !ext.enabled))
        }
        // Few sites ask, so only once this one has an answer.
        if windowManagement != nil {
            out.append(Row(id: .windowManagement, title: "Window Management", glyph: "display.2", control: .permission(windowManagement),
                           note: windowManagementOnce ? "Allowed once, until this tab navigates or closes."
                            : "See your displays and put its windows on them."))
        }
        // What this site may open outside the browser. Only ever the answers that exist: a
        // site that has never been allowed an app has no row here, the same way a site with
        // no extensions has none for those.
        for (i, app) in apps.enumerated() {
            out.append(Row(id: .app(i), title: "Can Open " + app.name,
                           glyph: "arrow.up.forward.app",
                           control: .toggle(true),
                           note: "Always opens " + app.scheme + ": links from this site."))
        }
        for link in linkHandlers {
            out.append(Row(id: .links(link.scheme), title: "Open " + link.name, glyph: "link",
                           control: .toggle(link.allowed == true),
                           note: link.allowed == true ? "Opens \(link.scheme): links from every site. Turn off to use your Mac’s app."
                               : "This site asks to open \(link.scheme): links from every site."))
        }
        // Only once there is an answer: few sites ever ask.
        if midi != nil {
            out.append(Row(id: .midi, title: "MIDI Devices", glyph: "pianokeys", control: .permission(midi),
                           note: midiOnce ? "Allowed once, until this tab navigates or closes." : nil))
        }
        if midiSysex != nil {
            out.append(Row(id: .midiSysex, title: "Reprogram MIDI Devices", glyph: "pianokeys", control: .permission(midiSysex),
                           note: midiSysexOnce ? "Allowed once, until this tab navigates or closes." : nil))
        }
        for (i, port) in serialPorts.enumerated() {
            out.append(Row(id: .serial(i), title: "Serial Port: " + port, glyph: "cable.connector",
                           control: .toggle(true),
                           note: "This site can connect to this serial port. Turn off to forget it."))
        }
        for (i, device) in hidDevices.enumerated() {
            out.append(Row(id: .hid(i), title: "HID Device: " + device, glyph: "gamecontroller",
                           control: .toggle(true),
                           note: "This site can connect to this device. Turn off to forget it."))
        }
        for (i, device) in usbDevices.enumerated() {
            out.append(Row(id: .usb(i), title: "USB Device: " + device, glyph: "cable.connector.horizontal",
                           control: .toggle(true),
                           note: "This site can connect to this device. Turn off to forget it."))
        }
        for (i, device) in bluetoothDevices.enumerated() {
            out.append(Row(id: .bluetooth(i), title: "Bluetooth Device: " + device, glyph: "antenna.radiowaves.left.and.right",
                           control: .toggle(true),
                           note: "This site can connect to this device. Turn off to forget it."))
        }
        if scheme?.lowercased() == "http" || scheme?.lowercased() == "https" {
            out.append(Row(id: .boost, title: boosted ? "Edit Boost" : "Boost This Site", glyph: "paintbrush.pointed", control: .action))
            out.append(Row(id: .actAsChrome, title: "Act as Chrome", glyph: "theatermasks",
                           control: .toggle(actAsChrome && !userAgentOverridden),
                           note: userAgentOverridden ? "View → Developer → User Agent is set and applies to every site."
                            : "For sites that turn away other browsers. Streaming video may stop working with it on. Changing it reloads the page.",
                           inert: userAgentOverridden))
        }
        if SitePermissions.supportsLocation {
            out.insert(Row(id: .location, title: "Location", glyph: "location", control: .permission(location),
                           note: (locationOnce ? "Allowed once, until this tab navigates or closes. " : "")
                            + "Revoking location reloads this page. Existing access ends when reload completes."), at: 2)
        }
        out.append(Row(id: .capture, title: "Capture a Portion of This Page",
                       glyph: "camera.viewfinder", control: .action))
        out.append(Row(id: .clearData, title: "Clear Site Data…", glyph: "trash",
                       control: .action))
        out.append(Row(id: .developer, title: "Developer Mode", glyph: "hammer",
                       control: .toggle(developer),
                       note: "The dev bar and Web Inspector for this site. On by itself for localhost."))
        return out
    }

    /// Arc's Settings section: not every setting, only the ones this site has something to
    /// say about. Ad blocking (where the profile has it on) and Developer Mode always; a
    /// permission once it has an answer; zoom once it is off 100%; an app once it may be
    /// opened. Everything else waits in Site Settings, one click further in.
    package struct Setting: Identifiable, Equatable, Sendable {
        package let id: RowID
        package let title: String
        package let value: String
        package let glyph: String
        /// Drawn on a light disc rather than a dark one: allowed, or on.
        package let on: Bool
    }

    package var settings: [Setting] {
        guard !siteless else { return [] }
        var out: [Setting] = []
        if profileBlocking {
            out.append(Setting(id: .blocker, title: "Block Ads",
                               value: blocking ? "On" : adsAllowedOnce ? "Allowed Once" : "Always Allowed",
                               glyph: blocking ? "shield.fill" : "shield.slash", on: blocking))
        }
        out.append(Setting(id: .developer, title: "Developer Mode", value: developer ? "On" : "Off",
                           glyph: "hammer.fill", on: developer))
        let permissions: [(RowID, String, String, Bool?, Bool)] = [
            (.camera, "Camera", "camera.fill", camera, cameraOnce),
            (.microphone, "Microphone", "mic.fill", microphone, microphoneOnce),
            (.location, "Location", "location.fill", location, locationOnce),
            (.popups, "Pop-ups", "macwindow.on.rectangle", popups, false),
            (.notifications, "Notifications", "bell.fill", notifications, notificationsOnce),
            (.localFonts, "Fonts", "textformat", localFonts, localFontsOnce),
            (.windowManagement, "Window Management", "display.2", windowManagement, windowManagementOnce),
            (.midi, "MIDI Devices", "pianokeys", midi, midiOnce),
            (.midiSysex, "Reprogram MIDI Devices", "pianokeys", midiSysex, midiSysexOnce),
        ]
        for (id, title, glyph, answer, once) in permissions {
            guard let answer else { continue }
            out.append(Setting(id: id, title: title,
                               value: answer ? (once ? "Allowed Once" : "Allowed") : "Blocked",
                               glyph: glyph, on: answer))
        }
        if pictureInPicture {
            out.append(Setting(id: .pictureInPicture, title: "Picture in Picture", value: "On", glyph: "pip.fill", on: true))
        }
        if let label = PillState.zoomLabel(zoom) {
            out.append(Setting(id: .zoom, title: "Zoom", value: label, glyph: "textformat.size", on: true))
        }
        if actAsChrome && !userAgentOverridden {
            out.append(Setting(id: .actAsChrome, title: "Act as Chrome", value: "On", glyph: "theatermasks.fill", on: true))
        }
        if translated {
            out.append(Setting(id: .translate, title: "Translation", value: "On", glyph: "translate", on: true))
        }
        for (i, app) in apps.enumerated() {
            out.append(Setting(id: .app(i), title: "Open " + app.name, value: "Allowed",
                               glyph: "arrow.up.forward.app.fill", on: true))
        }
        for link in linkHandlers {
            out.append(Setting(id: .links(link.scheme), title: "Open " + link.name,
                               value: link.allowed.map { $0 ? "Allowed" : "Blocked" } ?? "Off",
                               glyph: "link", on: link.allowed == true))
        }
        for (i, port) in serialPorts.enumerated() {
            out.append(Setting(id: .serial(i), title: "Serial Port: " + port, value: "Allowed",
                               glyph: "cable.connector", on: true))
        }
        for (i, device) in hidDevices.enumerated() {
            out.append(Setting(id: .hid(i), title: "HID Device: " + device, value: "Allowed",
                               glyph: "gamecontroller.fill", on: true))
        }
        for (i, device) in usbDevices.enumerated() {
            out.append(Setting(id: .usb(i), title: "USB Device: " + device, value: "Allowed",
                               glyph: "cable.connector.horizontal", on: true))
        }
        for (i, device) in bluetoothDevices.enumerated() {
            out.append(Setting(id: .bluetooth(i), title: "Bluetooth Device: " + device, value: "Allowed",
                               glyph: "antenna.radiowaves.left.and.right", on: true))
        }
        return out
    }
}
