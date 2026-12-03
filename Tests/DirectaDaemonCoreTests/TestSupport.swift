import Darwin
import DirectaKit
import DirectaTestSupport
import Foundation
import Testing
import os

@testable import DirectaDaemonCore

/** Shared support for the daemon-core suites: raw spawns (`spawnBare` and
    its wrappers), daemon-specific polling (`awaitPhase`; the generic waits
    live in Tests/DirectaTestSupport/Polling.swift), a Router over scratch
    paths (`makeRouterEnv`, `Router.call`/`attempt`), one-shot latches, fake
    launchers, the per-run port block (`TestPorts`), and the fixture-server
    lookup with its stray reaper. */

// MARK: - Launchd jobs

/** Every `LaunchdJobLauncher` a test runs carries this prefix instead of the
    production `LaunchdJobs.childLabelPrefix`, so a job bootstrapped under
    test is never matched by `LaunchdJobs.parseChildJobs`: the live daemon's
    `doctor` and leftover-job reap both read the real gui domain through that
    same parse, and a test job carrying the production prefix would be visible
    to them, and to a concurrently running smoke.sh, as a real leftover. */
let testLaunchdJobLabelPrefix = "dev.quantizor.directa.test-job."

/** A kernel unique id no process ever carries: the kernel counts them up
    from 1 each boot and never reuses one, so it never reaches this value.
    A test that makes up the identity of a root other than the live one uses
    it, since the lineage walk treats that root's unique id as a parent to
    sweep: a neighbor of a real id (the real one plus 1) is whichever process
    the machine created next, often a concurrent test's with children of its
    own, which the walk would then find and a stop would signal. */
let unissuedUniqueID = UInt64.max

/** The one way a test builds a `LaunchdJobLauncher`;
    `aLaunchdJobLauncherIsOnlyBuiltThroughTheTestFactory` fails any other
    construction under Tests. */
func testLaunchdJobLauncher() -> LaunchdJobLauncher {
    LaunchdJobLauncher(labelPrefix: testLaunchdJobLabelPrefix)
}

// MARK: - Raw spawns

/** The one raw `posix_spawn` for tests that need spawn attributes Foundation's
    `Process` cannot set (a new session, a Darwin SPI). The child inherits no
    descriptor but stdin, stdout, and stderr, each on /dev/null unless
    `stdoutFD` names the descriptor its stdout is duplicated from
    (`POSIX_SPAWN_CLOEXEC_DEFAULT`, the flag `swift-subprocess` passes on
    every spawn): a plain `posix_spawn` copies every descriptor the test
    process has open at that instant, including the write end of any pipe a
    concurrent test is draining, and that reader then waits for this child to
    exit rather than for the process it started.

    The child's signal mask is emptied and every disposition reset to default
    (`POSIX_SPAWN_SETSIGMASK` / `POSIX_SPAWN_SETSIGDEF`, the same pair
    `swift-subprocess` passes): the test runner's threads can have SIGTERM
    blocked, and a child inheriting that mask never notices a stop's SIGTERM,
    so a teardown test would pass or fail on which pool thread spawned it.
    `flags` joins these defaults; `configure` sets any other attribute. The
    caller owns reaping. */
func spawnBare(
    _ argv: [String], flags: Int32 = 0, stdoutFD: Int32? = nil,
    configure: (inout posix_spawnattr_t?) throws -> Void = { _ in }
) throws -> pid_t {
    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    defer { posix_spawnattr_destroy(&attr) }
    posix_spawnattr_setflags(
        &attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | flags))
    var noSignals = sigset_t()
    var allSignals = sigset_t()
    sigemptyset(&noSignals)
    sigfillset(&allSignals)
    posix_spawnattr_setsigmask(&attr, &noSignals)
    posix_spawnattr_setsigdefault(&attr, &allSignals)
    try configure(&attr)

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
    if let stdoutFD {
        posix_spawn_file_actions_adddup2(&actions, stdoutFD, STDOUT_FILENO)
    } else {
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
    }
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

    var pid: pid_t = 0
    let cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
    defer { for arg in cArgs where arg != nil { free(arg) } }
    let status = posix_spawn(&pid, argv[0], &actions, &attr, cArgs, environ)
    guard status == 0 else {
        throw NSError(
            domain: "directa.test", code: Int(status),
            userInfo: [NSLocalizedDescriptionKey: "posix_spawn failed: \(String(cString: strerror(status)))"])
    }
    return pid
}

/** `argv`'s whole stdout, read to end of file, with the child reaped by
    `waitpid` rather than Foundation's `Process`, whose `waitUntilExit` spins a
    run loop on the calling cooperative thread. Blocks its caller, so it is for
    synchronous setup only (the stray reaper's `ps`); async code goes through
    `TestProcess`. */
func captureOutput(_ argv: [String]) throws -> String {
    let output = try makeOutputPipe()
    defer { close(output.read) }
    let spawned = Result { try spawnBare(argv, stdoutFD: output.write) }
    close(output.write)
    let pid = try spawned.get()
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let count = read(output.read, &buffer, buffer.count)
        if count < 0, errno == EINTR { continue }
        guard count > 0 else { break }
        data.append(contentsOf: buffer.prefix(count))
    }
    var status: Int32 = 0
    while waitpid(pid, &status, 0) == -1, errno == EINTR {}
    return String(decoding: data, as: UTF8.self)
}

/** Spawns a bare, throwaway long-lived process to stand in for "a server pid a
    prior daemon recorded", independent of any supervisor or registry (a test
    that adopts it owns the only bookkeeping). `POSIX_SPAWN_SETSID` makes the
    returned pid a session leader, `pgid == pid`, the same property
    `SubprocessLauncher`'s `createSession` gives a real spawn: a group-directed
    teardown in a test can then never reach outside this one process, in
    particular never the test runner's own group. The process's lifetime is
    not tied to the test process, so every caller must kill it explicitly. */
func spawnSurvivor() throws -> pid_t {
    try spawnReapedSessionLeader(["/bin/sh", "-c", "sleep 30"])
}

/** `argv` as a session leader nothing supervises, reaped the moment it exits,
    its stdout on `stdoutFD` when given (as `spawnBare`). The caller owns
    killing it. */
func spawnReapedSessionLeader(_ argv: [String], stdoutFD: Int32? = nil) throws -> pid_t {
    let pid = try spawnBare(argv, flags: POSIX_SPAWN_SETSID, stdoutFD: stdoutFD)
    /** `swift-subprocess` reaps its own children as part of awaiting their
        termination status; a bare `posix_spawn` here has no one else doing
        that. Without a reaper, a test's `kill(pid, 0)` liveness check can
        never observe the teardown it exists to prove: a zombie still answers
        that call with success until something calls `waitpid` on it. */
    let reaper = Thread {
        var reapedStatus: Int32 = 0
        waitpid(pid, &reapedStatus, 0)
    }
    reaper.start()
    return pid
}

/** A pipe for a spawned root's stdout: the test reads the read end, passes
    the write end as `stdoutFD`, and closes the write end once the spawn has
    happened. Both ends are close-on-exec, so no other spawn inherits them. */
func makeOutputPipe() throws -> (read: Int32, write: Int32) {
    var fds: [Int32] = [0, 0]
    try #require(pipe(&fds) == 0)
    for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    return (fds[0], fds[1])
}

/** The pid a fixture prints as a whole `<label> pid <n>` line (`grandchild`,
    `setsid listener`), read from `fd`. Stops at that line rather than end of
    file, since the fixture keeps the same stdout open for as long as it
    lives; nil if every writer closes first or nothing arrives within
    `limit`, so a fixture that holds stdout open without printing fails the
    test rather than hanging it. */
func readPrintedPid(_ label: String, from fd: Int32, within limit: Duration = .seconds(10)) -> pid_t? {
    let marker = "\(label) pid "
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: limit)
    var text = ""
    var buffer = [UInt8](repeating: 0, count: 4096)
    while true {
        let completeLines = text.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        for line in completeLines where line.hasPrefix(marker) {
            if let pid = pid_t(line.dropFirst(marker.count)) { return pid }
        }
        let remaining = clock.now.duration(to: deadline)
        guard remaining > .zero else { return nil }
        let (seconds, attoseconds) = remaining.components
        let milliseconds = Int32(clamping: seconds * 1000 + attoseconds / 1_000_000_000_000_000)
        var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&poller, 1, max(1, milliseconds)) > 0 else { return nil }
        let count = read(fd, &buffer, buffer.count)
        guard count > 0 else { return nil }
        text += String(decoding: buffer.prefix(count), as: UTF8.self)
    }
}

/** `readPrintedPid` from async code: the read blocks until the fixture
    prints, so it runs off the pool. Swift picks this form in any async
    context, so a test that forgets `await` does not compile. */
func readPrintedPid(_ label: String, from fd: Int32) async -> pid_t? {
    await offPool { readPrintedPid(label, from: fd) }
}

// MARK: - Polling

/** The supervisor's status once its phase is `phase`, or its latest status
    when `limit` elapses first, so the caller's own `#expect` names what it
    saw. */
func awaitPhase(
    _ supervisor: ServerSupervisor, _ phase: ServerPhase, within limit: Duration = .seconds(5)
) async throws -> ServerStatus {
    var latest = await supervisor.status()
    _ = try await eventually(within: limit) {
        latest = await supervisor.status()
        return latest.phase == phase
    }
    return latest
}

/** The pid a fixture printed as a whole `<label> pid <n>` line (`grandchild`,
    `setsid listener`) into the file at `url`, once it appears within
    `limit`; a line still being written does not count. */
func printedPid(_ label: String, in url: URL, within limit: Duration = .seconds(5)) async throws -> pid_t? {
    let marker = "\(label) pid "
    return try await firstAnswer(within: limit) {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        guard let range = text.range(of: marker) else { return nil }
        let rest = text[range.upperBound...]
        let digits = rest.prefix { $0.isNumber }
        guard rest.dropFirst(digits.count).first == "\n" else { return nil }
        return pid_t(digits)
    }
}

// MARK: - Router over scratch paths

extension DirectaPaths {
    /** A data and logs root side by side inside `base`. */
    static func scratch(in base: URL) -> DirectaPaths {
        DirectaPaths(dataDir: base.appending(path: "data"), logsDir: base.appending(path: "logs"))
    }
}

/** A data and logs root plus one project directory, all inside the current
    test's `TemporaryTree`. */
struct RouterEnv {
    let paths: DirectaPaths
    /** A real directory: a spawned child chdirs into it. */
    let project: String

    /** A second real directory named `name` beside `project`, for a test that
        needs two checkouts of one repository. */
    func sibling(named name: String) throws -> String {
        let url = URL(fileURLWithPath: project).deletingLastPathComponent().appending(path: name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }
}

func makeRouterEnv(named name: String, project: String = "proj") throws -> RouterEnv {
    let base = try TemporaryTree.directory(named: name)
    let projectURL = base.appending(path: project)
    try FileManager.default.createDirectory(at: projectURL, withIntermediateDirectories: true)
    return RouterEnv(paths: .scratch(in: base), project: projectURL.path)
}

extension Router {
    /** The decoded response to one wire request, exactly as a client reads it. */
    func response<P: Codable & Sendable, R: Codable & Sendable>(
        _ method: WireMethod, _ params: P, _: R.Type = R.self
    ) async throws -> WireResponse<R> {
        let line = try NDJSON.encodeLine(WireRequest(id: "t", method: method.rawValue, params: params))
        let data = await handle(line: line)
        return try JSONCoding.decoder().decode(WireResponse<R>.self, from: data)
    }

    /** The result of a request expected to succeed; a refusal throws its
        `WireError`, so the failing test names the daemon's own reason. */
    func call<P: Codable & Sendable, R: Codable & Sendable>(
        _ method: WireMethod, _ params: P, _ expecting: R.Type = R.self
    ) async throws -> R {
        try await attempt(method, params, expecting).get()
    }

    /** The result, or the `WireError` the daemon refused with, for a request
        that may fail. */
    func attempt<P: Codable & Sendable, R: Codable & Sendable>(
        _ method: WireMethod, _ params: P, _ expecting: R.Type = R.self
    ) async throws -> Result<R, WireError> {
        let decoded = try await response(method, params, expecting)
        if decoded.ok, let result = decoded.result { return .success(result) }
        return .failure(decoded.error ?? WireError(code: .internalError, message: "no result"))
    }
}

/** The `stopped` events recorded for `project` once one carries `detail`
    (any, when nil), or nil when none does within `limit`. A supervisor the
    router already dropped posts this event after its last log write and has
    its state write refused, so awaiting it is how a test whose stop gave up
    makes sure nothing writes into its tree after it returns. */
func awaitStoppedEvents(
    _ router: Router, project: String, detail: String? = nil, within limit: Duration = .seconds(5)
) async throws -> [EventRecord]? {
    try await firstAnswer(within: limit) {
        let stopped = try await router.call(
            .eventsQuery, EventsQueryParams(project: project), EventsQueryResult.self
        ).events.filter { $0.kind == .stopped }
        return stopped.contains { detail == nil || $0.detail == detail } ? stopped : nil
    }
}

// MARK: - Latches

/** A one-shot latch: `wait` suspends until `open`, then every waiter, and
    every later `wait`, gets the opened value. A second `open` is ignored.
    `open` is synchronous so a test can open every gate it holds a job on from
    a `defer`: the scope's exit then cannot be stuck behind a job that waits on
    the gate, however the test ends. Declare that `defer` after the `async let`
    or `Task` that waits, because a scope tears down in reverse order and an
    earlier `defer` would run after the implicit await on the job. */
final class Latch<Value: Sendable>: Sendable {
    private struct State {
        var value: Value?
        var waiters: [CheckedContinuation<Value, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func open(_ value: Value) {
        let pending = state.withLock { state -> [CheckedContinuation<Value, Never>] in
            guard state.value == nil else { return [] }
            state.value = value
            defer { state.waiters = [] }
            return state.waiters
        }
        for waiter in pending { waiter.resume(returning: value) }
    }

    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            let opened = state.withLock { state -> Value? in
                if let value = state.value { return value }
                state.waiters.append(continuation)
                return nil
            }
            if let opened { continuation.resume(returning: opened) }
        }
    }
}

extension Latch where Value == Void {
    func open() { open(()) }
}

/** Holds a launcher's spawn report until the test opens it. */
typealias SpawnGate = Latch<Void>

/** Resolves every `outcome()` once `signal(_:)` is called (at once, for a call
    made after), so a test controls exactly when a fake child "exits" without
    tying that to a real process death. Counts calls so a test can tell
    "waiting on the exit" apart from "never asked". `signal` is synchronous
    (see `Latch`), so a test opens the gate from a `defer`. */
actor AdoptGate {
    private(set) var callCount = 0
    private let called = Latch<Void>()
    private let exit = Latch<ProcessOutcome>()

    func outcome() async -> ProcessOutcome {
        callCount += 1
        called.open()
        return await exit.wait()
    }

    nonisolated func signal(_ outcome: ProcessOutcome) {
        exit.open(outcome)
    }

    /** Returns once `outcome()` has been called at least once. */
    func awaitFirstCall() async {
        await called.wait()
    }
}

// MARK: - Fake launchers

/** A fake whose `run` is a real spawn through `inner`. */
protocol ForwardsRun: ProcessLauncher {
    var inner: any ProcessLauncher { get }
}

extension ForwardsRun {
    func run(
        argv: [String], capture: SpawnCapture, cwd: String?, environment: [String: String],
        onExitedBeforeWatch: @escaping @Sendable (pid_t?) async -> Void,
        onSpawn: @escaping @Sendable (pid_t) async -> Void
    ) async -> ProcessOutcome {
        await inner.run(
            argv: argv, capture: capture, cwd: cwd, environment: environment,
            onExitedBeforeWatch: onExitedBeforeWatch, onSpawn: onSpawn)
    }
}

/** A fake that refuses every adoption, so recovery bounces instead. */
protocol NeverAdopts: ProcessLauncher {}

extension NeverAdopts {
    func prepareAdopt(pid: pid_t) -> Bool { false }

    func adopt(pid: pid_t, label: String) async -> ProcessOutcome {
        .spawnFailed(SpawnError(message: "\(Self.self) never adopts"))
    }
}

/** `run` spawns for real so the bounce+respawn fallback still has something
    to start; `adopt` is fully test-controlled through `gate`, which is what
    lets a test observe "adopted, not yet exited" independent of the real
    process the adopted pid names. */
struct FakeAdoptLauncher: ForwardsRun {
    let gate: AdoptGate
    let inner: any ProcessLauncher = SubprocessLauncher()

    func prepareAdopt(pid: pid_t) -> Bool { true }

    func adopt(pid: pid_t, label: String) async -> ProcessOutcome {
        await gate.outcome()
    }
}

/** A launchd child job whose exit watch cannot be armed (the pid died between
    the job listing and the arm, or the kernel refused the registration):
    `prepareAdopt` refuses every pid, while `run` spawns for real so the
    bounce+respawn fallback has something to start. Counts `prepareAdopt`
    calls so a test can tell "refused" apart from "never asked". */
final class UnwatchableAdoptLauncher: ForwardsRun {
    let inner: any ProcessLauncher = SubprocessLauncher()
    private let prepareCalls = OSAllocatedUnfairLock(initialState: 0)

    var prepareCallCount: Int { prepareCalls.withLock { $0 } }

    func prepareAdopt(pid: pid_t) -> Bool {
        prepareCalls.withLock { $0 += 1 }
        return false
    }

    func adopt(pid: pid_t, label: String) async -> ProcessOutcome {
        Issue.record("adopt(pid:label:) ran after prepareAdopt refused pid \(pid)")
        return .spawnFailed(SpawnError(message: "adopt after a refused prepareAdopt"))
    }
}

/** The launchd shape of a command that exits before its exit watch is armed,
    without a live launchd job: writes `stderrText` to the capture, reports
    the pid `reported` names through `onExitedBeforeWatch` (never `onSpawn`),
    and returns the status-unknown outcome `LaunchdJobLauncher` reports for
    that case. The narrow path never signals the pid, and neither case can
    name a live process even if it did. */
struct ExitedBeforeWatchLauncher: NeverAdopts {
    enum ReportedPid: CaseIterable, Sendable {
        /** Past the kernel's pid range, so no process can have it. */
        case beyondThePidRange
        /** The job launchd never showed a pid for. */
        case neverShown

        var pid: pid_t? {
            switch self {
            case .beyondThePidRange: Int32.max
            case .neverShown: nil
            }
        }
    }

    let reported: ReportedPid
    let stderrText: String

    func run(
        argv: [String], capture: SpawnCapture, cwd: String?, environment: [String: String],
        onExitedBeforeWatch: @escaping @Sendable (pid_t?) async -> Void,
        onSpawn: @escaping @Sendable (pid_t) async -> Void
    ) async -> ProcessOutcome {
        let bytes = Array(stderrText.utf8)
        let written = bytes.withUnsafeBytes { write(capture.stderrFD, $0.baseAddress, $0.count) }
        guard written == bytes.count else {
            return .spawnFailed(SpawnError(message: "could not write the fake child's stderr"))
        }
        await onExitedBeforeWatch(reported.pid)
        return .exitedStatusUnknown
    }
}

/** `run` reports a real, killable pid through `onSpawn` (`signalRun`'s `kill`
    calls need a real process to act on) and then blocks on `gate` exactly like
    `FakeAdoptLauncher.adopt`, independent of whether that pid is still alive:
    the deterministic stand-in for "the child exited but recordOutcome was
    never told," which is what lets a bounded wait for that outcome be tested
    without a real multi-second sleep or a race against how fast a flood
    drains. `spawnRoot` picks the real process `run` reports, a long-lived
    session leader by default. A gate stays open once signalled, so a test
    where a stop clears and a fresh run begins names `laterRunsGate`: every
    run after the first waits on it instead, and stays stuck until the test
    signals it. */
struct StuckRunLauncher: NeverAdopts {
    let gate: AdoptGate
    var laterRunsGate: AdoptGate?
    var spawnRoot: @Sendable () throws -> pid_t = spawnSurvivor
    let runs = OSAllocatedUnfairLock(initialState: 0)

    func run(
        argv: [String], capture: SpawnCapture, cwd: String?, environment: [String: String],
        onExitedBeforeWatch: @escaping @Sendable (pid_t?) async -> Void,
        onSpawn: @escaping @Sendable (pid_t) async -> Void
    ) async -> ProcessOutcome {
        let pid: pid_t
        do {
            pid = try spawnRoot()
        } catch {
            return .spawnFailed(SpawnError(message: "the stuck run's root failed to spawn: \(error)"))
        }
        await onSpawn(pid)
        let run = runs.withLock { count in
            count += 1
            return count
        }
        return await (run > 1 ? laterRunsGate ?? gate : gate).outcome()
    }
}

/** The launchd shape of a job whose pid publishes a moment after the process
    exists: the real process runs (through `SubprocessLauncher`) while
    `onSpawn` is held behind `gate`, so the supervisor sits in `.starting` with
    no pid. Records every spawned pid so a test can check (and clean up) the
    process itself. */
final class DelayedSpawnLauncher: NeverAdopts {
    let gate: SpawnGate
    private let inner: any ProcessLauncher = SubprocessLauncher()
    private let spawned = OSAllocatedUnfairLock(initialState: [pid_t]())

    init(gate: SpawnGate) {
        self.gate = gate
    }

    var pids: [pid_t] { spawned.withLock { $0 } }

    func run(
        argv: [String], capture: SpawnCapture, cwd: String?, environment: [String: String],
        onExitedBeforeWatch: @escaping @Sendable (pid_t?) async -> Void,
        onSpawn: @escaping @Sendable (pid_t) async -> Void
    ) async -> ProcessOutcome {
        await inner.run(
            argv: argv, capture: capture, cwd: cwd, environment: environment,
            onExitedBeforeWatch: onExitedBeforeWatch,
            onSpawn: { [gate, spawned] pid in
                spawned.withLock { $0.append(pid) }
                await gate.wait()
                await onSpawn(pid)
            })
    }

    /** The first pid `run` spawned, once it has, within `limit`. */
    func firstPid(within limit: Duration) async throws -> pid_t? {
        try await firstAnswer(within: limit) { pids.first }
    }
}

// MARK: - Ports

enum TestPorts {
    static let bases = [45000, 46000, 47000, 48000]
    static let span = 1000
    static let leaseDeadline = Duration.seconds(120)
    static let leaseRetryMicroseconds: useconds_t = 100_000
    static let probeTimeoutMs = 50

    struct BlockChoice: Equatable {
        var heldPorts: [Int]
        var leased: Range<Int>?
        var leasedByOtherRuns: [Int]
    }

    static let range: Range<Int> = lease()

    static var reserved: Range<Int> {
        (bases.min() ?? 0)..<((bases.max() ?? 0) + span)
    }

    static func port(_ offset: Int) -> Int { range.lowerBound + offset }

    static func lockPath(base: Int) -> String { "/tmp/directa-test-ports-\(base).lock" }

    static func chooseBlock(
        bases: [Int], span: Int, tryLock: (Int) -> Bool, unlock: (Int) -> Void, isHeld: (Int) -> Bool
    ) -> BlockChoice {
        var choice = BlockChoice(heldPorts: [], leased: nil, leasedByOtherRuns: [])
        for base in bases {
            guard tryLock(base) else {
                choice.leasedByOtherRuns.append(base)
                continue
            }
            if let firstHeld = (base..<(base + span)).first(where: isHeld) {
                unlock(base)
                choice.heldPorts.append(firstHeld)
                continue
            }
            choice.leased = base..<(base + span)
            return choice
        }
        return choice
    }

    static func isHeld(_ outcome: LoopbackProbe.Outcome) -> Bool {
        switch outcome {
        case .listening, .timedOut: true
        case .failed, .refused: false
        }
    }

    static func exhaustedMessage(_ choice: BlockChoice, waited: Duration) -> String {
        let held = choice.heldPorts.map(String.init).joined(separator: ", ")
        let others = choice.leasedByOtherRuns.map(String.init).joined(separator: ", ")
        return
            "no test port block became free in \(waited): ports held by other programs: [\(held)]; blocks leased by other test runs: [\(others)]. Name a port's owner with `lsof -nP -iTCP:<port> -sTCP:LISTEN` and ask them to stop it, or wait for the other test runs to end."
    }

    private static func lease() -> Range<Int> {
        let clock = ContinuousClock()
        let started = clock.now
        while true {
            var descriptors: [Int: Int32] = [:]
            let choice = chooseBlock(
                bases: bases, span: span,
                tryLock: { base in
                    let descriptor = open(lockPath(base: base), O_RDONLY | O_CREAT | O_CLOEXEC, 0o644)
                    guard descriptor >= 0 else { return false }
                    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                        close(descriptor)
                        return false
                    }
                    descriptors[base] = descriptor
                    return true
                },
                unlock: { base in
                    if let descriptor = descriptors.removeValue(forKey: base) { close(descriptor) }
                },
                isHeld: { port in
                    isHeld(LoopbackProbe.probe(port: port, timeoutMs: probeTimeoutMs))
                })
            if let leased = choice.leased { return leased }
            let waited = clock.now - started
            if waited >= leaseDeadline { fatalError(exhaustedMessage(choice, waited: waited)) }
            usleep(leaseRetryMicroseconds)
        }
    }
}

// MARK: - Fixture server

/** Path to the built fixture-server, or nil when it has not been built.

    Touching this also reaps strays exactly once per test process; see
    `strayFixturesReaped`. Every suite that spawns a fixture goes through here,
    so there is no separate step to forget. */
func fixtureServerExecutable() -> String? {
    _ = strayFixturesReaped
    return fixtureServerBinaryPath()
}

/** The lookup on its own, with no reaping, so the reaper can find the binary it
    is matching against without recursing back into itself. */
private func fixtureServerBinaryPath() -> String? {
    let candidates = [
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appending(path: ".build/debug/fixture-server"),
        URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appending(path: ".build/debug/fixture-server"),
    ]
    return candidates.map(\.path).first { FileManager.default.isExecutableFile(atPath: $0) }
}

/** A Swift global initializes lazily and exactly once, which is the whole
    mechanism: the first suite to ask for the fixture pays for the sweep and
    every later one gets the cached value. */
private let strayFixturesReaped: Bool = {
    reapStrayProcesses()
    return true
}()

/** Kills processes a run left behind when it was interrupted before it could
    stop them: fixture-servers, and the shells and children a test spawned
    inside its temporary tree.

    A supervised child outliving its daemon is deliberate product behavior, not
    a leak, so the cleanup belongs to whoever spawned it. When a run is killed
    part way that owner is gone, and the next run to lease the block fails
    somewhere unrelated with `port-held` naming a pid nothing is tracking.

    Two rules, each requiring the parent to be gone (`ppid == 1`), so a process
    some live parent still owns is left to it. A fixture is reaped when its
    command line names a port in the block this process leased, and no other
    live run can be using that block; smoke.sh's fixtures use their own ranges
    and are deliberately orphaned by its daemon-kill assertions. A process is
    reaped as run-tree leftover when its command line names a tree under a run
    root whose owner is gone (see `runOwnerIsGone`). A live run's orphans, which
    a test may orphan on purpose, are never in that set. */
private func reapStrayProcesses() {
    let processes = runningProcesses()
    let binary = fixtureServerBinaryPath().map { ($0 as NSString).lastPathComponent }
    let deadRuns = Set(processes.filter { $0.parent == 1 }.compactMap { runName(of: $0.command) })
        .filter(runOwnerIsGone)
    var killed: [pid_t] = []
    for candidate in processes
    where shouldReapStray(
        command: candidate.command, parent: candidate.parent, binaryName: binary, ports: TestPorts.range,
        deadRunRoots: deadRuns)
    {
        kill(candidate.pid, SIGKILL)
        killed.append(candidate.pid)
    }
    /** Waits for the kernel to actually tear them down. SIGKILL returns
        immediately but the listening socket outlives the call by a moment, and
        a suite spawning straight afterwards would race it and fail with
        `port-held` naming a pid this had just killed. */
    let reapedBy = ContinuousClock.now + .seconds(2)
    while !killed.isEmpty, ContinuousClock.now < reapedBy {
        killed = killed.filter { kill($0, 0) == 0 }
        if killed.isEmpty { break }
        usleep(20_000)
    }
}

/** The decision on its own, so both halves are testable without spawning
    anything: the ones it must kill and, more importantly, the ones it must
    not. A nil `binaryName` means no fixture binary was built, so the fixture
    rule matches nothing. `deadRunRoots` holds run-root names (see
    `runName(of:)`) whose owner is gone. */
func shouldReapStray(
    command: String, parent: pid_t, binaryName: String?, ports: Range<Int>,
    deadRunRoots: Set<String> = []
) -> Bool {
    guard parent == 1 else { return false }
    return isStrayFixture(command: command, binaryName: binaryName, ports: ports)
        || namesDeadRunTree(command: command, deadRunRoots: deadRunRoots)
}

private func isStrayFixture(command: String, binaryName: String?, ports: Range<Int>) -> Bool {
    /** Matched by name rather than by absolute path: a fixture launched
        through a relative path appears in `ps` exactly as invoked, so a
        full-path match would skip it without a sound. */
    guard let binaryName, command.contains(binaryName) else { return false }
    return command.split(separator: " ").compactMap { Int($0) }.contains(where: ports.contains)
}

/** The name TemporaryTree gives every tree it creates. Mirrors the literal in
    Tests/DirectaTestSupport/TemporaryTree.swift, which this file does not own. */
private let temporaryTreePrefix = "directa-test-"

/** The name `make test` gives each run's root (its `mktemp` template). */
private let runRootPrefix = "directa-run."

/** The file `make test` writes into a run's root with its own shell's pid. A
    run whose pid is gone was killed, so its leftover processes are stray. */
private let runOwnerFileName = ".owner"

/** The name of the `make test` run root a tree path sits under, or nil for
    anything else. The root must sit directly in the macOS per-user temporary
    directory (its parent folder is `T`), so a look-alike folder in a user's own
    files never matches. A tree under the default temporary directory (a run
    without make) has no run root, so nothing proves its owner is gone, and it
    is never reaped as a leftover. */
func runName(of command: String) -> String? {
    guard let treeStart = command.range(of: "/" + temporaryTreePrefix) else { return nil }
    let components = command[..<treeStart.lowerBound].split(separator: "/")
    guard components.count >= 2, components[components.count - 2] == "T",
        let name = components.last, name.hasPrefix(runRootPrefix)
    else { return nil }
    return String(name)
}

private func namesDeadRunTree(command: String, deadRunRoots: Set<String>) -> Bool {
    guard let name = runName(of: command) else { return false }
    return deadRunRoots.contains(name)
}

/** True only when the run's owner pid names no live process. A missing or
    unreadable owner file, or a pid this process may not signal, counts as
    alive, so a run this check cannot prove dead is never reaped. */
private func runOwnerIsGone(run name: String) -> Bool {
    guard let userTemp = darwinUserTempDirectory() else { return false }
    let file = URL(fileURLWithPath: userTemp, isDirectory: true).appending(path: name).appending(path: runOwnerFileName)
    guard let text = try? String(contentsOf: file, encoding: .utf8),
        let owner = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), owner > 0
    else { return false }
    return kill(owner, 0) == -1 && errno == ESRCH
}

/** The per-user temporary directory `make test` creates its run roots under, read
    from the same `confstr` value Foundation uses on Darwin. */
private func darwinUserTempDirectory() -> String? {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count) > 0 else { return nil }
    let end = buffer.firstIndex(of: 0) ?? buffer.count
    return String(decoding: buffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private struct RunningProcess {
    let command: String
    let parent: pid_t
    let pid: pid_t
}

/** `ps` rather than the sysctl sweep in DirectaDaemonCore, because the full
    command line is the thing being matched and `kinfo_proc` does not carry it.
    A bare spawn reaped with `waitpid` rather than Foundation's `Process`,
    whose `waitUntilExit` spins a run loop on whichever cooperative thread
    first asks for the fixture. An empty list when `ps` cannot run, which only
    means nothing is reaped. */
private func runningProcesses() -> [RunningProcess] {
    guard let text = try? captureOutput(["/bin/ps", "-A", "-ww", "-o", "pid=,ppid=,command="]) else { return [] }
    return text.split(separator: "\n").compactMap { line in
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 3, let pid = pid_t(fields[0]), let parent = pid_t(fields[1])
        else { return nil }
        return RunningProcess(
            command: fields.dropFirst(2).joined(separator: " "), parent: parent, pid: pid)
    }
}

// MARK: - Probe test doubles

/** Answers every healthcheck as passing, whatever listens. */
struct PassingProber: HealthProber {
    func probe(_ check: EffectiveHealthcheck) async -> HealthProbeOutcome { .pass }
}

/** A port probe that reports every port free and fires one status read through
    the router per probe, so a read lands exactly where the probe is asked: in
    a restart, between the stop and the spawn. A read's own probes (latent
    conflict checks) do not fire another. */
final class StatusReadingProbe: Sendable {
    private struct State {
        var armed = false
        var project = ""
        var reading = false
        var reads = 0
        var router: Router?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var reads: Int { state.withLock { $0.reads } }

    var probe: PortProbe {
        PortProbe(isListening: { [self] _ in
            await readStatus()
            return false
        })
    }

    func arm() {
        state.withLock { $0.armed = true }
    }

    func attach(router: Router, project: String) {
        state.withLock {
            $0.project = project
            $0.router = router
        }
    }

    private func readStatus() async {
        let target = state.withLock { state -> (Router, String)? in
            guard state.armed, !state.reading, let router = state.router else { return nil }
            state.reading = true
            return (router, state.project)
        }
        guard let (router, project) = target else { return }
        do {
            _ = try await router.call(
                .serverStatus, ProjectParams(name: "db", project: project), ServerListResult.self)
        } catch {
            Issue.record("the status read in the stopped gap failed: \(error)")
        }
        state.withLock {
            $0.reading = false
            $0.reads += 1
        }
    }
}

/** The port probe of a stop-then-spawn test, scripted around the first run's
    process: while that process is alive the ports read free (the pre-checks
    pass), and once it is gone a stand-in listener holds them for
    `pollsBeforeLeaving` probes (forever by default). `listenerInfo` names
    the stand-in: the first run's own pid or a pid outside it. With
    `listensFromWatch` the stand-in listens from the moment `watch` names the
    first run, so it is already there before any stop: the shape of a process
    that shares the port with the run. */
final class LingeringListener: Sendable {
    enum Reported { case outsider, stoppedRun }

    private struct State {
        var firstRun: pid_t?
        var polls = 0
    }

    private let listensFromWatch: Bool
    private let pollsBeforeLeaving: Int
    private let reports: Reported
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(listensFromWatch: Bool = false, pollsBeforeLeaving: Int = .max, reports: Reported) {
        self.listensFromWatch = listensFromWatch
        self.pollsBeforeLeaving = pollsBeforeLeaving
        self.reports = reports
    }

    /** Probes answered while the stand-in held the ports. */
    var polls: Int { state.withLock { $0.polls } }

    var probe: PortProbe {
        PortProbe(
            isListening: { [self] _ in listening() },
            isProcessRunning: { [self] identity in
                if reports == .stoppedRun, identity.pid == reportedPid { return true }
                return ProcessTree.isRunning(identity)
            },
            listenerInfo: { [self] _ in (pid: Int(reportedPid), command: "stand-in listener") })
    }

    var reportedPid: pid_t {
        switch reports {
        case .outsider: getpid()
        case .stoppedRun: state.withLock { $0.firstRun } ?? 0
        }
    }

    func watch(pid: pid_t) {
        state.withLock { $0.firstRun = pid }
    }

    private func listening() -> Bool {
        state.withLock { state in
            guard let pid = state.firstRun else { return false }
            if listensFromWatch { return true }
            guard kill(pid, 0) != 0 else { return false }
            state.polls += 1
            return state.polls <= pollsBeforeLeaving
        }
    }
}
