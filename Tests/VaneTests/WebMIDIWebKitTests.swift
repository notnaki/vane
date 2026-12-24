import AppKit
import CoreMIDI
import os
import WebKit
import XCTest
@testable import vane
@testable import VaneSpaceTools
@testable import VaneDevices

/// Stands in for one page's CoreMIDI ports: records what the page sent and which inputs it
/// listens to, and plays messages into the page.
final class FakeMIDITransport: MIDITransport, @unchecked Sendable {
    struct Sent: Equatable { var data: [UInt8]; var to: Int32; var time: Double }
    private let state = OSAllocatedUnfairLock(initialState: (sent: [Sent](), listening: Set<MIDIEndpointRef>(), closed: false))
    let received: @MainActor @Sendable ([MIDIMessage]) -> Void

    init(received: @escaping @MainActor @Sendable ([MIDIMessage]) -> Void) { self.received = received }

    var sent: [Sent] { state.withLock { $0.sent } }
    var listening: Set<MIDIEndpointRef> { state.withLock { $0.listening } }
    var closed: Bool { state.withLock { $0.closed } }

    func connect(_ source: MIDIPortInfo) { state.withLock { _ = $0.listening.insert(source.endpoint) } }
    func disconnect(_ source: MIDIPortInfo) { state.withLock { _ = $0.listening.remove(source.endpoint) } }
    func send(_ message: [UInt8], to destination: MIDIPortInfo, at time: Double) {
        state.withLock { $0.sent.append(Sent(data: message, to: destination.id, time: time)) }
    }
    func close() { state.withLock { $0.closed = true } }

    @MainActor func play(_ messages: [UInt8]..., port: Int32 = 11) {
        received(messages.map { MIDIMessage(port: port, data: $0, time: MIDIClock.now) })
    }
}

/// `navigator.requestMIDIAccess` as a real page sees it, in a real tab, against fake devices.
/// The tab has no window, so an unanswered site is refused without a question; nothing here
/// shows a window or touches CoreMIDI.
@MainActor final class WebMIDIWebKitTests: XCTestCase {
    private var server: NavigationHTTPFixture!
    private var profile = UUID()
    private var tabs: [Tab] = []
    private var transports: [FakeMIDITransport] = []
    private let keys = MIDIPortInfo(id: 11, endpoint: 101, isInput: true, name: "Keys", manufacturer: "Acme", version: "3")
    private let synth = MIDIPortInfo(id: 12, endpoint: 102, isInput: false, name: "Synth", manufacturer: "Acme")

    override func setUp() async throws {
        TestEnvironment.prepare()
        _ = NSApplication.shared
        profile = UUID()
        server = try NavigationHTTPFixture()
        try await compatibilityWait { self.server.port != nil }
        plug([keys, synth])
        WebMIDI.transportForTesting = { [weak self] received in
            let transport = FakeMIDITransport(received: received)
            self?.transports.append(transport)
            return transport
        }
    }

    override func tearDown() async throws {
        tabs.forEach { $0.tearDown() }
        tabs = []
        WebMIDI.transportForTesting = nil
        plug([])
        MIDIDevices.shared.listForTesting = nil
        SitePermissions.resetAll(profileID: profile)
        server.stop()
        server = nil
        transports = []
    }

    /// What CoreMIDI would list, and the notification that it changed.
    private func plug(_ ports: [MIDIPortInfo]) {
        MIDIDevices.shared.listForTesting = { ports }
        MIDIDevices.shared.refresh()
    }

    private func load(_ path: String = "/midi", host: String = "127.0.0.1", in existing: Tab? = nil, isPrivate: Bool = false,
                      allow: [SitePermissions.Kind] = []) async throws -> Tab {
        let tab = existing ?? Tab(isPrivate: isPrivate, profileID: profile)
        if existing == nil { tabs.append(tab) }
        let url = try server.url(path, host: host)
        tab.navigate(to: url)
        try await compatibilityWait { tab.web.url == url && !tab.web.isLoading }
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        for kind in allow { SitePermissions.remember(scope: scope, type: kind, allow: true) }
        return tab
    }

    /// Runs as the body of an async function in the page. A hung promise fails instead of stalling CI.
    private func js(_ tab: Tab, _ body: String) async throws -> String? {
        try await tab.web.callAsyncJavaScript("""
            const until = async check => { while (!check()) await new Promise(resolve => setTimeout(resolve, 20)); };
            const failure = async work => { try { await work(); return 'none'; } catch (error) { return error.name; } };
            return await Promise.race([(async () => { \(body) })(),
                new Promise((_, reject) => setTimeout(() => reject(new Error('midi fixture timed out')), 20000))]);
            """, arguments: [:], in: nil, contentWorld: .page) as? String
    }

    private func access(_ options: String = "") -> String {
        """
        window.access = await navigator.requestMIDIAccess(\(options));
        [window.input] = access.inputs.values();
        [window.output] = access.outputs.values();
        window.log = [];

        """
    }

    func testOnlyAnAllowedSitesOwnPageGetsPorts() async throws {
        server.pages["/midi"] = #"<iframe srcdoc="<p>frame</p>"></iframe>"#
        let tab = try await load()
        let asked = """
            const bridge = webkit.messageHandlers.\(WebMIDI.messageName);
            const forged = await Promise.all(['request', 'events', 'listen', 'send'].map(op =>
              bridge.postMessage({ op, ids: ['x'], messages: [{ id: 'x', at: 0, data: 'kDwB' }] })));
            const state = async sysex => (await navigator.permissions.query({ name: 'midi', sysex })).state;
            return JSON.stringify([await failure(() => navigator.requestMIDIAccess()), forged[0].error[0], forged[1].value, forged[2] ?? null, forged[3] ?? null,
              await state(false), await state(true), String(frames[0].navigator.requestMIDIAccess)]);
            """
        let refused = try await js(tab, asked)
        XCTAssertEqual(refused, #"["NotAllowedError","NotAllowedError",null,null,null,"prompt","prompt","undefined"]"#)
        XCTAssertTrue(transports.isEmpty)

        _ = try await load(in: tab, allow: [.midi])
        let allowed = try await js(tab, access() + """
            const state = async sysex => (await navigator.permissions.query({ name: 'midi', sysex })).state;
            window.id = output.id;
            return JSON.stringify([String(access), access.sysexEnabled, access.inputs.size, access.outputs.get(output.id) === output,
              input.name, input.manufacturer, input.version, input.type, input.state, input.connection, String(input), String(output),
              await failure(() => new MIDIAccess()), await state(false), await state(true),
              await failure(() => navigator.requestMIDIAccess({ sysex: true }))]);
            """)
        XCTAssertEqual(allowed, #"["[object MIDIAccess]",false,1,true,"Keys","Acme","3","input","connected","closed","[object MIDIInput]","[object MIDIOutput]","TypeError","granted","prompt","NotAllowedError"]"#)
        XCTAssertTrue(transports.isEmpty, "Nothing is opened until the page uses a port")

        let id = try await js(tab, "return id;")
        _ = try await load(host: "localhost", in: tab)
        let elsewhere = try await js(tab, "return await failure(() => navigator.requestMIDIAccess());")
        XCTAssertEqual(elsewhere, "NotAllowedError", "Another origin has its own answer")
        _ = try await load(host: "localhost", in: tab, allow: [.midi])
        let other = try await js(tab, access() + "return output.id;")
        XCTAssertNotEqual(id, other, "and its own names for the ports")
        _ = try await load(in: tab)
        let again = try await js(tab, access() + "return output.id;")
        XCTAssertEqual(id, again, "which stay the same for a site to remember")
    }

    func testMessagesGoOutWholeInOrderAndNeverEarly() async throws {
        let tab = try await load(allow: [.midi])
        let errors = try await js(tab, access() + """
            const tries = [[[0x90, 60]], [[60, 1]], [[0xF0, 1, 0xF7]], [[0xF7]], [[0xF4]], [[0x90, 60, 0x80]], [[0x100]], ['90'], [[0x90, 60, 1], NaN], []];
            return (await Promise.all(tries.map(args => failure(() => output.send(...args))))).join();
            """)
        XCTAssertEqual(errors, "TypeError,TypeError,NotAllowedError" + String(repeating: ",TypeError", count: 7))
        let before = MIDIClock.now
        _ = try await js(tab, """
            output.send([0x90, 60, 0xF8, 1]);
            output.send(new Uint8Array([0xC0, 5, 0xF6]), performance.now() + 100);
            output.send([0x90, 61, 1], performance.now() + 600000);
            output.send([0x80, 61, 1], performance.now() + 600000);
            output.send([0x80, 62, 1], performance.now() + 500000);
            for (let i = 0; i < 60; i++) output.send([0xB0, 1, i]);
            // Straight to the bridge, past the page script's own checks.
            const send = (id, data) => webkit.messageHandlers.\(WebMIDI.messageName).postMessage({ op: 'send', messages: [{ id, at: 0, data: new Uint8Array(data).toBase64() }] });
            for (const data of [[0xF0, 1, 0xF7], [0x90, 1], [1, 2, 3], [0xF9]]) await send(output.id, data);
            await send(input.id, [0x90, 1, 1]);
            return 'sent';
            """)
        let transport = try XCTUnwrap(transports.first)
        XCTAssertEqual(transport.sent.map(\.data), [[0xF8], [0x90, 60, 1], [0xC0, 5], [0xF6]] + (0..<60).map { [0xB0, 1, $0] },
                       "Forged ones and ones for much later never get there")
        XCTAssertEqual(Set(transport.sent.map(\.to)), [12])
        XCTAssertGreaterThanOrEqual(transport.sent[2].time, before + 99)

        _ = try await load("/next", in: tab)
        XCTAssertTrue(transport.closed, "A new document must not inherit an open port")
        XCTAssertFalse(WebMIDI.isConnected(tabID: tab.id))
        XCTAssertEqual(transport.sent.suffix(2).map(\.data), [[0x80, 62, 1], [0x80, 61, 1]], "What ends a note still goes, in its order")
        XCTAssertFalse(transport.sent.contains { $0.data == [0x90, 61, 1] }, "and what would start one does not")
    }

    func testMessagesComeInAndDevicesComeAndGo() async throws {
        let tab = try await load(allow: [.midi])
        _ = try await js(tab, access() + """
            access.onstatechange = event => log.push([event.port.name, event.port.state, event.port.connection].join(' '));
            input.onmidimessage = event => log.push([...event.data].join(' ') + ' ' + (event.timeStamp <= performance.now()));
            await input.open();
            return 'open';
            """)
        try await compatibilityWait { self.transports.first?.listening == [101] }
        let transport = try XCTUnwrap(transports.first)
        transport.play([0x90, 60, 1], [0x80, 60, 1])
        transport.play([0xF0, 1, 0xF7], [0xFE])
        let arrived = try await js(tab, "await until(() => log.length > 3); return log.splice(0).join();")
        XCTAssertEqual(arrived, "Keys connected open,144 60 1 true,128 60 1 true,254 true", "No system exclusive message without its own answer")

        plug([synth, MIDIPortInfo(id: 13, endpoint: 103, isInput: true, name: "Pad")])
        XCTAssertEqual(transport.listening, [])
        let gone = try await js(tab, "await until(() => log.length > 1); return log.splice(0).join() + ' ' + access.inputs.has(input.id);")
        XCTAssertEqual(gone, "Keys disconnected pending,Pad connected closed false")
        plug([MIDIPortInfo(id: 11, endpoint: 201, isInput: true, name: "Keys"), synth])
        let back = try await js(tab, """
            await until(() => log.length > 1);
            return log.splice(0).sort().join() + ' ' + (access.inputs.get(input.id) === input);
            """)
        XCTAssertEqual(back, "Keys connected open,Pad disconnected closed true", "The same port, open again by itself")
        try await compatibilityWait { transport.listening == [201] }
        _ = try await js(tab, "await input.close(); return 'closed';")
        try await compatibilityWait { transport.listening == [] }
    }

    func testSystemExclusiveAndTakingAnAnswerBack() async throws {
        let tab = try await load(allow: [.midiSysex])
        _ = try await js(tab, access("{ sysex: true }") + """
            input.onmidimessage = event => log.push([...event.data].join(' '));
            await input.open();
            output.send([0xF0, 1, 0xF7]);
            return 'open';
            """)
        try await compatibilityWait { self.transports.first?.sent.count == 1 }
        let transport = try XCTUnwrap(transports.first)
        XCTAssertEqual(transport.sent.first?.data, [0xF0, 1, 0xF7])
        transport.play([0xF0, 2, 0xF7])
        let arrived = try await js(tab, "await until(() => log.length); return log.splice(0).join();")
        XCTAssertEqual(arrived, "240 2 247")

        // Only the stronger answer goes: notes still pass, both ways.
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        SitePermissions.remember(scope: scope, type: .midi, allow: true)
        _ = try await js(tab, "for (const data of [[0xF0, 5, 0xF7], [0x90, 63, 1]]) output.send(data, performance.now() + 2000); return 'sent';")
        SiteControl.set(.midiSysex, to: false, on: tab)
        transport.play([0xF0, 3, 0xF7], [0xFE])
        _ = try await js(tab, "output.send([0xF0, 4, 0xF7]); output.send([0x90, 60, 1]); return 'sent';")
        let left = try await js(tab, "await until(() => log.length); return log.splice(0).join();")
        XCTAssertEqual(left, "254")
        try await compatibilityWait { transport.sent.count == 3 }
        XCTAssertEqual(transport.sent.dropFirst().map(\.data), [[0x90, 60, 1], [0x90, 63, 1]], "Nor does one put off before the Block")

        let rows = SiteControlModel(tab).rows
        XCTAssertEqual(rows.first { $0.id == .midi }?.control, .permission(true))
        XCTAssertEqual(rows.first { $0.id == .midiSysex }?.control, .permission(false))
        SiteControl.act(.midi, on: tab)
        XCTAssertEqual(SitePermissions.effective(scope: scope, type: .midi), false)
        XCTAssertTrue(transport.closed, "Blocking closes the ports at once")
        _ = try await js(tab, "output.send([0x90, 62, 1]); return 'sent';")
        XCTAssertEqual(transports.count, 1)
    }

    func testAPrivateTabsAnswerAndNamesGoWithTheTab() async throws {
        let tab = try await load(isPrivate: true, allow: [.midi])
        let id = try await js(tab, access() + "output.send([0x90, 60, 1]); await 0; return output.id;")
        try await compatibilityWait { self.transports.first?.sent.count == 1 }
        let regular = try await load()
        let unshared = try await js(regular, "return await failure(() => navigator.requestMIDIAccess());")
        XCTAssertEqual(unshared, "NotAllowedError")
        _ = try await load(in: regular, allow: [.midi])
        let other = try await js(regular, access() + "return output.id;")
        XCTAssertNotEqual(id, other)
        let scope = try XCTUnwrap(SitePermissions.scope(for: tab))
        tab.tearDown()
        tabs.removeAll { $0 === tab }
        XCTAssertTrue(try XCTUnwrap(transports.first).closed)
        XCTAssertNil(SitePermissions.effective(scope: scope, type: .midi))
    }

    func testTheTwoAnswersGoTogether() throws {
        let scope = try XCTUnwrap(SitePermissions.Scope(url: URL(string: "https://midi.example"), profileID: profile))
        func answers() -> [Bool?] { [SitePermissions.Kind.midi, .midiSysex].map { SitePermissions.effective(scope: scope, type: $0) } }
        SitePermissions.set(scope: scope, type: .midiSysex, answer: true)
        XCTAssertEqual(answers(), [true, true], "Whoever may reprogram a device may use it")
        SitePermissions.set(scope: scope, type: .midi, answer: false)
        XCTAssertEqual(answers(), [false, false])
        SitePermissions.set(scope: scope, type: .midi, answer: nil)
        XCTAssertEqual(answers(), [nil, nil], "An old Allow does not come back")
        SitePermissions.set(scope: scope, type: .midi, answer: true)
        XCTAssertEqual(answers(), [true, nil])
    }

    func testStreamsAreCutIntoWholeMessages() {
        var stream = MIDIStream()
        let packets: [[UInt8]] = [[0xF0, 1], [2, 0xF8, 3], [0xF7, 0x90, 1], [2, 5, 0xF0, 1, 0x80, 1, 1], [0xF5, 1, 0xF6]]
        XCTAssertEqual(packets.map { stream.add($0) },
                       [[], [[0xF8]], [[0xF0, 1, 2, 3, 0xF7]], [[0x90, 1, 2], [0x80, 1, 1]], [[0xF6]]],
                       "Stray data, reserved bytes and a message cut off by the next are dropped")
        let whole: [[UInt8]] = [[], [0xF0, 0xF7], [0xFF], [0x90, 0xFE, 1, 2]]
        XCTAssertTrue(whole.allSatisfy { MIDIStream.split($0) != nil })
        let broken: [[UInt8]] = [[0xF0], [0x90, 1, 2, 3], [0xF7], [0xFD], [0xF0, 0x80, 0xF7]]
        XCTAssertTrue(broken.allSatisfy { MIDIStream.split($0) == nil })
    }
}
