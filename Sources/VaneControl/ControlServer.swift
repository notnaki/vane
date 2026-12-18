import AppKit
import vane

/// Lets agents drive Vane from the shell through `Contents/Helpers/vane`. See docs/CLI.md.
///
/// The listener exists only while it is allowed: always for a copy with its own data
/// directory (`VANE_DATA_DIR`, which holds nothing of the user's), and otherwise only while
/// Settings ▸ Advanced ▸ "Allow agents to control Vane" is on. Off means no socket file at all.
/// The control pill's Stop closes every connection and keeps the door shut until the next
/// launch or until the switch is turned off and on again.
@MainActor package enum ControlServer {
    package static let allowKey = "allowAgentControl"
    private static var listener: ControlListener?
    private static var stopped = false
    private static let pill = UUID()

    /// A copy pointed at its own data directory always listens.
    package static var isolated: Bool { Store.overrideDirectory != nil }
    package static var allowed: Bool { UserDefaults.vane.bool(forKey: allowKey) }
    package static var isListening: Bool { listener != nil }
    package static var socketURL: URL { Store.directory.appendingPathComponent(ControlSocket.name) }

    /// The Settings switch. Turning it on again is also what lifts a Stop.
    package static func setAllowed(_ on: Bool) {
        UserDefaults.vane.set(on, forKey: allowKey)
        if !on { stopped = false }
        apply()
    }

    /// Starts or ends the listener to match the switch. Called at launch and by the switch.
    package static func apply() {
        guard (isolated || allowed) && !stopped else {
            listener?.cancel()
            listener = nil
            // A crash leaves the file behind; off means no socket file at all.
            ControlListener.removeStaleSocket(at: socketURL.path)
            return
        }
        guard listener == nil else { return }
        do {
            listener = try ControlListener(path: socketURL.path) { line in await handle(line) }
        } catch {
            NSLog("Vane control: could not listen at %@: %@", socketURL.path, String(describing: error))
        }
    }

    /// The pill's Stop: every connection closes and no new one is taken.
    package static func stop() {
        stopped = true
        apply()
        Toasts.show("Agent control stopped", icon: .symbol("hand.raised"), id: pill)
    }

    static func handle(_ line: Data) async -> Data {
        let request: ControlRequest
        do { request = try ControlRequest.parse(line) } catch {
            return ControlReply.line(id: 0, error: error as? ControlError ?? .bad("unreadable request"))
        }
        // A line read just before Stop is not run after it.
        guard listener != nil else {
            return ControlReply.line(id: request.id, error: .refused("agent control was stopped"))
        }
        guard let method = ControlMethods.find(request.method) else {
            return ControlReply.line(id: request.id, error: ControlError("unknown_method",
                "no method \(request.method); `vane methods` lists them"))
        }
        do {
            let result = try await method.run(request)
            if method.mutates, listener != nil { showPill() }
            return ControlReply.line(id: request.id, result: result)
        } catch let error as ControlError {
            return ControlReply.line(id: request.id, error: error)
        } catch {
            return ControlReply.line(id: request.id, error: ControlError("failed", error.localizedDescription))
        }
    }

    /// "Agent is controlling Vane · Stop", in the front browser window. Each mutating
    /// request re-puts the same pill, so it stays while an agent works and goes on its own
    /// clock once it stops; reads never show it.
    private static func showPill() {
        Toasts.show("Agent is controlling Vane", icon: .symbol("cursorarrow.motionlines"),
                    action: ("Stop", { ControlServer.stop() }), in: Windows.main, id: pill)
    }
}

/// The socket itself: accepts, reads lines, hands each to `handle` and writes the reply.
/// Every socket and connection is touched only on `queue`.
final class ControlListener: @unchecked Sendable {
    static let maxConnections = 8
    static let idleSeconds = 60

    private let queue = DispatchQueue(label: "vane.control")
    /// What clients connect to, and the socket itself when that is somewhere else.
    private let path: String
    private let socketPath: String
    private let fd: Int32
    private var source: DispatchSourceRead?
    private var connections: [Int32: Connection] = [:]
    private let handle: @Sendable (Data) async -> Data

    init(path: String, handle: @escaping @Sendable (Data) async -> Data) throws {
        self.path = path
        self.handle = handle
        chmod((path as NSString).deletingLastPathComponent, 0o700)
        Self.removeStaleSocket(at: path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        self.fd = fd
        // App Sandbox lets Vane bind a socket only inside its own container. The real data
        // directory is in there; a VANE_DATA_DIR copy's (under ~/Downloads) is not, so its
        // socket goes in the container's tmp and the data directory gets a link to it, which
        // `connect` follows. Unsandboxed builds bind in place.
        var socketPath = path
        if Self.withAddress(path, { bind(fd, $0, $1) }) != 0 {
            guard errno == EPERM else { close(fd); throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            socketPath = NSTemporaryDirectory() + "VaneControl-\(getpid()).sock"
            unlink(socketPath)
            guard Self.withAddress(socketPath, { bind(fd, $0, $1) }) == 0,
                  symlink(socketPath, path) == 0 else {
                let error = POSIXError(.init(rawValue: errno) ?? .EIO)
                close(fd)
                unlink(socketPath)
                throw error
            }
        }
        self.socketPath = socketPath
        guard chmod(socketPath, 0o600) == 0, listen(fd, 16) == 0 else {
            let error = POSIXError(.init(rawValue: errno) ?? .EIO)
            close(fd)
            unlink(socketPath)
            unlink(path)
            throw error
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.accept() }
        source.resume()
        self.source = source
    }

    func cancel() {
        queue.sync {
            source?.cancel()
            source = nil
            for connection in connections.values { connection.close() }
            connections.removeAll()
            close(fd)
            unlink(path)
            if socketPath != path { unlink(socketPath) }
        }
    }

    /// Only a socket, or a link this listener left to one: never a file someone else put there.
    static func removeStaleSocket(at path: String) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        let link = info.st_mode & S_IFMT == S_IFLNK
            && ((try? FileManager.default.destinationOfSymbolicLink(atPath: path)) as NSString?)?
                .lastPathComponent.hasPrefix("VaneControl-") == true
        if info.st_mode & S_IFMT == S_IFSOCK || link { unlink(path) }
    }

    /// `sun_path` holds 104 bytes, and a sandboxed Vane's data directory sits deep in its
    /// container. A longer path is bound by its name from inside the directory.
    /// ponytail: chdir is process-wide; it is changed and put back within one call on the
    /// main thread, and Vane opens nothing by relative path. bindat/connectat are private API.
    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let fits = path.utf8.count < capacity
        let name = fits ? path : (path as NSString).lastPathComponent
        var previous: String?
        if !fits {
            previous = FileManager.default.currentDirectoryPath
            chdir((path as NSString).deletingLastPathComponent)
        }
        defer { if let previous { chdir(previous) } }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            let bytes = Array(name.utf8.prefix(capacity - 1)) + [0]
            buffer.copyBytes(from: bytes)
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }

    private func accept() {
        while true {
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else { return }
            guard let uid = ControlPeer.uid(of: client), ControlPeer.allowed(uid: uid),
                  connections.count < Self.maxConnections else {
                close(client)
                continue
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            // A client that stops reading must not hold the queue every connection shares.
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            let connection = Connection(fd: client, queue: queue, owner: self)
            connections[client] = connection
            connection.start()
        }
    }

    fileprivate func closed(_ connection: Connection) { connections[connection.fd] = nil }

    fileprivate func respond(to line: Data, on connection: Connection) {
        let handle = handle
        Task {
            let reply = await handle(line)
            self.queue.async { connection.finish(reply) }
        }
    }

    fileprivate final class Connection: @unchecked Sendable {
        let fd: Int32
        private let queue: DispatchQueue
        private weak var owner: ControlListener?
        private var source: DispatchSourceRead?
        private var timer: DispatchSourceTimer?
        private var buffer = Data()
        private var inFlight = 0
        private var open = true

        init(fd: Int32, queue: DispatchQueue, owner: ControlListener) {
            self.fd = fd; self.queue = queue; self.owner = owner
        }

        func start() {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.read() }
            source.resume()
            self.source = source
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                // Idle means nothing asked and nothing owed: a long `wait` is not idle.
                if inFlight == 0 { close() } else { touch() }
            }
            timer.resume()
            self.timer = timer
            touch()
        }

        private func touch() { timer?.schedule(deadline: .now() + .seconds(ControlListener.idleSeconds)) }

        private func read() {
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let count = Darwin.read(fd, &chunk, chunk.count)
            guard count > 0 else {
                if count == 0 || (errno != EAGAIN && errno != EINTR) { close() }
                return
            }
            touch()
            buffer.append(contentsOf: chunk[0..<count])
            while open {
                let newline = buffer.firstIndex(of: 0x0A)
                let length = (newline ?? buffer.endIndex) - buffer.startIndex
                // A line past the cap ends the connection, whether or not its end has arrived.
                guard length <= ControlRequest.maxLine else {
                    write(ControlReply.line(id: 0, error: .bad("request is longer than 1 MB")))
                    close()
                    return
                }
                guard let newline else { return }
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[buffer.index(after: newline)...])
                guard !line.isEmpty else { continue }
                inFlight += 1
                owner?.respond(to: Data(line), on: self)
            }
        }

        func finish(_ reply: Data) {
            inFlight -= 1
            touch()
            write(reply)
        }

        private func write(_ data: Data) {
            guard open else { return }
            // The socket is non-blocking for reads; wait out a full send buffer here.
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
            defer { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) }
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let sent = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if sent <= 0 { if errno == EINTR { continue }; close(); return }
                    offset += sent
                }
            }
        }

        func close() {
            guard open else { return }
            open = false
            source?.cancel()
            timer?.cancel()
            Darwin.close(fd)
            owner?.closed(self)
        }
    }
}
