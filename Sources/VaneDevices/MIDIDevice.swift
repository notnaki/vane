import CoreAudio
import CoreMIDI
import Foundation
import Synchronization

/// The native half of Web MIDI: which MIDI ports this Mac has, and one page's connection to
/// them. Nothing here knows about pages, origins or permissions; see WebMIDI.swift for those.

/// What a page is told when something fails: a DOMException name (or `TypeError`) and text.
struct MIDIError: Error, Equatable, Sendable {
    let name: String
    let message: String

    static let denied = MIDIError(name: "NotAllowedError", message: "Permission to use Web MIDI API was not granted.")
    static let unavailable = MIDIError(name: "InvalidStateError", message: "Platform dependent initialization failed.")
}

/// One CoreMIDI source (a page's input) or destination (its output).
struct MIDIPortInfo: Equatable, Sendable {
    /// CoreMIDI's own id: the same after a replug or a restart, while `endpoint` is not.
    let id: Int32
    let endpoint: MIDIEndpointRef
    let isInput: Bool
    var name = ""
    var manufacturer = ""
    var version = ""
}

/// One whole message and when it arrived, in `MIDIClock` milliseconds.
struct MIDIMessage: Equatable, Sendable {
    let port: Int32
    let data: [UInt8]
    let time: Double
}

/// CoreMIDI's clock in milliseconds. `performance.now()` runs on the same one, from another start.
enum MIDIClock {
    static func ms(_ time: MIDITimeStamp) -> Double { Double(AudioConvertHostTimeToNanos(time)) / 1e6 }
    static var now: Double { ms(AudioGetCurrentHostTime()) }
}

/// Cuts bytes into whole messages. A system exclusive message can span any number of
/// packets, and a real-time byte (the clock, say) can sit in the middle of any other message.
struct MIDIStream {
    /// Past this an unfinished system exclusive message is given up: its end was lost.
    static let maxMessage = 10 << 20
    private var message: [UInt8] = []

    /// How long a message with this status byte is. 0 for system exclusive, which says so
    /// itself, and for the bytes no message starts with.
    static func length(_ status: UInt8) -> Int {
        switch status {
        case 0x80..<0xC0, 0xE0..<0xF0, 0xF2: 3
        case 0xC0..<0xE0, 0xF1, 0xF3: 2
        case 0xF6, 0xF8, 0xFA...0xFC, 0xFE, 0xFF: 1
        default: 0
        }
    }

    mutating func add(_ bytes: some Sequence<UInt8>) -> [[UInt8]] {
        var out: [[UInt8]] = []
        for byte in bytes {
            if byte >= 0xF8 {
                if Self.length(byte) == 1 { out.append([byte]) }
                continue
            }
            if byte < 0x80 || (byte == 0xF7 && message.first == 0xF0) {
                // Data with no message to belong to is dropped.
                guard !message.isEmpty, message.count < Self.maxMessage else { message = []; continue }
                message.append(byte)
            } else {
                // A new message; an unfinished one before it is lost.
                message = byte == 0xF0 || Self.length(byte) > 0 ? [byte] : []
            }
            guard let status = message.first, byte == 0xF7 || message.count == Self.length(status) else { continue }
            out.append(message)
            message = []
        }
        return out
    }

    /// The messages a page sent in one go, or nil unless they are all whole and nothing is
    /// left over. The page script says what is wrong; this is what decides.
    static func split(_ bytes: [UInt8]) -> [[UInt8]]? {
        var stream = MIDIStream()
        let messages = stream.add(bytes)
        return messages.reduce(0) { $0 + $1.count } == bytes.count ? messages : nil
    }
}

/// One page's way to the ports it opened. Tests stand in for it.
protocol MIDITransport: AnyObject, Sendable {
    func connect(_ source: MIDIPortInfo)
    func disconnect(_ source: MIDIPortInfo)
    /// `time` is `MIDIClock`'s; CoreMIDI holds a message until then.
    func send(_ message: [UInt8], to destination: MIDIPortInfo, at time: Double)
    func close()
}

/// The ports CoreMIDI has now. Its client is made when the first page is allowed in and kept:
/// CoreMIDI can refuse a new one to an app that disposed of its last.
@MainActor final class MIDIDevices {
    static let shared = MIDIDevices()
    /// CoreMIDI talks to another process, and its first answer takes over half a second.
    // ponytail: one queue for every page, so a very long message from one delays the others.
    nonisolated static let queue = DispatchQueue(label: "vane.midi", qos: .userInteractive)

    private(set) var ports: [MIDIPortInfo] = []
    private(set) var client: MIDIClientRef?
    var onChange: () -> Void = {}
    private var starting: Task<(client: MIDIClientRef, ports: [MIDIPortInfo])?, Never>?

    #if DEBUG
    /// What CoreMIDI would list. While it is set CoreMIDI is never asked.
    var listForTesting: (() -> [MIDIPortInfo])?
    #endif

    /// False when CoreMIDI cannot be reached; the next page to ask tries again.
    func start() async -> Bool {
        #if DEBUG
        if let listForTesting { ports = listForTesting(); return true }
        #endif
        if client != nil { return true }
        let task = starting ?? Task { await Self.connect() }
        starting = task
        let found = await task.value
        // Someone else waiting on the same task may have been here first.
        if client == nil, let found { client = found.client; ports = found.ports }
        starting = nil
        return client != nil
    }

    func refresh() {
        #if DEBUG
        if let listForTesting { changed(listForTesting()); return }
        #endif
        Self.queue.async {
            let ports = Self.list()
            DispatchQueue.main.async { MainActor.assumeIsolated { Self.shared.changed(ports) } }
        }
    }

    private func changed(_ found: [MIDIPortInfo]) {
        guard found != ports else { return }
        ports = found
        onChange()
    }

    nonisolated private static func connect() async -> (client: MIDIClientRef, ports: [MIDIPortInfo])? {
        await withCheckedContinuation { done in
            queue.async {
                var client = MIDIClientRef()
                let status = MIDIClientCreateWithBlock("Vane" as CFString, &client) { note in
                    // Sent last, after the notice of each thing that came, went or was renamed.
                    guard note.pointee.messageID == .msgSetupChanged else { return }
                    DispatchQueue.main.async { MainActor.assumeIsolated { shared.refresh() } }
                }
                done.resume(returning: status == noErr ? (client: client, ports: list()) : nil)
            }
        }
    }

    nonisolated private static func list() -> [MIDIPortInfo] {
        let sources = (0..<MIDIGetNumberOfSources()).map { (MIDIGetSource($0), true) }
        let destinations = (0..<MIDIGetNumberOfDestinations()).map { (MIDIGetDestination($0), false) }
        return (sources + destinations).compactMap { endpoint, isInput in
            func text(_ property: CFString) -> String {
                var value: Unmanaged<CFString>?
                guard MIDIObjectGetStringProperty(endpoint, property, &value) == noErr else { return "" }
                return value?.takeRetainedValue() as String? ?? ""
            }
            func number(_ property: CFString) -> Int32? {
                var value: Int32 = 0
                return MIDIObjectGetIntegerProperty(endpoint, property, &value) == noErr ? value : nil
            }
            // Gone since it was counted, or never given an id.
            guard endpoint != 0, let id = number(kMIDIPropertyUniqueID), id != 0 else { return nil }
            return MIDIPortInfo(id: id, endpoint: endpoint, isInput: isInput, name: text(kMIDIPropertyDisplayName),
                                manufacturer: text(kMIDIPropertyManufacturer),
                                version: number(kMIDIPropertyDriverVersion).map { String($0) } ?? "")
        }
    }
}

/// The real transport: one CoreMIDI input port and one output port, made and used on `MIDIDevices.queue`.
final class MIDIConnection: MIDITransport {
    private struct Inbox {
        var streams: [Int32: MIDIStream] = [:]
        var messages: [MIDIMessage] = []
    }
    private let inbox = Mutex(Inbox())
    private let ports = Mutex((input: MIDIPortRef(), output: MIDIPortRef()))
    private let received: @MainActor @Sendable ([MIDIMessage]) -> Void

    /// `received` gets everything that arrived since the last call, in order, at most once per
    /// turn of the main queue.
    init(client: MIDIClientRef, received: @escaping @MainActor @Sendable ([MIDIMessage]) -> Void) {
        self.received = received
        MIDIDevices.queue.async { [self] in
            ports.withLock { ports in
                MIDIOutputPortCreate(client, "Vane" as CFString, &ports.output)
                MIDIInputPortCreateWithBlock(client, "Vane" as CFString, &ports.input) { [weak self] list, source in
                    self?.receive(list, from: Int32(truncatingIfNeeded: Int(bitPattern: source)))
                }
            }
        }
    }

    /// On CoreMIDI's own thread.
    private func receive(_ list: UnsafePointer<MIDIPacketList>, from port: Int32) {
        let now = MIDIClock.now
        let first = inbox.withLock { inbox in
            let waiting = !inbox.messages.isEmpty
            for packet in list.unsafeSequence() {
                // A packet starts with its time, on any 4-byte boundary. Some drivers leave it at 0.
                let stamp = UnsafeRawPointer(packet).loadUnaligned(as: MIDITimeStamp.self)
                let time = stamp == 0 ? now : min(now, MIDIClock.ms(stamp))
                for data in inbox.streams[port, default: MIDIStream()].add(packet.bytes()) {
                    inbox.messages.append(MIDIMessage(port: port, data: data, time: time))
                }
            }
            return !waiting && !inbox.messages.isEmpty
        }
        guard first else { return }
        DispatchQueue.main.async { [self] in
            let messages = inbox.withLock { inbox in
                defer { inbox.messages = [] }
                return inbox.messages
            }
            MainActor.assumeIsolated { received(messages) }
        }
    }

    func connect(_ source: MIDIPortInfo) {
        MIDIDevices.queue.async { [self] in
            // The start of a message cut off earlier must not run into this connection's first.
            inbox.withLock { $0.streams[source.id] = nil }
            _ = ports.withLock { MIDIPortConnectSource($0.input, source.endpoint, UnsafeMutableRawPointer(bitPattern: Int(source.id))) }
        }
    }

    func disconnect(_ source: MIDIPortInfo) {
        MIDIDevices.queue.async { [self] in _ = ports.withLock { MIDIPortDisconnectSource($0.input, source.endpoint) } }
    }

    func send(_ message: [UInt8], to destination: MIDIPortInfo, at time: Double) {
        MIDIDevices.queue.async { [self] in
            let output = ports.withLock { $0.output }
            let stamp = AudioConvertNanosToHostTime(UInt64(max(0, time) * 1e6))
            // A packet's length is 16 bits; a longer message goes as several, in order.
            let most = 32768
            for start in stride(from: 0, to: message.count, by: most) {
                let part = message[start..<min(start + most, message.count)]
                let size = MemoryLayout<MIDIPacketList>.size + part.count
                withUnsafeTemporaryAllocation(byteCount: size, alignment: MemoryLayout<MIDIPacketList>.alignment) { raw in
                    let list = raw.baseAddress!.assumingMemoryBound(to: MIDIPacketList.self)
                    part.withUnsafeBufferPointer { bytes in
                        _ = MIDIPacketListAdd(list, size, MIDIPacketListInit(list), stamp, bytes.count, bytes.baseAddress!)
                    }
                    MIDISend(output, destination.endpoint, list)
                }
            }
        }
    }

    /// Messages already sent still go out, the ones CoreMIDI is holding for their time too.
    func close() {
        MIDIDevices.queue.async { [self] in
            ports.withLock { ports in
                MIDIPortDispose(ports.input)
                MIDIPortDispose(ports.output)
                ports = (0, 0)
            }
        }
    }
}
