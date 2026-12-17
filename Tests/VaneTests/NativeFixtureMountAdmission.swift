import AppKit

@MainActor enum NativeFixtureMountAdmission {
    static func surfaceReady(_ root: NSView, in window: NSWindow) -> Bool {
        // A detached SwiftUI layout can consume onAppear before its native
        // viewport exists. Ownership must be established before the first layout.
        guard window.isVisible, window.contentView === root, root.window === window,
              !root.isHiddenOrHasHiddenAncestor else { return false }
        root.layoutSubtreeIfNeeded()
        return root.bounds.width > 1 && root.bounds.height > 1
    }
}
