import AppKit
import SwiftUI
import XCTest
@testable import vane
@testable import VaneSettings

@MainActor final class AppearanceSettingsTests: XCTestCase {
    func testAppearanceReplacesIconAndReadsTheInterfaceStylePreference() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        let loop = try await NativeFixtureApplicationLoop.acquire(activationPolicy: .accessory)
        // Look.mac is read once per process: settle it before writing "mac", or every
        // test after this one in the shard would run in the Mac style.
        _ = Look.mac
        let oldStyle = UserDefaults.vane.object(forKey: Look.interfaceStyleKey)
        defer { UserDefaults.vane.set(oldStyle, forKey: Look.interfaceStyleKey) }
        do {
            XCTAssertEqual(SettingsTab.toolbarTabs.map(\.id),
                           ["general", "profiles", "max", "links", "shortcuts", "appearance", "icloud", "advanced"])
            UserDefaults.vane.set("default", forKey: Look.interfaceStyleKey)
            let normal = try renderAppearance()
            UserDefaults.vane.set("streamlined", forKey: Look.interfaceStyleKey)
            let streamlined = try renderAppearance()
            XCTAssertNotEqual(normal, streamlined,
                              "The relocated picker must read the existing isolated interface-style preference")
            UserDefaults.vane.set("mac", forKey: Look.interfaceStyleKey)
            let mac = try renderAppearance()
            XCTAssertNotEqual(streamlined, mac, "The picker must offer Mac as its own interface style")
            try await loop.close()
        } catch { try await loop.close(); throw error }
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

    /// Mac's roomier top row moves the traffic lights with it, and its 32pt glass buttons
    /// still fit beside them in a default-width sidebar without falling back to the menu.
    func testMacHeaderKeepsTheLightsCentredAndFitsTheDefaultSidebar() {
        XCTAssertEqual(Look.lightsCentre, Look.topInset + Look.topRow / 2)
        XCTAssertLessThanOrEqual(Look.inset * 2 + Look.trafficLights + Look.macHeaderControl * 4,
                                 Look.sidebarWidth)
        XCTAssertFalse(SidebarChromeLayout(width: Look.sidebarWidth).usesOverflow)
    }

    /// The offscreen host can render controls without populating its AX tree.
    /// Compare actual rendered preferences without a foreground/AX prerequisite.
    private func renderAppearance() throws -> Data {
        let content = NSHostingView(rootView: AppearancePane(selection: SettingsSelection())
            .font(Look.text).toggleStyle(SettingsToggleStyle()).controlSize(.regular)
            .defaultAppStorage(.vane).environment(\.colorScheme, .light)
            .padding(.horizontal, 64).frame(width: 760, height: 480, alignment: .top)
            .background(Color(nsColor: .windowBackgroundColor)))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 760, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // Match the SwiftUI fixture's forced light scheme on dark macOS desktops.
        window.appearance = NSAppearance(named: .aqua)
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
