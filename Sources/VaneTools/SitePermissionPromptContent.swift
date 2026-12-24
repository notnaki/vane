import AppKit
import SwiftUI
import vane

extension PermissionsHooks {
    /// Fills the hook vane's `SitePermissionPrompt` builds its Allow question from.
    package static func install() {
        promptContent = { message, information, persistentAllowTitle, icon, once, respond in
            AnyView(PermissionPromptContent(message: message, information: information,
                                            persistentAllowTitle: persistentAllowTitle, icon: icon, once: once, respond: respond))
        }
    }
}

/// The Allow question of a site permission bubble: built once, when the bubble shows.
struct PermissionPromptContent: View {
    let message: String
    let information: String
    let persistentAllowTitle: String
    let icon: String
    let once: Bool
    let respond: (NSApplication.ModalResponse) -> Void

    /// Nothing to remember for some questions (file access).
    private var remembers: Bool { !persistentAllowTitle.isEmpty }

    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .background(.quaternary, in: .circle)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.system(size: 14, weight: .medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button { respond(.abort) } label: {
                    Text("Not Now")
                }
                .buttonStyle(PermissionButtonStyle())
                .keyboardShortcut(.defaultAction)
                .background {
                    Button("Not Now") { respond(.abort) }
                        .keyboardShortcut(.cancelAction)
                        .frame(width: 0, height: 0).opacity(0)
                        .accessibilityHidden(true)
                }
                Button { respond(remembers ? .alertSecondButtonReturn : .alertFirstButtonReturn) } label: {
                    Text("Allow")
                }
                .buttonStyle(PermissionButtonStyle(emphasized: true))
                .help((remembers ? persistentAllowTitle : "Allow Once, until this tab navigates or closes")
                      + ". More choices are available in the context menu.")
                .contextMenu {
                    if once { Button("Allow Once") { respond(.alertFirstButtonReturn) } }
                    if remembers { Button(persistentAllowTitle) { respond(.alertSecondButtonReturn) } }
                    Divider()
                    Button("Don’t Allow") { respond(.alertThirdButtonReturn) }
                }
                .accessibilityActions { if once { Button("Allow Once") { respond(.alertFirstButtonReturn) } } }
                .accessibilityAction(named: "Don’t Allow") { respond(.alertThirdButtonReturn) }
            }
            .font(.system(size: 14, weight: .semibold))
        }
        .foregroundStyle(.primary.opacity(0.8))
        .padding(10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Site permission")
        .accessibilityHint(information)
    }
}
