import DirectaKit
import Foundation
import Subprocess
import System

/** Outcome of a completed (or never-started) child process. */
public enum ProcessOutcome: Sendable {
    case exited(code: Int)
    /** The process exited, but neither a code nor a signal is known: the
        kernel withheld its status (`NOTE_EXITSTATUS` refused with EACCES for
        a process the daemon may not signal, or the process died before its
        watch was armed), and launchd's record of the job printed neither a
        code nor a signal or showed no exit record within
        `LaunchdJobLauncher.exitRecordAttempts` reads. */
    case exitedStatusUnknown
    case signaled(signal: Int)
    case spawnFailed(SpawnError)
}

/** Spool destinations for a spawn. SubprocessLauncher dups stdoutFD/stderrFD;
    LaunchdJobLauncher reopens stdoutPath/stderrPath (it cannot inherit the
    daemon's fds). */
public struct SpawnCapture: Sendable {
    public let stderrFD: Int32
    public let stderrPath: String
    public let stdoutFD: Int32
    public let stdoutPath: String

    public init(stderrFD: Int32, stderrPath: String, stdoutFD: Int32, stdoutPath: String) {
        self.stderrFD = stderrFD
        self.stderrPath = stderrPath
        self.stdoutFD = stdoutFD
        self.stdoutPath = stdoutPath
    }
}

/** A newly spawned root process reported to `onSpawned`, carrying the
    `ProcessIdentity` captured at spawn before any actor hop so teardown keeps
    the root's kernel unique id even if the root exits before the supervisor
    actor runs. */
public struct SpawnedProcess: Equatable, Sendable {
    public let identity: ProcessIdentity?
    public let pid: pid_t

    public init(identity: ProcessIdentity?, pid: pid_t) {
        self.identity = identity
        self.pid = pid
    }
}

/** Seam isolating swift-subprocess from the supervisor. The fallback,
    if the API churns, is posix_spawn with POSIX_SPAWN_SETSID, its exit watched
    through `ExitWatcher` exactly as `LaunchdJobLauncher`'s children are; the
    protocol is shaped so that swap stays invisible to callers. */
public protocol ProcessLauncher: Sendable {
    /** Spawns `argv` in a fresh session with stdout and stderr on the spool
        capture, then returns only when the process has terminated. Exactly one
        callback runs before that return unless the spawn itself failed.
        `onSpawn` reports a pid whose exit is being watched and that leads its
        own session (its session id is the pid): the run is supervised from
        that moment on, and teardown keys its session sweep on that pid
        without asking a process that may already have exited. An
        implementation that can learn of
        the process only after it already exited (the launchd path, when the
        job dies before its exit watch is armed, or before launchd ever
        showed its pid, which is then nil) calls `onExitedBeforeWatch`
        instead, so the caller drains the spool without treating the run as
        one that ever started. */
    func run(
        argv: [String],
        capture: SpawnCapture,
        cwd: String?,
        environment: [String: String],
        onExitedBeforeWatch: @escaping @Sendable (pid_t?) async -> Void,
        onSpawn: @escaping @Sendable (pid_t) async -> Void
    ) async -> ProcessOutcome

    /** Identity-preserving variant of `run`: captures the child's
        `ProcessIdentity` (including its kernel unique id) synchronously at
        spawn while the process is still the launcher's own, before handing
        control across any actor hop. Production launchers implement this
        directly; test doubles that only implement the `pid_t` overload inherit
        a default forwarder. */
    func run(
        argv: [String],
        capture: SpawnCapture,
        cwd: String?,
        environment: [String: String],
        onExitedBeforeWatch: @escaping @Sendable (pid_t?) async -> Void,
        onSpawned: @escaping @Sendable (SpawnedProcess) async -> Void
    ) async -> ProcessOutcome

    /** Arms the exit watch for a process this launcher did not spawn, before
        the caller records anything about it. False means the pid cannot be
        watched (an implementation with no way to watch a non-child, or a pid
        already gone), and the caller bounces the process instead of adopting
        it. The only arm on the adopt path: arming again would replace the
        watch and could drop an exit that already arrived. */
    func prepareAdopt(pid: pid_t) -> Bool

    /** Waits on a process a successful `prepareAdopt` armed: a launchd child
        job (`label`) that survived a jetsam SIGKILL of the daemon. Returns only
        when the process terminates, exactly like `run`, with no callback since
        the pid is already known. Never arms, so an exit that landed between
        `prepareAdopt` and this call is still reported. */
    func adopt(pid: pid_t, label: String) async -> ProcessOutcome
}

extension ProcessLauncher {
    public func run(
        argv: [String],
        capture: SpawnCapture,
        cwd: String?,
        environment: [String: String],
        onExitedBeforeWatch: @escaping @Sendable (pid_t?) async -> Void,
        onSpawn: @escaping @Sendable (pid_t) async -> Void
    ) async -> ProcessOutcome {
        await run(
            argv: argv, capture: capture, cwd: cwd, environment: environment,
            onExitedBeforeWatch: onExitedBeforeWatch,
            onSpawned: { spawned in await onSpawn(spawned.pid) })
    }

    public func run(
        argv: [String],
        capture: SpawnCapture,
        cwd: String?,
        environment: [String: String],
        onExitedBeforeWatch: @escaping @Sendable (pid_t?) async -> Void,
        onSpawned: @escaping @Sendable (SpawnedProcess) async -> Void
    ) async -> ProcessOutcome {
        await run(
            argv: argv, capture: capture, cwd: cwd, environment: environment,
            onExitedBeforeWatch: onExitedBeforeWatch,
            onSpawn: { pid in
                await onSpawned(SpawnedProcess(identity: ProcessTree.identity(of: pid), pid: pid))
            })
    }
}

public struct SubprocessLauncher: ProcessLauncher {
    public init() {}

    public func run(
        argv: [String],
        capture: SpawnCapture,
        cwd: String?,
        environment: [String: String],
        onExitedBeforeWatch: @escaping @Sendable (pid_t?) async -> Void,
        onSpawned: @escaping @Sendable (SpawnedProcess) async -> Void
    ) async -> ProcessOutcome {
        guard let first = argv.first, !first.isEmpty else {
            return .spawnFailed(SpawnError(errno: Int(EINVAL), message: "empty command"))
        }
        let executable: Executable = first.contains("/")
            ? .path(FilePath(first))
            : .name(first)
        var options = PlatformOptions()
        /** New session ⇒ new process group whose pgid == child pid, which is what
            group-directed SIGTERM/SIGKILL teardown relies on. */
        options.createSession = true
        let outFD = FileDescriptor(rawValue: capture.stdoutFD)
        let errFD = FileDescriptor(rawValue: capture.stderrFD)
        do {
            var inherited: [Subprocess.Environment.Key: String?] = [:]
            for (key, value) in environment {
                inherited[Subprocess.Environment.Key(stringLiteral: key)] = value
            }
            let result = try await Subprocess.run(
                executable,
                arguments: Arguments(Array(argv.dropFirst())),
                environment: .inherit.updating(inherited),
                workingDirectory: cwd.map { FilePath($0) },
                platformOptions: options,
                input: .none,
                output: .fileDescriptor(outFD, closeAfterSpawningProcess: false),
                error: .fileDescriptor(errFD, closeAfterSpawningProcess: false)
            ) { execution in
                let pid = execution.processIdentifier.value
                let identity = ProcessTree.identity(of: pid)
                await onSpawned(SpawnedProcess(identity: identity, pid: pid))
            }
            switch result.terminationStatus {
            case .exited(let code):
                return .exited(code: Int(code))
            case .signaled(let signal):
                return .signaled(signal: Int(signal))
            }
        } catch {
            return .spawnFailed(Self.spawnError(from: error))
        }
    }

    /** Never adopts: a foreground/test run has no launchd job to re-watch, so
        the caller falls back to bouncing the orphan. */
    public func prepareAdopt(pid: pid_t) -> Bool {
        false
    }

    /** Unreachable while `prepareAdopt` refuses every pid; reports a spawn
        failure rather than an exit that never happened. */
    public func adopt(pid: pid_t, label: String) async -> ProcessOutcome {
        .spawnFailed(SpawnError(message: "adopting a running process needs launchd agent mode"))
    }

    /** Best-effort errno extraction from SubprocessError; the message always
        carries the full description so nothing is lost when extraction fails. */
    static func spawnError(from error: any Error) -> SpawnError {
        let message = String(describing: error)
        if let subprocessError = error as? SubprocessError,
            let underlying = subprocessError.underlyingError {
            return SpawnError(errno: Int(underlying.rawValue), message: message)
        }
        return SpawnError(errno: nil, message: message)
    }
}
