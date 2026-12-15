import AppKit
import SwiftUI
import vane

// MARK: - The card

/// "Open “Zoom”?" — the flat card the answer is given on, in the shape the Clear Browsing
/// Data sheet is built from: a heading, a line saying who is asking, and the buttons at the
/// trailing edge with the safe one furthest from the pointer's path.
///
/// Presented as a sheet on whichever window the tab is in, so it is anchored to the page
/// that asked rather than floating over the whole app: a background tab in another window
/// cannot put a dialog in front of what you are reading.
struct ExternalAppCard: View {
    let prompt: ExternalApps.Prompt
    let answer: (ExternalApps.Answer) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset * 1.5) {
            HStack(alignment: .top, spacing: Look.rowSpacing) {
                icon
                    .frame(width: Look.appIcon, height: Look.appIcon)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Look.captionGap) {
                    Text(ExternalApps.title(app: prompt.name, scheme: prompt.scheme))
                        .font(Look.heading).foregroundStyle(Look.inkPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(ExternalApps.body(host: prompt.originLabel, app: prompt.name, embeddedOn: prompt.embeddedOn))
                        .font(Look.footnote).foregroundStyle(Look.inkQuiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: Look.inset) {
                Spacer(minLength: 0)
                if prompt.app == nil {
                    // Nothing to allow: the only honest button is the one that says so.
                    Button("OK") { answer(.cancel) }
                        .keyboardShortcut(.defaultAction)
                        // …and Escape has to take it down as well, since it is the key
                        // every other card in the app answers to. A hidden second button
                        // rather than a second `keyboardShortcut` on the same one, which
                        // replaces the first instead of adding to it.
                        .background {
                            Button("Cancel") { answer(.cancel) }
                                .keyboardShortcut(.cancelAction)
                                .frame(width: 0, height: 0).opacity(0)
                                .accessibilityHidden(true)
                        }
                } else {
                    Button("Cancel") { answer(.cancel) }
                        .keyboardShortcut(.defaultAction)
                        .background {
                            Button("Cancel") { answer(.cancel) }
                                .keyboardShortcut(.cancelAction)
                                .frame(width: 0, height: 0).opacity(0)
                                .accessibilityHidden(true)
                        }
                    // Not the default action: "never ask me again" is not what Return
                    // should mean, and it is the one answer that cannot be taken back by
                    // simply clicking Cancel next time.
                    Button(prompt.scope?.privateTabID == nil ? "Always Allow" : "Allow for This Private Tab") { answer(.always) }
                        .disabled(prompt.scope == nil)
                        .help(prompt.scope == nil
                              ? "This request has no origin to remember an answer for."
                              : "Opens \(prompt.scheme): links from \(prompt.originLabel) in this profile without asking.")
                    Button("Allow") { answer(.once) }
                }
            }
        }
        .padding(Look.paneMargin)
        .frame(width: Look.appPrompt)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(ExternalApps.title(app: prompt.name, scheme: prompt.scheme))
        .accessibilityValue(ExternalApps.body(host: prompt.originLabel, app: prompt.name, embeddedOn: prompt.embeddedOn))
    }

    /// The handler's own icon, which is the fastest way to see whether the app about to
    /// open is the one you meant. A symbol when nothing claims the scheme.
    @ViewBuilder private var icon: some View {
        if let app = prompt.app {
            Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                .resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        } else {
            Image(systemName: "questionmark.app.dashed")
                .resizable().aspectRatio(contentMode: .fit)
                .foregroundStyle(Look.inkQuiet)
        }
    }
}
