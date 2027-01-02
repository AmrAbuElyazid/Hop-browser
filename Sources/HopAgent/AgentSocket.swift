import Darwin
import Dispatch
import Foundation

// MARK: - POSIX Helpers

private nonisolated func clampedMilliseconds(_ seconds: TimeInterval, minMs: Int = 100, maxMs: Int = 300_000) -> Int {
    guard seconds.isFinite else { return maxMs }
    let clampedSec = max(Double(minMs) / 1000.0, min(Double(maxMs) / 1000.0, seconds))
    return Int(clampedSec * 1000.0)
}

private nonisolated func makeUnixAddress(path: String) throws -> (sockaddr_un, socklen_t) {
    try AgentPaths.validateSocketPath(path)
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let utf8 = Array(path.utf8)
    let copied = withUnsafeMutableBytes(of: &addr.sun_path) { raw -> Bool in
        guard utf8.count < raw.count else { return false }
        raw.copyBytes(from: utf8)
        raw[utf8.count] = 0
        return true
    }
    guard copied else {
        throw AgentError.invalidParams("Unix socket path too long: \(path)")
    }
    let pathOffset = MemoryLayout<sockaddr_un>.offset(of: \sockaddr_un.sun_path) ?? 2
    let len = pathOffset + utf8.count + 1
    addr.sun_len = UInt8(len)
    return (addr, socklen_t(len))
}

private nonisolated func configureSocket(_ fd: Int32) {
    var one: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
}

private nonisolated func waitReady(fd: Int32, events: Int16, deadline: ContinuousClock.Instant) -> Int32 {
    while true {
        let remaining = ContinuousClock.now.duration(to: deadline)
        let (sec, atto) = remaining.components
        let msDouble = Double(sec) * 1000.0 + Double(atto) / 1e15
        if msDouble <= 0 { return 0 }
        let timeoutMs = Int32(min(Double(Int32.max), ceil(msDouble)))
        var pfd = pollfd(fd: fd, events: events, revents: 0)
        let rc = poll(&pfd, 1, timeoutMs)
        if rc < 0 && errno == EINTR { continue }
        return rc
    }
}

private nonisolated func writeAll(fd: Int32, data: Data, timeout: TimeInterval) throws {
    let deadline = ContinuousClock.now + .milliseconds(clampedMilliseconds(timeout))
    try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var sent = 0
        while sent < raw.count {
            let ready = waitReady(fd: fd, events: Int16(POLLOUT), deadline: deadline)
            if ready == 0 { throw AgentError.timeout("Timed out writing to agent socket") }
            if ready < 0 {
                throw AgentError.internalError("Socket poll error during write: \(String(cString: strerror(errno)))")
            }
            let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                throw AgentError.internalError("Socket write failed: \(String(cString: strerror(errno)))")
            }
            if n == 0 {
                throw AgentError.internalError("Socket closed during write")
            }
            sent += n
        }
    }
}

/// Reads a single `\n`-delimited frame from `fd`, enforcing `maxBytes` and `timeout`.
/// Returns `nil` on clean EOF before any bytes are read.
private nonisolated func readLine(fd: Int32, maxBytes: Int, timeout: TimeInterval,
                                  carryover: inout Data) throws -> Data? {
    let deadline = ContinuousClock.now + .milliseconds(clampedMilliseconds(timeout))
    var chunk = [UInt8](repeating: 0, count: 16_384)
    // Only what's new is searched: a big frame comes in hundreds of pieces.
    var searched = carryover.startIndex
    while true {
        if let newlineIdx = carryover[searched...].firstIndex(of: 0x0A) {
            let line = Data(carryover[..<newlineIdx])
            let nextStart = carryover.index(after: newlineIdx)
            carryover = Data(carryover[nextStart...])
            return line
        }
        searched = carryover.endIndex
        if carryover.count > maxBytes {
            throw AgentError.invalidParams("RPC frame exceeds maximum size (\(maxBytes) bytes)")
        }
        let ready = waitReady(fd: fd, events: Int16(POLLIN), deadline: deadline)
        if ready == 0 { throw AgentError.timeout("Timed out reading from agent socket") }
        if ready < 0 {
            throw AgentError.internalError("Socket poll error during read: \(String(cString: strerror(errno)))")
        }
        let n = Darwin.read(fd, &chunk, chunk.count)
        if n < 0 {
            if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
            throw AgentError.internalError("Socket read failed: \(String(cString: strerror(errno)))")
        }
        if n == 0 {
            if carryover.isEmpty { return nil }
            let line = carryover
            carryover = Data()
            return line
        }
        carryover.append(contentsOf: chunk[0..<n])
        if carryover.count > maxBytes + 1 {
            throw AgentError.invalidParams("RPC frame exceeds maximum size (\(maxBytes) bytes)")
        }
    }
}

// MARK: - Socket Probe

public nonisolated enum AgentSocketProbe {
    /// Returns true if a live listener accepts connections at `socketURL`.
    public static func isListening(at socketURL: URL) -> Bool {
        let path = socketURL.path
        guard let (addr, addrLen) = try? makeUnixAddress(path: path) else { return false }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        configureSocket(fd)
        var copy = addr
        let rc = withUnsafePointer(to: &copy) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, addrLen)
            }
        }
        return rc == 0
    }

    /// Lists active session names in `directory`, pruning stale dead sockets safely
    /// (only when able to acquire the session's advisory lock without blocking, so a
    /// concurrently starting daemon is never disturbed).
    public static func activeSessions(in directory: URL = AgentPaths.defaultSessionsDirectory()) -> [String] {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var live: [String] = []
        for url in items where url.pathExtension == "sock" {
            let name = url.deletingPathExtension().lastPathComponent
            guard AgentPaths.isValidSessionName(name) else { continue }
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == getuid() else {
                continue
            }
            if isListening(at: url) {
                live.append(name)
            } else if let lock = try? AdvisoryFileLock.acquire(at: AgentPaths.lockURL(for: url), nonBlocking: true) {
                defer { lock.unlock() }
                if !isListening(at: url) {
                    _ = Darwin.unlink(url.path)
                } else {
                    live.append(name)
                }
            }
        }
        return live.sorted()
    }
}

// MARK: - Server

/// NDJSON-over-Unix-Domain-Socket RPC server.
/// Enforces `0700` parent directory, `0600` socket permissions, `flock` bind/unlink serialization,
/// `dev`/`ino`-verified cleanup, `LOCAL_PEERCRED` UID match, frame size bounds, and server-side
/// request timeouts.
public nonisolated final class AgentSocketServer: @unchecked Sendable {
    public typealias Handler = @Sendable (AgentRequest, PeerIdentity) async -> AgentResponse
    public typealias PostWriteHook = @Sendable (AgentRequest, AgentResponse) -> Void

    public let socketURL: URL
    private let maxFrameBytes: Int
    private let maxConcurrentClients: Int
    private let defaultRequestTimeoutSeconds: TimeInterval
    private let maxRequestTimeoutSeconds: TimeInterval
    private let handler: Handler
    private let afterResponseWritten: PostWriteHook?

    private static let acceptQueueKey = DispatchSpecificKey<UInt8>()
    private let acceptQueue = DispatchQueue(label: "sh.amr.hop.agent.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "sh.amr.hop.agent.clients", qos: .userInitiated, attributes: .concurrent)
    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var stopped = false
    private var activeClients = 0
    private var acceptSuspendedForFDLimit = false

    public init(
        socketURL: URL,
        maxFrameBytes: Int = 16 * 1024 * 1024,
        maxConcurrentClients: Int = 16,
        requestTimeoutSeconds: TimeInterval = 65.0,
        maxRequestTimeoutSeconds: TimeInterval = 310.0,
        handler: @escaping Handler,
        afterResponseWritten: PostWriteHook? = nil
    ) {
        self.socketURL = socketURL
        self.maxFrameBytes = maxFrameBytes
        self.maxConcurrentClients = max(1, min(32, maxConcurrentClients))
        let clampedDefault = max(1.0, min(310.0, requestTimeoutSeconds))
        self.defaultRequestTimeoutSeconds = clampedDefault
        self.maxRequestTimeoutSeconds = max(clampedDefault, min(310.0, maxRequestTimeoutSeconds))
        self.handler = handler
        self.afterResponseWritten = afterResponseWritten
        self.acceptQueue.setSpecific(key: Self.acceptQueueKey, value: 1)
    }

    deinit {
        stop()
    }

    public func start() throws {
        try AgentPaths.ensureSecureDirectory(socketURL.deletingLastPathComponent())
        let (addr, addrLen) = try makeUnixAddress(path: socketURL.path)

        // Hold an exclusive advisory lock across stale check -> unlink -> bind -> chmod -> listen
        // so concurrent daemons can never race in the bind..listen window.
        let lockURL = AgentPaths.lockURL(for: socketURL)
        guard let lock = try AdvisoryFileLock.acquire(at: lockURL) else {
            throw AgentError.internalError("Unable to acquire lock \(lockURL.path)")
        }
        defer { lock.unlock() }

        var st = stat()
        if lstat(socketURL.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK else {
                throw AgentError.policyBlocked("Refusing to overwrite non-socket file at \(socketURL.path)")
            }
            guard st.st_uid == getuid() else {
                throw AgentError.policyBlocked("Socket at \(socketURL.path) is owned by another user")
            }
            if AgentSocketProbe.isListening(at: socketURL) {
                throw AgentError.policyBlocked("Another Hop agent server is already listening at \(socketURL.path)")
            }
            if Darwin.unlink(socketURL.path) != 0 && errno != ENOENT {
                throw AgentError.internalError("Failed to remove stale socket \(socketURL.path): \(String(cString: strerror(errno)))")
            }
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw AgentError.internalError("socket() failed: \(String(cString: strerror(errno)))")
        }
        configureSocket(fd)
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var bindAddr = addr
        let bindRC = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, addrLen)
            }
        }
        guard bindRC == 0 else {
            let err = String(cString: strerror(errno))
            Darwin.close(fd)
            throw AgentError.internalError("bind(\(socketURL.path)) failed: \(err)")
        }

        guard Darwin.chmod(socketURL.path, 0o600) == 0 else {
            let err = String(cString: strerror(errno))
            Darwin.close(fd)
            _ = Darwin.unlink(socketURL.path)
            throw AgentError.internalError("chmod(0600, \(socketURL.path)) failed: \(err)")
        }

        guard Darwin.listen(fd, 32) == 0 else {
            let err = String(cString: strerror(errno))
            Darwin.close(fd)
            _ = Darwin.unlink(socketURL.path)
            throw AgentError.internalError("listen() failed: \(err)")
        }

        // Record the exact inode we bound so shutdown never unlinks a socket belonging to another daemon.
        var boundStat = stat()
        let hasInode = (lstat(socketURL.path, &boundStat) == 0)
        let boundDev = boundStat.st_dev
        let boundIno = boundStat.st_ino

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPending(listenFD: fd)
        }
        let pathToUnlink = socketURL.path
        source.setCancelHandler {
            Darwin.close(fd)
            if hasInode {
                let cleanupLock = try? AdvisoryFileLock.acquire(at: lockURL, nonBlocking: false)
                defer { cleanupLock?.unlock() }
                var cur = stat()
                if lstat(pathToUnlink, &cur) == 0, cur.st_dev == boundDev, cur.st_ino == boundIno {
                    _ = Darwin.unlink(pathToUnlink)
                }
            }
        }

        stateLock.lock()
        self.listenFD = fd
        self.acceptSource = source
        self.stopped = false
        self.acceptSuspendedForFDLimit = false
        stateLock.unlock()

        source.resume()
    }

    public func stop() {
        stateLock.lock()
        guard !stopped else {
            stateLock.unlock()
            return
        }
        stopped = true
        let source = acceptSource
        let wasSuspended = acceptSuspendedForFDLimit
        acceptSource = nil
        listenFD = -1
        acceptSuspendedForFDLimit = false
        stateLock.unlock()

        if wasSuspended { source?.resume() }
        source?.cancel()
        if source != nil, DispatchQueue.getSpecific(key: Self.acceptQueueKey) == nil {
            acceptQueue.sync {}
        }
    }

    private func acceptPending(listenFD: Int32) {
        while true {
            var peerAddr = sockaddr_un()
            var peerLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &peerAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &peerLen)
                }
            }
            if clientFD < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR { break }
                if err == EMFILE || err == ENFILE {
                    // Back off briefly instead of busy-spinning the accept DispatchSource.
                    stateLock.lock()
                    let shouldSuspend = !stopped && !acceptSuspendedForFDLimit
                    let source = acceptSource
                    if shouldSuspend { acceptSuspendedForFDLimit = true }
                    stateLock.unlock()
                    if shouldSuspend, let source {
                        source.suspend()
                        acceptQueue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
                            guard let self else { return }
                            self.stateLock.lock()
                            let shouldResume = !self.stopped && self.acceptSuspendedForFDLimit && self.acceptSource === source
                            if shouldResume { self.acceptSuspendedForFDLimit = false }
                            self.stateLock.unlock()
                            if shouldResume { source.resume() }
                        }
                    }
                }
                break
            }
            configureSocket(clientFD)

            // Verify peer UID via kernel credential check before reading any bytes.
            guard let peer = PeerIdentity.inspect(fd: clientFD), peer.uid == getuid() else {
                Darwin.close(clientFD)
                continue
            }

            stateLock.lock()
            let canAccept = !stopped && activeClients < maxConcurrentClients
            if canAccept { activeClients += 1 }
            stateLock.unlock()

            guard canAccept else {
                // Reject off the serial accept queue so slow peers can never stall accept().
                clientQueue.async {
                    defer { Darwin.close(clientFD) }
                    let busy = AgentResponse.failure(id: "", error: .internalError("Too many concurrent agent connections"))
                    if var data = try? JSONEncoder().encode(busy) {
                        data.append(0x0A)
                        try? writeAll(fd: clientFD, data: data, timeout: 0.5)
                    }
                }
                continue
            }

            clientQueue.async { [weak self] in
                self?.serveClient(fd: clientFD, peer: peer)
            }
        }
    }

    private func serveClient(fd: Int32, peer: PeerIdentity) {
        defer {
            Darwin.close(fd)
            stateLock.lock()
            activeClients = max(0, activeClients - 1)
            stateLock.unlock()
        }

        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        var carryover = Data()

        while true {
            let line: Data?
            do {
                line = try readLine(fd: fd, maxBytes: maxFrameBytes, timeout: 15.0, carryover: &carryover)
            } catch let err as AgentError {
                let resp = AgentResponse.failure(id: "", error: err)
                if var bytes = try? encoder.encode(resp) {
                    bytes.append(0x0A)
                    try? writeAll(fd: fd, data: bytes, timeout: 5.0)
                }
                return
            } catch {
                return
            }
            guard let line else { return }
            if line.isEmpty { continue }

            let request: AgentRequest
            do {
                request = try decoder.decode(AgentRequest.self, from: line)
            } catch {
                let resp = AgentResponse.failure(id: "", error: .invalidParams("Malformed JSON request: \(error.localizedDescription)"))
                if var bytes = try? encoder.encode(resp) {
                    bytes.append(0x0A)
                    try? writeAll(fd: fd, data: bytes, timeout: 5.0)
                }
                return
            }

            let reqTimeout = effectiveTimeout(for: request)
            guard let response = awaitWithTimeout(fd: fd, handler: handler, request: request, peer: peer, timeoutSeconds: reqTimeout) else {
                // Client disconnected while handler was running; handler task was cancelled cleanly.
                return
            }
            do {
                defer { afterResponseWritten?(request, response) }
                var encoded = try encoder.encode(response)
                encoded.append(0x0A)
                try writeAll(fd: fd, data: encoded, timeout: 15.0)
            } catch {
                return
            }
        }
    }

    private func effectiveTimeout(for request: AgentRequest) -> TimeInterval {
        if let requested = request.params?["timeout"]?.doubleValue, requested.isFinite, requested > 0 {
            return max(2.0, min(maxRequestTimeoutSeconds, requested + 5.0))
        }
        return defaultRequestTimeoutSeconds
    }

    /// Runs the async handler with a hard server-side deadline AND peer-disconnect detection
    /// so a hung page or an abandoned client (e.g. Ctrl-C during `hop connect`) cancels the
    /// handler immediately instead of leaving orphan consent sheets or pinned slots behind.
    /// Note: clients must keep the Unix socket open (without half-closing via `shutdown(SHUT_WR)`)
    /// until the NDJSON response line has been received.
    private func awaitWithTimeout(fd: Int32, handler: @escaping Handler, request: AgentRequest, peer: PeerIdentity,
                                  timeoutSeconds: TimeInterval) -> AgentResponse? {
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var value: AgentResponse?
        }
        let sem = DispatchSemaphore(value: 0)
        let box = Box()
        let task = Task.detached(priority: .userInitiated) {
            let result = await handler(request, peer)
            box.lock.withLock { box.value = result }
            sem.signal()
        }
        let deadline = ContinuousClock.now + .milliseconds(clampedMilliseconds(timeoutSeconds))
        while true {
            let remaining = ContinuousClock.now.duration(to: deadline)
            let (sec, atto) = remaining.components
            let remainingMs = Double(sec) * 1000.0 + Double(atto) / 1e15
            if remainingMs <= 0 {
                task.cancel()
                return .failure(id: request.id, error: .timeout("Server timed out handling '\(request.method)' after \(Int(timeoutSeconds))s"))
            }
            let sliceMs = Int(min(remainingMs, 150.0))
            if sem.wait(timeout: .now() + .milliseconds(max(1, sliceMs))) == .success {
                let response = box.lock.withLock { box.value }
                return response ?? .failure(id: request.id, error: .internalError("Empty handler response"))
            }
            // Non-blocking peek: 0 means peer closed the connection (EOF).
            var peekByte: UInt8 = 0
            let rc = Darwin.recv(fd, &peekByte, 1, MSG_PEEK | MSG_DONTWAIT)
            if rc == 0 || (rc < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                task.cancel()
                return nil
            }
        }
    }
}

// MARK: - Client

/// Ends a request from another thread: the server sees that nothing more will
/// come, stops working on it, and closes the connection, which ends `send`.
public nonisolated final class AgentCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var connection: Int32?

    public init() {}

    public var isCancelled: Bool { lock.withLock { cancelled } }

    public func cancel() {
        lock.withLock {
            cancelled = true
            if let connection { _ = Darwin.shutdown(connection, SHUT_WR) }
        }
    }

    fileprivate func attach(_ fd: Int32) throws {
        try lock.withLock {
            guard !cancelled else { throw AgentError.internalError("The request was cancelled") }
            connection = fd
        }
    }

    /// Before the connection closes, as its number may then be another's.
    fileprivate func detach() { lock.withLock { connection = nil } }
}

/// Synchronous & async NDJSON client for talking to a HopAgent Unix domain socket.
public nonisolated struct AgentSocketClient: Sendable {
    public let socketURL: URL
    public let maxFrameBytes: Int

    public init(socketURL: URL, maxFrameBytes: Int = 16 * 1024 * 1024) {
        self.socketURL = socketURL
        self.maxFrameBytes = maxFrameBytes
    }

    public func send(_ request: AgentRequest, timeout: TimeInterval = 35.0, cancellation: AgentCancellation? = nil) throws -> AgentResponse {
        let clampedTimeout = max(0.5, min(300.0, timeout.isFinite ? timeout : 35.0))
        let (addr, addrLen) = try makeUnixAddress(path: socketURL.path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw AgentError.internalError("socket() failed: \(String(cString: strerror(errno)))")
        }
        defer { Darwin.close(fd) }
        configureSocket(fd)

        var connectAddr = addr
        let rc = withUnsafePointer(to: &connectAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, addrLen)
            }
        }
        guard rc == 0 else {
            let code = errno
            if code == ENOENT || code == ECONNREFUSED {
                throw AgentError.notFound("No Hop agent session listening at \(socketURL.path)")
            }
            throw AgentError.internalError("connect(\(socketURL.path)) failed: \(String(cString: strerror(code)))")
        }

        try cancellation?.attach(fd)
        defer { cancellation?.detach() }

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        try writeAll(fd: fd, data: payload, timeout: clampedTimeout)

        var carryover = Data()
        guard let line = try readLine(fd: fd, maxBytes: maxFrameBytes, timeout: clampedTimeout, carryover: &carryover) else {
            throw AgentError.internalError("Agent socket closed without sending a response")
        }
        return try JSONDecoder().decode(AgentResponse.self, from: line)
    }

    public func sendAsync(_ request: AgentRequest, timeout: TimeInterval = 35.0) async throws -> AgentResponse {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: try self.send(request, timeout: timeout))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}
