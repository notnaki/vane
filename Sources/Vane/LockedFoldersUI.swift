import SwiftUI
import CoreImage.CIFilterBuiltins
import LocalAuthentication
import LocalAuthenticationEmbeddedUI

/// The unlock pill shared by locked folders and Settings → Passwords. With `inline`, the
/// embedded LocalAuthentication view sits under a fingerprint glyph inside it, so the scan
/// runs in the page rather than in a system sheet; `attached` runs once that view (for each
/// context) is attached, which is the earliest an embedded evaluation stays inline.
package struct InlineUnlockButton: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let context: LAContext
    let inline: Bool
    let authenticating: Bool
    let title: String
    var attached: () -> Void = {}
    let action: () -> Void

    package init(context: LAContext, inline: Bool, authenticating: Bool, title: String,
                 attached: @escaping () -> Void = {}, action: @escaping () -> Void) {
        self.context = context
        self.inline = inline
        self.authenticating = authenticating
        self.title = title
        self.attached = attached
        self.action = action
    }

    package var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if inline {
                    ZStack {
                        EmbeddedFolderAuthentication(context: context, attached: attached)
                            .id(ObjectIdentifier(context))
                        // Apple's Touch ID red, as in the system's own prompt.
                        Image(systemName: "touchid")
                            .font(.system(size: 25, weight: .light))
                            .foregroundStyle(Color(nsColor: .systemRed))
                            .opacity(authenticating ? 0 : 1)
                    }
                    .frame(width: 28, height: 28)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                } else {
                    Image(systemName: "key.fill").font(.system(size: 13)).accessibilityHidden(true)
                        .task { attached() }
                }
                Text(title).font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(chromeTheme.pillFill, in: .rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Look.inkTertiary.opacity(0.15))
            }
        }
        .buttonStyle(.plain)
        .disabled(authenticating)
        .animation(Motion.reduced ? nil : Look.quick, value: authenticating)
    }
}

/// The context is attached before `attached` evaluates it, keeping biometric UI inline.
/// The LAAuthenticationView is only made while the control is in a window: a copy SwiftUI
/// keeps alive off screen would otherwise take the shared context, and LocalAuthentication
/// pauses a scan whose view is not visible — Touch ID then never answers.
private struct EmbeddedFolderAuthentication: NSViewRepresentable {
    let context: LAContext
    let attached: () -> Void
    func makeNSView(context: Context) -> Host { Host(context: self.context, attached: attached) }
    func updateNSView(_ view: Host, context: Context) { view.attached = attached }

    final class Host: NSView {
        let laContext: LAContext
        var attached: () -> Void
        private var auth: LAAuthenticationView?
        private var didAttach = false
        init(context: LAContext, attached: @escaping () -> Void) {
            laContext = context
            self.attached = attached
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !didAttach else { return }
            if auth == nil {
                let view = LAAuthenticationView(context: laContext, controlSize: .small)
                view.frame = bounds
                view.autoresizingMask = [.width, .height]
                addSubview(view)
                auth = view
            }
            // After the view holds the context, as the old appearance task did; a turn later
            // so SwiftUI is not mid-update when the evaluation publishes.
            DispatchQueue.main.async { [weak self] in
                // Detached before this turn: the next window attach tries again.
                guard let self, self.window != nil, !self.didAttach else { return }
                self.didAttach = true
                self.attached()
            }
        }
    }
}

@MainActor enum LockedFolderBackdrop {
    /// Downsample before blurring so text is never retained at readable resolution.
    static func capture(_ tab: Tab) -> NSImage? {
        let source: NSImage?
        if let snapshot = tab.windowSnapshot {
            source = snapshot
        } else if let web = tab.existingWeb, !web.bounds.isEmpty,
                  let bitmap = web.bitmapImageRepForCachingDisplay(in: web.bounds) {
            web.cacheDisplay(in: web.bounds, to: bitmap)
            let image = NSImage(size: web.bounds.size)
            image.addRepresentation(bitmap)
            source = image
        } else {
            source = nil
        }
        guard let source, source.size.width > 0, source.size.height > 0 else { return nil }
        let size = NSSize(width: 32, height: max(1, 32 * source.size.height / source.size.width))
        let small = RasterImage.make(size: size) { bounds in source.draw(in: bounds) }
        guard let data = small?.tiffRepresentation, let input = CIImage(data: data) else { return nil }
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = input.clampedToExtent()
        blur.radius = 3
        guard let output = blur.outputImage?.cropped(to: input.extent),
              let cg = CIContext.vane.createCGImage(output, from: input.extent) else { return nil }
        return NSImage(cgImage: cg, size: source.size)
    }
}
