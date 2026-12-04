import Darwin
import DirectaKit
import DirectaTestSupport
import Foundation
import Testing
import os

@testable import DirectaDaemonCore

let testLaunchdJobLabelPrefix = "dev.quantizor.directa.test-job."

let unissuedUniqueID = UInt64.max

func testLaunchdJobLauncher() -> LaunchdJobLauncher {
    LaunchdJobLauncher(labelPrefix: testLaunchdJobLabelPrefix)
}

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

func spawnSurvivor() throws -> pid_t {
    try spawnReapedSessionLeader(["/bin/sh", "-c", "sleep 30"])
}

func spawnReapedSessionLeader(_ argv: [String], stdoutFD: Int32? = nil) throws -> pid_t {
    let pid = try spawnBare(argv, flags: POSIX_SPAWN_SETSID, stdoutFD: stdoutFD)
    let reaper = Thread {
        var reapedStatus: Int32 = 0
        waitpid(pid, &reapedStatus, 0)
    }
    reaper.start()
    return pid
}

func makeOutputPipe() throws -> (read: Int32, write: Int32) {
    var fds: [Int32] = [0, 0]
    try #require(pipe(&fds) == 0)
    for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
    return (fds[0], fds[1])
}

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

func readPrintedPid(_ label: String, from fd: Int32) async -> pid_t? {
    await offPool { readPrintedPid(label, from: fd) }
}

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

extension DirectaPaths {
    static func scratch(in base: URL) -> DirectaPaths {
        DirectaPaths(dataDir: base.appending(path: "data"), logsDir: base.appending(path: "logs"))
    }
}

struct RouterEnv {
    let paths: DirectaPaths
    let project: String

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
    func response<P: Codable & Sendable, R: Codable & Sendable>(
        _ method: WireMethod, _ params: P, _: R.Type = R.self
    ) async throws -> WireResponse<R> {
        let line = try NDJSON.encodeLine(WireRequest(id: "t", method: method.rawValue, params: params))
        let data = await handle(line: line)
        return try JSONCoding.decoder().decode(WireResponse<R>.self, from: data)
    }

    func call<P: Codable & Sendable, R: Codable & Sendable>(
        _ method: WireMethod, _ params: P, _ expecting: R.Type = R.self
    ) async throws -> R {
        try await attempt(method, params, expecting).get()
    }

    func attempt<P: Codable & Sendable, R: Codable & Sendable>(
        _ method: WireMethod, _ params: P, _ expecting: R.Type = R.self
    ) async throws -> Result<R, WireError> {
        let decoded = try await response(method, params, expecting)
        if decoded.ok, let result = decoded.result { return .success(result) }
        return .failure(decoded.error ?? WireError(code: .internalError, message: "no result"))
    }
}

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

typealias SpawnGate = Latch<Void>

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

    func awaitFirstCall() async {
        await called.wait()
    }
}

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

protocol NeverAdopts: ProcessLauncher {}

extension NeverAdopts {
    func prepareAdopt(pid: pid_t) -> Bool { false }

    func adopt(pid: pid_t, label: String) async -> ProcessOutcome {
        .spawnFailed(SpawnError(message: "\(Self.self) never adopts"))
    }
}

struct FakeAdoptLauncher: ForwardsRun {
    let gate: AdoptGate
    let inner: any ProcessLauncher = SubprocessLauncher()

    func prepareAdopt(pid: pid_t) -> Bool { true }

    func adopt(pid: pid_t, label: String) async -> ProcessOutcome {
        await gate.outcome()
    }
}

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

struct ExitedBeforeWatchLauncher: NeverAdopts {
    enum ReportedPid: CaseIterable, Sendable {
        case beyondThePidRange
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

    func firstPid(within limit: Duration) async throws -> pid_t? {
        try await firstAnswer(within: limit) { pids.first }
    }
}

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

func fixtureServerExecutable() -> String? {
    _ = strayFixturesReaped
    return fixtureServerBinaryPath()
}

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

private let strayFixturesReaped: Bool = {
    reapStrayProcesses()
    return true
}()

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
    let reapedBy = ContinuousClock.now + .seconds(2)
    while !killed.isEmpty, ContinuousClock.now < reapedBy {
        killed = killed.filter { kill($0, 0) == 0 }
        if killed.isEmpty { break }
        usleep(20_000)
    }
}

func shouldReapStray(
    command: String, parent: pid_t, binaryName: String?, ports: Range<Int>,
    deadRunRoots: Set<String> = []
) -> Bool {
    guard parent == 1 else { return false }
    return isStrayFixture(command: command, binaryName: binaryName, ports: ports)
        || namesDeadRunTree(command: command, deadRunRoots: deadRunRoots)
}

private func isStrayFixture(command: String, binaryName: String?, ports: Range<Int>) -> Bool {
    guard let binaryName, command.contains(binaryName) else { return false }
    return command.split(separator: " ").compactMap { Int($0) }.contains(where: ports.contains)
}

private let temporaryTreePrefix = "directa-test-"

private let runRootPrefix = "directa-run."

private let runOwnerFileName = ".owner"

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

private func runOwnerIsGone(run name: String) -> Bool {
    guard let userTemp = darwinUserTempDirectory() else { return false }
    let file = URL(fileURLWithPath: userTemp, isDirectory: true).appending(path: name).appending(path: runOwnerFileName)
    guard let text = try? String(contentsOf: file, encoding: .utf8),
        let owner = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), owner > 0
    else { return false }
    return kill(owner, 0) == -1 && errno == ESRCH
}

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

struct PassingProber: HealthProber {
    func probe(_ check: EffectiveHealthcheck) async -> HealthProbeOutcome { .pass }
}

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
