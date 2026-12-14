import AppKit
import SwiftUI
import XCTest
@testable import vane

@MainActor final class AppearanceSettingsTests: XCTestCase {
    func testAppearanceReplacesIconAndKeepsPreferencesInTheSameSettingsWindow() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let policy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(policy) }
        let loop = try await NativeFixtureApplicationLoop.acquire(activationPolicy: .accessory)
        var settings: NSWindow?
        let oldStyle = UserDefaults.vane.object(forKey: Look.interfaceStyleKey)
        let oldIcon = UserDefaults.vane.object(forKey: AppIcon.key)
        defer {
            settings?.close()
            UserDefaults.vane.set(oldStyle, forKey: Look.interfaceStyleKey)
            UserDefaults.vane.set(oldIcon, forKey: AppIcon.key)
        }
        do {
            XCTAssertEqual(SettingsTab.toolbarTabs.map(\.id),
                           ["general", "profiles", "max", "links", "shortcuts", "appearance", "icloud", "advanced"])
            UserDefaults.vane.set("default", forKey: Look.interfaceStyleKey)
            let normal = try renderAppearance()
            UserDefaults.vane.set("streamlined", forKey: Look.interfaceStyleKey)
            let streamlined = try renderAppearance()
            XCTAssertNotEqual(normal, streamlined,
                              "The relocated picker must read the existing isolated interface-style preference")
            // Icon selection still uses the same persistence path after moving the card.
            let icon = AppIcon.current
            AppIcon.apply(icon)
            XCTAssertEqual(UserDefaults.vane.string(forKey: AppIcon.key), icon)

            SettingsWindow.show(tab: "icon")
            let window = try XCTUnwrap(NSApp.windows.first { SettingsWindow.holds($0) })
            settings = window
            // No foreground input: do not steal the user's desktop while checking layout.
            window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            window.orderBack(nil)
            NSApp.deactivate()
            try await compatibilityWait {
                try loop.verifyRunning()
                window.contentView?.layoutSubtreeIfNeeded()
                return window.title == "Appearance" && window.contentView?.bounds.width ?? 0 > 0
            }
            XCTAssertEqual(window.toolbar?.selectedItemIdentifier?.rawValue, "appearance")
            XCTAssertEqual(NSApp.windows.filter { SettingsWindow.holds($0) }.count, 1)
            window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: 760, height: 520)), display: false)
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(window.frame.width, 760)
            XCTAssertEqual(window.frame.height, 520)
            window.close()
            SettingsWindow.show(tab: "appearance")
            window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
            window.orderBack(nil)
            NSApp.deactivate()
            XCTAssertTrue(SettingsWindow.holds(window), "Appearance reuses the ordinary Settings window")
            XCTAssertEqual(UserDefaults.vane.string(forKey: Look.interfaceStyleKey), "streamlined")
            XCTAssertEqual(UserDefaults.vane.string(forKey: AppIcon.key), icon)
            window.close()
            try await loop.close()
        } catch { settings?.close(); try await loop.close(); throw error }
    }

    func testAppearanceFramePreferenceUpdatesBothRenderingAndBrowserGeometry() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let policy = NSApp.activationPolicy()
        defer { NSApp.setActivationPolicy(policy) }
        let loop = try await NativeFixtureApplicationLoop.acquire(activationPolicy: .accessory)
        let oldFrame = UserDefaults.vane.object(forKey: BrowserPageFrame.hiddenKey)
        defer { UserDefaults.vane.set(oldFrame, forKey: BrowserPageFrame.hiddenKey) }
        do {
            UserDefaults.vane.set(false, forKey: BrowserPageFrame.hiddenKey)
            XCTAssertEqual(BrowserPageFrame.gap, Look.cardGap)
            let framed = try renderAppearance()
            UserDefaults.vane.set(true, forKey: BrowserPageFrame.hiddenKey)
            XCTAssertEqual(BrowserPageFrame.gap, 0)
            let frameless = try renderAppearance()
            XCTAssertNotEqual(framed, frameless,
                              "Appearance must render the same frame preference the browser reads")
            try await loop.close()
        } catch { try await loop.close(); throw error }
    }

    /// The offscreen host can render controls without populating its AX tree.
    /// Compare actual rendered preferences without a foreground/AX prerequisite.
    private func renderAppearance() throws -> Data {
        let content = NSHostingView(rootView: AppearancePane()
            .font(Look.text).toggleStyle(SettingsToggleStyle()).controlSize(.regular)
            .defaultAppStorage(.vane).environment(\.colorScheme, .light)
            .padding(.horizontal, 64).frame(width: 760, height: 480, alignment: .top)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 760, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        defer { window.close() }
        window.orderBack(nil)
        content.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        if let directory = ProcessInfo.processInfo.environment["VANE_APPEARANCE_SNAPSHOTS"] {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let name = UserDefaults.vane.string(forKey: Look.interfaceStyleKey) ?? "default"
            try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        }
        return data
    }
}
