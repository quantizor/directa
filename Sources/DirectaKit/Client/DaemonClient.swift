import Foundation

/** Thin blocking-POSIX unix-socket client wrapped in an actor. Used unchanged by
    the CLI and the menu bar app. Request/response is correlated by id; the daemon
    may interleave push frames, which this client ignores beyond the hello handshake.

    The actor runs on a serial Dispatch queue of its own, never the cooperative
    pool: its connect, read, and write block the thread for as long as the
    daemon takes to answer (up to the response deadline), and a caller holding
    several clients at once would otherwise hold that many pool threads. */
public actor DaemonClient {
    private let queue = DispatchSerialQueue(label: "dev.quantizor.directa.client", qos: .userInitiated)

    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private var buffer = NDJSONBuffer()
    private var fd: Int32 = -1
    private var nextID = 0
    public private(set) var didCompleteHello = false
    public private(set) var hello: HelloParams?

    private let socketPath: String

    /** How long a single request waits for the daemon to answer before giving
        up. The daemon sends nothing between the request and its one response, so
        this is a whole-response deadline, not an idle gap: without it a wedged
        daemon (a blocked actor, a deadlock) hangs `directa` and the app forever,
        with no output and no way out. `request` raises it for a command that
        carries its own timeout so a long but healthy `ensure`, `wait`, or group
        rollout is never cut off. */
    private static let defaultResponseTimeout: Double = 120

    public init(socketPath: String) {
        self.socketPath = socketPath
    }

    deinit {
        if fd >= 0 { Darwin.close(fd) }
    }

    /** Connects and consumes the hello frame, enforcing protocol compatibility. */
    public func connect() throws {
        try connect(responseTimeoutSeconds: Self.defaultResponseTimeout)
    }

    /** `responseTimeoutSeconds` bounds the hello read, so a daemon that
        accepts and never greets cannot hold a caller past its own deadline. */
    private func connect(responseTimeoutSeconds: Double) throws {
        guard fd < 0 else { return }
        let sock = socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else {
            throw WireError(code: .daemonUnreachable, message: "socket() failed: \(String(cString: strerror(errno)))")
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        guard DirectaPaths.fitsSunPath(socketPath) else {
            Darwin.close(sock)
            throw WireError(code: .daemonUnreachable, message: DirectaPaths.sunPathLimitMessage(socketPath))
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: pathBytes)
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, len)
            }
        }
        guard result == 0 else {
            let err = errno
            Darwin.close(sock)
            throw WireError(
                code: .daemonUnreachable,
                hint: "run: directa daemon status",
                message: "cannot connect to the daemon at \(socketPath): \(String(cString: strerror(err)))"
            )
        }
        fd = sock
        /** Keep the socket owned strictly by this client process: a child
            spawned by `directa budget run` must never inherit the daemon fd,
            otherwise SIGKILLing the wrapper would leave the lease open while
            the child survived. */
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        /** A write to a daemon that died mid-connection must fail with EPIPE
            (which disconnects, so the next request reconnects), not raise
            SIGPIPE, whose default action kills a CLI or app process that
            never ignored the signal. */
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        setResponseTimeout(responseTimeoutSeconds)
        /** The socket is open but unproven from here, and `fd >= 0` is what the
            guard above reads as "already connected". So every failing exit has
            to put the client back to disconnected: leaving a live fd behind with
            no hello meant the next `connect()` returned at that guard and the
            protocol check never ran again for the life of the client, turning a
            version mismatch into requests written blind at a daemon that does
            not speak this protocol. Minting a client per command hides it; the
            `lock` command holds one across acquire, the guarded command and
            release, which is long enough to reach. */
        do {
            let helloLine = try readLine()
            let head = try JSONCoding.decoder().decode(WireEventHead.self, from: helloLine)
            guard head.event == "hello" else {
                throw WireError(
                    code: .internalError, message: "daemon sent \(head.event) before hello")
            }
            let frame = try JSONCoding.decoder().decode(WireEvent<HelloParams>.self, from: helloLine)
            guard frame.params.proto == DirectaVersion.proto else {
                throw WireError(
                    code: .versionMismatch,
                    hint: "run: directa daemon restart",
                    message: "daemon speaks protocol \(frame.params.proto) (v\(frame.params.daemonVersion)); this client speaks \(DirectaVersion.proto) (v\(DirectaVersion.version))"
                )
            }
            hello = frame.params
            didCompleteHello = true
        } catch {
            disconnect()
            throw error
        }
    }

    /** Explicitly closes the underlying socket, releasing any connection-bound
        daemon state (such as a machine budget lease). */
    public func close() {
        disconnect()
    }

    /** Back to the state a freshly constructed client is in. The buffered bytes
        matter as much as the fd: half a frame left over from a failed handshake
        would be read as the head of the next connection's hello. */
    private func disconnect() {
        if fd >= 0 { Darwin.close(fd) }
        buffer = NDJSONBuffer()
        fd = -1
        hello = nil
        pending = []
    }

    /** Clamp a response deadline into a range safe to convert to `timeval`:
        `Int(Double)` and `Int32(Double)` trap on a non-finite or out-of-range
        value, and this deadline ultimately derives from a caller-supplied
        `--timeout`, so `--timeout inf` must degrade to the default rather than
        crash the process. One day is far above any real deadline and well inside
        Int range. The floor is one millisecond, not zero, because a zero
        `SO_RCVTIMEO` means no deadline at all. */
    static func clampedResponseTimeout(_ seconds: Double) -> Double {
        seconds.isFinite ? min(max(seconds, minimumResponseTimeout), 86_400) : defaultResponseTimeout
    }

    static let minimumResponseTimeout: Double = 0.001

    /** Sets the socket receive timeout (`SO_RCVTIMEO`); a blocking `read` then
        fails with `EAGAIN` once no data arrives within the window. */
    private func setResponseTimeout(_ seconds: Double) {
        guard fd >= 0 else { return }
        let clamped = Self.clampedResponseTimeout(seconds)
        let whole = clamped.rounded(.down)
        var tv = timeval(
            tv_sec: Int(whole),
            tv_usec: Int32((clamped - whole) * 1_000_000))
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    /** `operationTimeoutSeconds` is the command's own health/wait budget, when it
        has one. The response deadline is set well above it so a legitimately long
        `ensure`/`wait`/group rollout (including a few dependency waves) is never
        cut off, while a wedged daemon still fails in bounded time.
        `responseTimeoutSeconds`, when given, is the whole deadline instead,
        connect and hello included, for a caller that must give up within a
        budget of its own (a poll waiting for a daemon to come back). */
    public func request<P: Codable & Sendable, R: Codable & Sendable>(
        _ method: WireMethod,
        params: P,
        expecting: R.Type,
        operationTimeoutSeconds: Double? = nil,
        responseTimeoutSeconds: Double? = nil
    ) throws -> R {
        let effectiveReadTimeout =
            responseTimeoutSeconds
            ?? operationTimeoutSeconds.map { max(Self.defaultResponseTimeout, $0 * 2 + 60) }
            ?? Self.defaultResponseTimeout
        return try requestWithEvents(
            method,
            params: params,
            expecting: expecting,
            connectTimeoutSeconds: responseTimeoutSeconds ?? Self.defaultResponseTimeout,
            readTimeoutSeconds: effectiveReadTimeout,
            onEvent: { _, _ in })
    }

    /** Sends one request and delivers any interleaved server-push `WireEvent`
        frames to `onEvent` until the correlated response arrives. Each event
        resets the socket read timeout, so a parked `budget.acquire` receiving
        60-second `budget.waiting` pushes can wait indefinitely while still
        detecting a wedged daemon within `readTimeoutSeconds`. */
    public func requestWithEvents<P: Codable & Sendable, R: Codable & Sendable>(
        _ method: WireMethod,
        params: P,
        expecting: R.Type,
        connectTimeoutSeconds: Double? = nil,
        readTimeoutSeconds: Double,
        onEvent: @Sendable (String, Data) -> Void
    ) throws -> R {
        try connect(responseTimeoutSeconds: connectTimeoutSeconds ?? Self.defaultResponseTimeout)
        setResponseTimeout(readTimeoutSeconds)
        defer { setResponseTimeout(Self.defaultResponseTimeout) }
        nextID += 1
        let id = "c\(nextID)"
        let line = try NDJSON.encodeLine(WireRequest(id: id, method: method.rawValue, params: params))
        try writeAll(line)
        while true {
            let frame = try readLine()
            if let eventHead = try? JSONCoding.decoder().decode(WireEventHead.self, from: frame) {
                onEvent(eventHead.event, frame)
                continue
            }
            let head = try JSONCoding.decoder().decode(WireResponseHead.self, from: frame)
            guard head.id == id else { continue }
            if head.ok {
                let typed = try JSONCoding.decoder().decode(WireResponse<R>.self, from: frame)
                guard let result = typed.result else {
                    throw WireError(code: .internalError, message: "ok response for \(method.rawValue) carried no result")
                }
                return result
            }
            throw head.error ?? WireError(code: .internalError, message: "unspecified daemon error for \(method.rawValue)")
        }
    }

    /** Every failure here disconnects before it throws, as `writeAll` does:
        `connect()` treats a live fd as connected, so a dead socket left in
        place would be written to forever by a client that outlives one
        daemon (the monitor loop, `lock`), never reaching the reconnect and
        hello check a daemon restart needs. A timed-out read disconnects too,
        since its late answer would otherwise sit in the socket ahead of the
        next request's. */
    private func readLine() throws -> Data {
        var scratch = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if let line = pendingLine() { return line }
            let n = read(fd, &scratch, scratch.count)
            if n == 0 {
                disconnect()
                throw WireError(code: .daemonUnreachable, message: "daemon closed the connection")
            }
            if n < 0 {
                let err = errno
                if err == EINTR { continue }
                disconnect()
                if err == EAGAIN || err == EWOULDBLOCK {
                    throw WireError(
                        code: .daemonUnreachable,
                        hint: "run: directa daemon restart",
                        message: WireError.readTimeoutMessage)
                }
                throw WireError(code: .daemonUnreachable, message: "read failed: \(String(cString: strerror(err)))")
            }
            pending.append(contentsOf: buffer.feed(Data(scratch[0..<n])))
        }
    }

    private var pending: [Data] = []

    private func pendingLine() -> Data? {
        pending.isEmpty ? nil : pending.removeFirst()
    }

    private func writeAll(_ data: Data) throws {
        var remaining = [UInt8](data)
        while !remaining.isEmpty {
            let n = remaining.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                let err = errno
                if err == EINTR { continue }
                disconnect()
                throw WireError(code: .daemonUnreachable, message: "write failed: \(String(cString: strerror(err)))")
            }
            remaining.removeFirst(n)
        }
    }
}
