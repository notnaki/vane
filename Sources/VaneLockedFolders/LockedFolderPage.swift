import SwiftUI
import LocalAuthentication
import vane

/// Only a frozen, heavily obscured image is drawn behind the unlock control. The live
/// WebView has already been released, so it cannot receive clicks, focus, or accessibility.
struct LockedFolderPage: View {
    @EnvironmentObject var store: TabStore
    let folder: Folder
    @StateObject private var control = FolderUnlockControl()
    @State private var usingPassword = false
    @AppStorage(FolderUnlockMethod.key, store: UserDefaults.vane) private var method = FolderUnlockMethod.touchID
    private var hasTouchID: Bool {
        control.context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    private var usesInline: Bool { method == .touchID && hasTouchID }

    var body: some View {
        ZStack {
            Color(nsColor: Look.pageGround)
            if let image = store.lockedFolderBackdrop {
                Image(nsImage: image).resizable().scaledToFill()
                    .blur(radius: 28, opaque: true)
                    .overlay(Color(nsColor: Look.pageGround).opacity(0.35))
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
            VStack(spacing: 0) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(Look.inkSecondary)
                    .accessibilityHidden(true)
                    .padding(.bottom, 22)
                Text(folder.name)
                    .font(.system(size: 15, weight: .medium))
                    .lineLimit(2)
                Text("Unlock this folder to see its tabs.")
                    .font(.system(size: 12))
                    .foregroundStyle(Look.inkSecondary)
                    .padding(.top, 6)
                    .padding(.bottom, 24)
                InlineUnlockButton(
                    context: control.context, inline: usesInline, authenticating: control.authenticating,
                    title: control.authenticating ? (usingPassword ? "Unlocking…" : "Touch the Touch ID sensor")
                        : (usesInline ? "Unlock with Touch ID" : "Unlock folder…"),
                    attached: {
                        if control.beginAutomaticUnlock(for: folder.id, usingInline: usesInline) {
                            unlock(password: false)
                        }
                    }
                ) { unlock(password: !usesInline) }
                HStack(spacing: 16) {
                    if usesInline {
                        Button("More unlock options…") {
                            if control.authenticating {
                                // Retire the pending scan without dismissing the sidebar request.
                                store.folderAuthentication.lock(folder.id, profile: store.profileID)
                                control.cancel()
                            }
                            unlock(password: true)
                        }
                            .help("Opens macOS authentication, where you can use your Mac login password.")
                            .disabled(control.authenticating && usingPassword)
                    }
                    if store.folderUnlockRequest != nil {
                        Button("Cancel") { store.cancelFolderUnlock(); control.cancel() }
                    }
                }
                .buttonStyle(.plain).font(.system(size: 11))
                .foregroundStyle(Look.inkSecondary)
                .padding(.top, 14)
                if !usesInline {
                    Text("Use your Mac login password.")
                        .font(.system(size: 11)).foregroundStyle(Look.inkSecondary)
                        .padding(.top, 8)
                }
                if control.failed {
                    Text("Couldn’t unlock. Please try again.")
                        .font(.system(size: 11)).foregroundStyle(Look.inkSecondary)
                        .padding(.top, 12).transition(.opacity)
                }
            }
            .multilineTextAlignment(.center)
            .padding(32)
            .frame(maxWidth: 360)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .accessibilityElement(children: .contain)
        .onChange(of: folder.id) { control.cancel() }
        .onChange(of: control.failed) { if control.failed { axAnnounce("Couldn’t unlock. Please try again.") } }
        .onDisappear {
            control.cancel(leavingPage: true)
            store.cancelFolderUnlock()
        }
    }

    private func unlock(password: Bool) {
        usingPassword = password
        control.authenticating = true
        control.failed = false
        let attemptedContext = control.context
        if store.folderUnlockRequest == nil, !store.usesInlineFolderUnlock {
            store.unlockFolder(folder.id) { success in finish(success, from: attemptedContext) }
            return
        }
        if store.folderUnlockRequest == nil { store.unlockFolder(folder.id) }
        let authenticate: FolderAuthentication.Authenticator
        if password {
            // A new, unattached context deliberately permits the macOS password dialog.
            authenticate = store.folderAuthentication.systemAuthenticator
        } else {
            let embedded = control.context
            authenticate = { reason, reply in
                let policy = LAPolicy.deviceOwnerAuthenticationWithBiometrics
                guard embedded.canEvaluatePolicy(policy, error: nil) else { reply(false); return nil }
                embedded.evaluatePolicy(policy, localizedReason: reason) { success, _ in
                    Task { @MainActor in reply(success) }
                }
                return embedded
            }
        }
        store.runFolderUnlock(using: authenticate) { success in finish(success, from: attemptedContext) }
    }

    private func finish(_ success: Bool, from attemptedContext: LAContext) {
        guard control.context === attemptedContext else { return }
        Motion.list { control.finish(success, from: attemptedContext) }
        if success, let current = store.current { store.current = current }
    }
}

/// A successful LAContext can reuse its credential. Retire it after each attempt so a
/// nested lock screen that remains mounted cannot unlock again with an old fingerprint.
@MainActor final class FolderUnlockControl: ObservableObject {
    @Published var context = LAContext()
    @Published var authenticating = false
    @Published var failed = false
    private var automaticFolder: UUID?

    /// Context replacement reattaches the embedded view. Only a new folder may auto-start;
    /// a failure or cancellation on the same page must not cause a retry loop.
    func beginAutomaticUnlock(for folder: UUID, usingInline: Bool) -> Bool {
        guard usingInline, !authenticating, automaticFolder != folder else { return false }
        automaticFolder = folder
        authenticating = true
        failed = false
        return true
    }

    func finish(_ success: Bool, from attemptedContext: LAContext) {
        guard context === attemptedContext else { return }
        finish(success)
    }

    func finish(_ success: Bool) {
        cancel()
        failed = !success
    }

    func cancel(leavingPage: Bool = false) {
        context.invalidate()
        context = LAContext()
        authenticating = false
        failed = false
        if leavingPage { automaticFolder = nil }
    }
}
