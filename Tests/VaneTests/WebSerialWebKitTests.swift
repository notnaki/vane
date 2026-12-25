import AppKit
import WebKit
import XCTest
@testable import vane
@testable import VaneSpaceTools
@testable import VaneDevices

/// `navigator.serial` as a real page sees it, in a real tab, against a pty. The chooser is
/// answered by the fixture; nothing here shows a window or touches hardware.
@MainActor final class WebSerialWebKitTests: XCTestCase {
    private var server: NavigationHTTPFixture!
    private var profile = UUID()
    private var tabs: [Tab] = []
    private var pty: SerialPty!

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        server = try NavigationHTTPFixture()
        try await compatibilityWait { self.server.port != nil }
        pty = try SerialPty()
        plug([pty.device])
        WebSerial.chooserForTesting = { $0.first }
    }

    override func tearDown() async throws {
        tabs.forEach { $0.tearDown() }
        tabs = []
        WebSerial.chooserForTesting = nil
        SerialDevices.shared.listForTesting = nil
        SerialDevices.shared.refresh()
        WebSerial.forgetAll(profileID: profile)
        server.stop()
        server = nil; pty = nil
    }

    /// What IOKit would report, and the notification that it changed.
    private func plug(_ devices: [SerialDevice]) {
        SerialDevices.shared.listForTesting = { devices }
        SerialDevices.shared.refresh()
    }

    private func load(_ path: String, host: String = "127.0.0.1", in existing: Tab? = nil) async throws -> Tab {
        let tab = existing ?? Tab(profileID: profile)
        if existing == nil { tabs.append(tab) }
        let url = try server.url(path, host: host)
        tab.navigate(to: url)
        try await compatibilityWait { tab.web.url == url && !tab.web.isLoading }
        return tab
    }

    /// Runs as the body of an async function in the page. WebKit runs it as a user gesture,
    /// which is what a click on a Connect button is. A hung promise fails instead of stalling CI.
    private func js(_ tab: Tab, _ body: String) async throws -> String? {
        tab.userInputAt = .now    // stands in for a click
        return try await tab.web.callAsyncJavaScript("""
            return await Promise.race([(async () => { \(body) })(),
                new Promise((_, reject) => setTimeout(() => reject(new Error('serial fixture timed out')), 20000))]);
            """, arguments: [:], in: nil, contentWorld: .page) as? String
    }

    private let connect = """
        window.port = await navigator.serial.requestPort({ filters: [{ usbVendorId: 0x10c4 }] });
        await port.open({ baudRate: 115200 });
        """

    func testOnlyAUserGestureCanAskAndFramesHaveNoSerial() async throws {
        server.pages["/eager"] = """
            <iframe srcdoc="<p>frame</p>"></iframe>
            <script>
            window.results = {};
            navigator.serial.requestPort().then(() => results.api = 'granted', error => results.api = error.name);
            // A page that skips the script and calls the bridge itself gets no further.
            const bridge = webkit.messageHandlers.\(WebSerial.messageName);
            bridge.postMessage({ op: 'request', filters: [] }).then(reply => results.raw = reply.error ? reply.error[0] : 'granted');
            bridge.postMessage({ op: 'open', id: 'not-granted', options: { baudRate: 9600 } })
              .then(reply => results.open = reply.error ? reply.error[0] : 'opened');
            dispatchEvent(new Event('\(WebSerial.gestureEvent)'));
            bridge.postMessage({ op: 'request', filters: [] }).then(reply => results.forged = reply.error ? reply.error[0] : 'granted');
            </script>
            """
        let tab = try await load("/eager")
        try await compatibilityWait {
            try await tab.web.evaluateJavaScript("Object.keys(window.results).length") as? Int == 4
        }
        let results = try await tab.web.evaluateJavaScript("JSON.stringify(results, Object.keys(results).sort())") as? String
        XCTAssertEqual(results, #"{"api":"SecurityError","forged":"SecurityError","open":"NetworkError","raw":"SecurityError"}"#)
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        XCTAssertTrue(WebSerial.grants(scope: scope).isEmpty, "Nothing may be granted without the user asking for it")
        let frame = try await tab.web.evaluateJavaScript("String(frames[0].navigator.serial) + ',' + ('serial' in navigator)") as? String
        XCTAssertEqual(frame, "undefined,true", "Only the main frame gets the API")
    }

    func testAnActivationWithoutInputCannotAsk() async throws {
        let tab = try await load("/serial")
        // Events the page makes are no input.
        let asked = try await tab.web.callAsyncJavaScript("""
            const box = Object.assign(document.createElement('input'), { type: 'checkbox' }), label = document.createElement('label');
            label.append(box); document.documentElement.append(label);
            box.click(); label.click();
            for (const type of ['keydown', 'pointerdown', 'click']) box.dispatchEvent(new Event(type, { bubbles: true }));
            return navigator.userActivation.isActive + ' ' + await navigator.serial.requestPort().then(() => 'granted', error => error.name);
            """, arguments: [:], in: nil, contentWorld: .page) as? String
        XCTAssertEqual(asked, "true SecurityError")
        XCTAssertNil(tab.userInputAt)
        let clicked = try await js(tab, "return navigator.serial.requestPort().then(() => 'granted', error => error.name);")
        XCTAssertEqual(clicked, "granted")
        _ = try await load("/other", in: tab)
        XCTAssertNil(tab.userInputAt, "a new document starts with no input")
    }

    func testNavigationClosesThePortAndTheGrantStaysWithItsOrigin() async throws {
        let tab = try await load("/serial")
        _ = try await js(tab, connect + "return 'open';")
        XCTAssertTrue(WebSerial.hasOpenPort(tabID: tab.id))

        // The chooser must not be needed again, and must not be offered to another origin.
        WebSerial.chooserForTesting = { _ in XCTFail("A granted port needs no chooser"); return nil }
        _ = try await load("/next", in: tab)
        XCTAssertFalse(WebSerial.hasOpenPort(tabID: tab.id), "A new document must not inherit an open port")
        let reopened = try await js(tab, """
            const ports = await navigator.serial.getPorts();
            if (ports.length !== 1) return 'ports: ' + ports.length;
            window.port = ports[0];
            await port.open({ baudRate: 9600 });
            return 'open';
            """)
        XCTAssertEqual(reopened, "open")

        // Forgetting it from Site Controls closes it under the page and takes it off the list.
        XCTAssertEqual(SiteControlModel(tab).rows.first { $0.id == .serial(0) }?.control, .toggle(true))
        SiteControl.act(.serial(0), on: tab)
        XCTAssertFalse(WebSerial.hasOpenPort(tabID: tab.id))
        XCTAssertTrue(WebSerial.grants(scope: SitePermissions.scope(for: tab)).isEmpty)
        let after = try await js(tab, """
            const read = await port.readable.getReader().read().then(() => 'data', error => error.name);
            return read + ',' + (await navigator.serial.getPorts()).length;
            """)
        XCTAssertEqual(after, "NetworkError,0")

        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        WebSerial.grant(pty.device, scope: scope)
        _ = try await load("/serial", host: "localhost", in: tab)
        let elsewhere = try await js(tab, "return String((await navigator.serial.getPorts()).length);")
        XCTAssertEqual(elsewhere, "0", "Another origin must not see this origin's port")
    }
    func testAPageBackFromHistoryOpensItsPortAgainAndHearsItLeave() async throws {
        let tab = try await load("/serial")
        _ = try await js(tab, connect + "window.gone = 0; navigator.serial.addEventListener('disconnect', () => gone++); return 'open';")
        // What leaving the page and coming back does, whether or not WebKit would have kept it.
        WebSerial.endDocument(tabID: tab.id)
        let again = try await js(tab, """
            dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true }));
            const closed = port.readable === null;
            // The old connection takes a moment to give the device back.
            for (let tries = 0; ; tries++) {
              try { await port.open({ baudRate: 9600 }); break; }
              catch (error) { if (tries > 100 || error.name === 'InvalidStateError') throw error; }
              await new Promise(done => setTimeout(done, 20));
            }
            return closed + ' ' + (port.readable !== null);
            """)
        XCTAssertEqual(again, "true true")
        plug([])
        try await compatibilityWait { try await tab.web.evaluateJavaScript("gone") as? Int == 1 }
        // Unplugged while the page was away: it hears of that when it is back.
        plug([pty.device])
        try await compatibilityWait { try await tab.web.evaluateJavaScript("port.connected") as? Bool == true }
        WebSerial.endDocument(tabID: tab.id)
        plug([])
        _ = try await js(tab, "dispatchEvent(new PageTransitionEvent('pageshow', { persisted: true })); return 'back';")
        try await compatibilityWait { try await tab.web.evaluateJavaScript("gone + ' ' + port.connected") as? String == "2 false" }
    }

    func testAByteReaderFillsThePagesOwnBuffer() async throws {
        let tab = try await load("/serial")
        let byteStreams = try await js(tab, "try { new ReadableStream({ type: 'bytes' }); return 'yes'; } catch { return 'no'; }")
        try XCTSkipUnless(byteStreams == "yes", "WebKit has byte streams from macOS 27")
        _ = try await js(tab, connect + "return 'open';")
        try await pty.send(Array("hello".utf8))
        let read = try await js(tab, """
            const reader = port.readable.getReader({ mode: 'byob' });
            let text = '';
            while (text.length < 5) text += new TextDecoder().decode((await reader.read(new Uint8Array(3))).value);
            const waiting = reader.read(new Uint8Array(3));
            await reader.cancel();
            reader.releaseLock();
            await port.close();
            return text + ' ' + (await waiting).done;
            """)
        XCTAssertEqual(read, "hello true")
    }
}
