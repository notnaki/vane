import AppKit
import os
import vane

/// Lets agents drive Vane from the shell through `Contents/Helpers/vane`. See docs/CLI.md.
///
/// The listener exists only while it is allowed: always for a copy with its own data
/// directory (`VANE_DATA_DIR`, which holds nothing of the user's), and otherwise only while
/// Settings ▸ Advanced ▸ "Allow agents to control Vane" is on. Off means no socket file at all.
/// The control pill's Stop closes every connection and keeps the door shut until the next
/// launch or until the switch is turned off and on again.
@MainActor package enum ControlServer {
    /// Where the socket lives: in the data directory, beside everything else of that instance.
    nonisolated package static let socketName = "VaneControl.sock"
    /// An empty file beside the socket's place after Stop, until control is allowed again: what
    /// tells the client that a person ended this, not that no Vane is there (`CLI.stoppedName`).
    nonisolated package static let stoppedName = "VaneControl.stopped"
    private static var stoppedURL: URL { Store.directory.appendingPathComponent(stoppedName) }
    private static var listener: ControlListener?
    /// Only a copy with its own data directory: Stop there holds until the next launch.
    private static var stopped = false

    /// Ends the listener when the switch's preference is cleared by something other than the switch.
    private static let preferenceWatch = PreferenceWatch()

    /// A copy pointed at its own data directory always listens. One pointed at a Vane's real
    /// data, a folder in it or a folder around it is not such a copy: it needs the switch.
    package static var isolated: Bool {
        guard Store.overrideDirectory != nil else { return false }
        let directory = Store.directory.path
        return !realDirectories.contains { overlaps(directory, $0) }
    }

    /// Where a Vane keeps its data without `VANE_DATA_DIR`: this build's own, the sandboxed
    /// app's and an unsandboxed build's (as `CLI.socketDirectories`).
    private static let realDirectories: [String] = {
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return [FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path + "/Vane",
                home + "/Library/Containers/io.github.notnaki.vane/Data/Library/Application Support/Vane",
                home + "/Library/Application Support/Vane"]
    }()

    /// Whether two folders are the same one, or one holds the other, however each is spelled.
    nonisolated static func overlaps(_ a: String, _ b: String) -> Bool {
        let a = lineage(a), b = lineage(b)
        return a.contains { !$0.isDisjoint(with: b[0]) } || b.contains { !$0.isDisjoint(with: a[0]) }
    }

    /// The folder and each one above it, links resolved: its path without case (all there is
    /// for one that doesn't exist) and its file identity.
    private nonisolated static func lineage(_ path: String) -> [Set<String>] {
        var at = (path as NSString).standardizingPath
        if let real = realpath(path, nil) {
            at = String(cString: real)
            free(real)
        }
        var folders: [Set<String>] = []
        while true {
            var names: Set<String> = [at.lowercased()]
            var info = stat()
            if stat(at, &info) == 0 { names.insert("\(info.st_dev):\(info.st_ino)") }
            folders.append(names)
            let parent = (at as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == at { return folders }
            at = parent
        }
    }
    package static var allowed: Bool { ControlHooks.agentControlOn }
    package static var isListening: Bool { listener != nil }
    package static var socketURL: URL { Store.directory.appendingPathComponent(socketName) }

    package static func install() {
        ControlHooks.setAgentControl = setAllowed
        AgentControlActivity.shared.stop = stop
        ControlHooks.tabClosed = { ControlUploads.forget(tab: $0); PageDriver.forget(tab: $0); ControlRecorder.cancel(tab: $0); PageDriver.forgetNetwork(tab: $0) }
        ControlUploads.removeLeftovers()
        ControlRecorder.removeLeftovers()
        _ = preferenceWatch
    }

    fileprivate static func preferenceChanged() { if listener != nil { apply() } }

    /// The Settings switch.
    package static func setAllowed(_ on: Bool) {
        SecurityOptIn.set(ControlHooks.allowKey, on: on)
        apply()
    }

    /// Starts or ends the listener to match the switch. Called at launch and by the switch.
    package static func apply() {
        guard (isolated || allowed) && !stopped else {
            listener?.cancel()
            listener = nil
            // Nothing an agent started keeps watching once control is off.
            ControlEvents.stop()
            ControlRecorder.cancel()
            // A crash leaves the file behind; off means no socket file at all.
            ControlListener.removeStaleSocket(at: socketURL.path)
            return
        }
        guard listener == nil else { return }
        try? FileManager.default.removeItem(at: stoppedURL)
        do {
            listener = try ControlListener(path: socketURL.path) { line, files in await handle(line, files: files) }
        } catch {
            NSLog("Vane control: could not listen at %@: %@", socketURL.path, String(describing: error))
        }
    }

    /// The pill's Stop: every connection closes, every request still running is cancelled
    /// and no new one is taken. In the real data directory it turns the switch off, so
    /// Settings shows what is true; an isolated copy stays stopped until it is relaunched.
    package static func stop() {
        // Before the connections close: a client whose answer never comes looks for it.
        FileManager.default.createFile(atPath: stoppedURL.path, contents: nil)
        if isolated { stopped = true } else { SecurityOptIn.set(ControlHooks.allowKey, on: false) }
        apply()
        AgentControlActivity.shared.end(stopped: ControlMethods.front())
    }

    static func handle(_ line: Data, files: [Int32] = []) async -> Data {
        defer { files.forEach { close($0) } }
        var request: ControlRequest
        do { request = try ControlRequest.parse(line) } catch {
            return ControlReply.line(id: 0, error: error as? ControlError ?? .bad("unreadable request"))
        }
        request.descriptors = files
        let stop = ControlError("stopped", "the person using Vane pressed Stop, which ended agent control")
        // A line read just before Stop is not run after it.
        guard listener != nil, !Task.isCancelled else {
            return ControlReply.line(id: request.id, error: stop)
        }
        guard let method = ControlMethods.find(request.method) else {
            return ControlReply.line(id: request.id, error: ControlError("unknown_method",
                "no method \(request.method); `vane methods` lists them"))
        }
        // As the client named it: what a tab picked by its site turned out to be goes in the reply,
        // so a loose read never passes unnoticed.
        let asked = request.string("tab").flatMap { ControlMethods.bySite($0) ? $0 : nil }
        let moved: String?
        do { moved = try ControlTabs.settle(&request) } catch {
            return ControlReply.line(id: request.id, error: error as? ControlError ?? .bad("no tab"))
        }
        let touch = method.touch(request)
        let tab = tab(of: request, acts: touch != .reads)
        showPill(touch, tab: tab)
        let activity = AgentControlActivity.shared
        // A request that touches nothing (an `events` long poll) doesn't hold the pill up.
        if touch != .nothing { activity.requests += 1 }
        if touch != .nothing, let used = tab?.0 { activity.mark(used, acting: touch == .acts) }
        if touch == .acts { tab?.0.touched = true }     // some of its work reaches the page as script
        let stepID = UUID()
        if touch != .nothing, let step = ControlStep.text(request) { activity.beginStep(step, for: stepID) }
        // Native UI this tab opens is held for the agent only while it acts there (`drives`).
        let acting = touch == .acts ? tab.map { activity.beginActing($0.0.id) } : nil
        // The hold runs from the end of the agent's last request: a long one doesn't use it up.
        defer {
            if touch != .nothing { activity.requests -= 1; activity.finishStep(for: stepID) }
            if let acting { activity.endActing(acting) }
            if listener != nil { showPill(touch, tab: tab) }
        }
        ControlUploads.sweep()
        let named = asked == nil ? nil : tab.map { ControlMethods.label(tab: $0.0) + " " + ($0.0.currentURL?.host() ?? $0.0.title) }
        do {
            let turn = ControlTurns.takes(method, touch) ? tab?.0.id : nil
            var taken: UUID?
            if let turn { taken = try await ControlTurns.take(turn) }
            defer { if let turn, let taken { ControlTurns.leave(turn, taken) } }
            if taken != nil, let asked, asked != "active", let tab { try ControlTabs.stays(tab.0, on: asked) }
            let run = request
            let result = try await ControlStep.$request.withValue(stepID) { try await method.run(run) }
            return ControlReply.line(id: request.id, result: result, tab: named, note: moved)
        } catch {
            let error = error is CancellationError ? stop : error as? ControlError ?? ControlError("failed", error.localizedDescription)
            return ControlReply.line(id: request.id, error: error, note: moved)
        }
    }

    /// The tab a request drives: the one `tab` names, else for a page command the front
    /// window's active tab, as `PageDriver` resolves it.
    private static func tab(of request: ControlRequest, acts: Bool) -> (Tab, TabStore)? {
        let page = request.method.hasPrefix("browse.")
        if let name = request.string("tab") { return try? ControlMethods.tab(name, bySite: page, acts: acts) }
        guard page, let store = ControlMethods.front(), let tab = store.active else { return nil }
        return (tab, store)
    }

    /// The pill over the page (`AgentControlPill`) for every request that touches a page or
    /// a tab: "controlling" for one that acts, a quieter "reading" for one that only looks.
    /// In the window that owns the tab when a person can see it there, else the front one:
    /// that store may be parked behind another profile, or its window minimised or on another Space.
    static func showPill(_ touch: ControlMethods.Touch, tab: (Tab, TabStore)?) {
        guard touch != .nothing else { return }
        let seen = tab.map(\.1).flatMap { store in
            store.window.map { !store.isParked && $0.isVisible && !$0.isMiniaturized && $0.isOnActiveSpace } == true ? store : nil
        }
        AgentControlActivity.shared.touch(acting: touch == .acts, in: seen ?? ControlMethods.front())
    }
}

/// `UserDefaults` reports another program's change to a key only through KVO, on any thread.
private final class PreferenceWatch: NSObject {
    override init() {
        super.init()
        UserDefaults.vane.addObserver(self, forKeyPath: ControlHooks.allowKey, options: [], context: nil)
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        Task { @MainActor in ControlServer.preferenceChanged() }
    }
}

/// The socket itself: accepts, reads lines, hands each to `handle` and writes the reply.
/// Every socket and connection is touched only on `queue`; a descriptor is closed only in
/// its dispatch source's cancel handler, once libdispatch has let go of it.
final class ControlListener: @unchecked Sendable {
    static let maxConnections = 8
    static let idleSeconds = 60
    /// Requests one connection may have running at once; more are refused, not queued.
    static let maxInFlight = 4
    /// How long one reply may take to write. A client that stops reading loses its
    /// connection rather than holding the queue every connection shares.
    static let writeSeconds = 5.0

    private let queue = DispatchQueue(label: "vane.control")
    /// What clients connect to, and the socket itself when that is somewhere else.
    private let path: String
    private let socketPath: String
    private let fd: Int32
    private var source: DispatchSourceRead?
    private var connections: [Int32: Connection] = [:]
    private let handle: @Sendable (Data, [Int32]) async -> Data
    /// Connection descriptors still open, readable off the queue: `cancel` shuts them down
    /// first, so a reply blocked in `write` gives up at once instead of holding the queue
    /// (and the main thread waiting on it). Removed under the lock just before each close,
    /// so a number shut down here is never one the system has handed out again.
    private let open = OSAllocatedUnfairLock(initialState: Set<Int32>())

    init(path: String, handle: @escaping @Sendable (Data, [Int32]) async -> Data) throws {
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
        if Self.bind(fd, to: path) != 0 {
            guard errno == EPERM else { close(fd); throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            socketPath = NSTemporaryDirectory() + "VaneControl-\(getpid()).sock"
            unlink(socketPath)
            guard Self.bind(fd, to: socketPath) == 0, symlink(socketPath, path) == 0 else {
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
        source.setCancelHandler { close(fd) }
        source.resume()
        self.source = source
    }

    func cancel() {
        open.withLock { fds in fds.forEach { shutdown($0, SHUT_RDWR) } }
        queue.sync {
            source?.cancel()
            source = nil
            for connection in connections.values { connection.close() }
            connections.removeAll()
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
    static func bind(_ fd: Int32, to path: String) -> Int32 {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let fits = path.utf8.count < capacity
        let name = fits ? path : (path as NSString).lastPathComponent
        var previous: String?
        if !fits {
            previous = FileManager.default.currentDirectoryPath
            guard chdir((path as NSString).deletingLastPathComponent) == 0 else { return -1 }
        }
        defer {
            if let previous, chdir(previous) != 0 {
                NSLog("Vane control: could not return to %@ after binding", previous)
            }
        }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            let bytes = Array(name.utf8.prefix(capacity - 1)) + [0]
            buffer.copyBytes(from: bytes)
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    private func accept() {
        while true {
            let client = Darwin.accept(fd, nil, nil)
            guard client >= 0 else { return }
            // Only a process running as the same user as Vane.
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                close(client)
                continue
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            guard connections.count < Self.maxConnections else {
                // Said, or the client would take it for a Vane that isn't there.
                let full = ControlReply.line(id: 0, error: ControlError("busy",
                    "\(Self.maxConnections) vane commands are already running; try again when one ends"))
                _ = full.withUnsafeBytes { Darwin.write(client, $0.baseAddress, $0.count) }
                close(client)
                continue
            }
            open.withLock { _ = $0.insert(client) }
            let connection = Connection(fd: client, queue: queue, owner: self)
            connections[client] = connection
            connection.start()
        }
    }

    fileprivate func closed(_ connection: Connection) { connections[connection.fd] = nil }

    /// Called from the connection's cancel handler, which owns the close.
    fileprivate func release(_ fd: Int32) {
        open.withLock { _ = $0.remove(fd) }
        close(fd)
    }

    fileprivate func respond(to line: Data, files: [Int32], on connection: Connection, id: Int) -> Task<Void, Never> {
        let handle = handle
        return Task {
            let reply = await handle(line, files)
            self.queue.async { connection.finish(reply, id: id) }
        }
    }

    fileprivate final class Connection: @unchecked Sendable {
        let fd: Int32
        private let queue: DispatchQueue
        private weak var owner: ControlListener?
        private var source: DispatchSourceRead?
        private var timer: DispatchSourceTimer?
        private var buffer = Data()
        /// Descriptors passed with the bytes from `at` on in `buffer`: they belong to the
        /// line that byte is in, since a client sends each request's files with its first byte.
        private var files: [(at: Int, fds: [Int32])] = []
        /// Requests still running, cancelled when the connection closes (and so by Stop).
        private var tasks: [Int: Task<Void, Never>] = [:]
        private var nextTask = 0
        private var open = true

        init(fd: Int32, queue: DispatchQueue, owner: ControlListener) {
            self.fd = fd; self.queue = queue; self.owner = owner
        }

        func start() {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.read() }
            let fd = fd, listener = owner
            source.setCancelHandler { [weak listener] in
                if let listener { listener.release(fd) } else { Darwin.close(fd) }
            }
            source.resume()
            self.source = source
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                // Idle means nothing asked and nothing owed: a long `wait` is not idle.
                if tasks.isEmpty { close() } else { touch() }
            }
            timer.resume()
            self.timer = timer
            touch()
        }

        private func touch() { timer?.schedule(deadline: .now() + .seconds(ControlListener.idleSeconds)) }

        private func read() {
            var chunk = [UInt8](repeating: 0, count: 65_536)
            let (count, received, truncated) = chunk.withUnsafeMutableBytes { ControlFiles.receive(fd, into: $0) }
            if truncated {
                received.forEach { Darwin.close($0) }
                close()
                return
            }
            guard count > 0 else {
                received.forEach { Darwin.close($0) }
                if count == 0 || (errno != EAGAIN && errno != EINTR) { close() }
                return
            }
            touch()
            // Whatever is still held belongs to a line not yet ended: they never pile up past the cap.
            if files.reduce(received.count, { $0 + $1.fds.count }) > ControlFiles.limit {
                received.forEach { Darwin.close($0) }
                write(ControlReply.line(id: 0, error: .bad("a request may pass at most \(ControlFiles.limit) files")))
                close()
                return
            }
            if !received.isEmpty { files.append((buffer.count, received)) }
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
                let used = line.count + 1
                let mine = files.filter { $0.at < used }.flatMap(\.fds)
                files = files.filter { $0.at >= used }.map { ($0.at - used, $0.fds) }
                guard !line.isEmpty, tasks.count < ControlListener.maxInFlight else {
                    mine.forEach { Darwin.close($0) }
                    guard !line.isEmpty else { continue }
                    let id = (try? ControlRequest.parse(Data(line)))?.id ?? 0
                    write(ControlReply.line(id: id, error: ControlError("busy",
                        "\(ControlListener.maxInFlight) requests are already running on this connection")))
                    continue
                }
                nextTask += 1
                tasks[nextTask] = owner?.respond(to: Data(line), files: mine, on: self, id: nextTask)
            }
        }

        func finish(_ reply: Data, id: Int) {
            tasks[id] = nil
            touch()
            write(reply)
        }

        /// Blocking, so a full send buffer is waited out, but never past `writeSeconds` for
        /// the whole reply however the client trickles it out.
        private func write(_ data: Data) {
            guard open else { return }
            let deadline = Date.now.addingTimeInterval(ControlListener.writeSeconds)
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
            defer { if open { _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) } }
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let left = deadline.timeIntervalSinceNow
                    guard left > 0 else { close(); return }
                    var timeout = timeval(tv_sec: Int(left), tv_usec: Int32((left - left.rounded(.down)) * 1_000_000))
                    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                    let sent = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if sent <= 0 { if sent < 0 && errno == EINTR { continue }; close(); return }
                    offset += sent
                }
            }
        }

        func close() {
            guard open else { return }
            open = false
            tasks.values.forEach { $0.cancel() }
            tasks.removeAll()
            files.flatMap(\.fds).forEach { Darwin.close($0) }
            files.removeAll()
            source?.cancel()
            timer?.cancel()
            owner?.closed(self)
        }
    }
}
