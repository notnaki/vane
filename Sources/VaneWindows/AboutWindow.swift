import AppKit
import vane
import SwiftUI

/// Vane's About window, in place of the stock panel: icon, name, tagline, Version / Build /
/// Commit, then Docs, GitHub and Reddit. The values come from the bundle, which make-app.sh stamps
/// from the git tag and history; a dev binary shows dashes.
@MainActor enum AboutWindow {
    static let repo = URL(string: "https://github.com/notnaki/vane")!
    static let docs = URL(string: "https://vane.so/docs.html")!
    static let reddit = URL(string: "https://www.reddit.com/r/vaneapp/")!
    private static var window: NSWindow?

    static func show() {
        if let window { window.makeKeyAndOrderFront(nil); return }
        let info = Bundle.main.infoDictionary ?? [:]
        let host = NSHostingView(rootView: AboutView(
            version: info["CFBundleShortVersionString"] as? String ?? "—",
            build: info["CFBundleVersion"] as? String ?? "—",
            commit: info["VaneGitCommit"] as? String ?? ""))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "About Vane"
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        // Like the stock panel: not a document window, so not in the Window menu or the
        // Dock-reopen count.
        window.isExcludedFromWindowsMenu = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.contentView = host
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }
}

struct AboutView: View {
    let version: String
    let build: String
    let commit: String

    var body: some View {
        VStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            Text("Vane")
                .font(.system(size: 28, weight: .bold))
            Text("A native macOS browser. A little more room for the web.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, -4)
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
                row("Version") { value(version) }
                row("Build") { value(build) }
                row("Commit") {
                    if commit.isEmpty { value("—") } else {
                        Link(commit, destination: AboutWindow.repo.appending(path: "commit/\(commit)"))
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                            .pointerStyle(.link)
                    }
                }
            }
            .padding(.top, 8)
            HStack(spacing: 10) {
                Link("Docs", destination: AboutWindow.docs)
                Link("GitHub", destination: AboutWindow.repo)
                Link("Reddit", destination: AboutWindow.reddit)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .padding(.top, 10)
        }
        .padding(.top, 26)
        .padding(.bottom, 22)
        .padding(.horizontal, 20)
        .frame(width: 340)
    }

    private func row<V: View>(_ label: String, @ViewBuilder _ content: () -> V) -> some View {
        GridRow {
            Text(label).font(.system(size: 13)).gridColumnAlignment(.trailing)
            content()
        }
    }

    private func value(_ text: String) -> some View {
        Text(text).font(.system(size: 13, design: .monospaced)).foregroundStyle(.secondary)
            .textSelection(.enabled)
    }
}
