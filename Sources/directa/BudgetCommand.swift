import ArgumentParser
import Darwin
import DirectaKit
import Dispatch
import Foundation
import os

/** CLI value for `--priority` on `budget run` and `budget hold`. */
enum BudgetPriorityOption: String, ExpressibleByArgument, CaseIterable {
    case auto
    case fast
    case normal

    var wireValue: BudgetPriority? {
        switch self {
        case .auto: nil
        case .fast: .fast
        case .normal: .normal
        }
    }
}

/** Machine-wide memory and CPU budget commands (`directa budget run|hold|status|set`). */
struct BudgetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "budget",
        abstract: "Coordinate heavy commands under a machine-wide memory and CPU budget.",
        subcommands: [BudgetRun.self, BudgetHold.self, BudgetStatus.self, BudgetSet.self],
        defaultSubcommand: BudgetStatus.self
    )
}

/** Runs a command under a socket-bound machine budget lease. */
struct BudgetRun: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Wait for a machine budget lease, run a command, and release on exit."
    )

    @OptionGroup var global: GlobalOptions

    @Option(name: .customLong("mb"), help: "Estimated peak memory in MB (1..1048576).")
    var memoryMb: Int

    @Option(name: .customLong("kind"), help: "Workload kind (e.g. test, typecheck, build).")
    var kind = "run"

    @Option(name: .customLong("label"), help: "Human label for status and wait lines.")
    var label: String?

    @Option(name: .customLong("checkout"), help: "Checkout directory for status and wait lines.")
    var checkout: String?

    @Option(
        name: .customLong("priority"),
        help: "Scheduling lane: auto (default, fast when --mb fits the small-job cap), fast, or normal."
    )
    var priority: BudgetPriorityOption = .auto

    @Option(name: .customLong("workers-min"), help: "Minimum workers when scaling.")
    var workersMin: Int?

    @Option(name: .customLong("workers-max"), help: "Maximum workers when scaling.")
    var workersMax: Int?

    @Option(name: .customLong("extra-mb"), help: "Extra MB per worker above --workers-min.")
    var extraMb: Int?

    @Argument(
        parsing: .postTerminator,
        help: "Command to run under the budget lease, in the caller's cwd; everything after `--`."
    )
    var command: [String] = []

    static let maxDefaultLabelLength = 120
    static let readTimeoutSeconds: Double = 150
    static let restoreWaitSeconds: Double = 15
    static let reconnectBudgetSeconds: Double = 10

    /** Validates the worker-scaling flag group (all three together or none). */
    static func parseScale(
        workersMin: Int?, workersMax: Int?, extraMb: Int?
    ) -> Result<BudgetWorkerScale?, WireError> {
        let count = [workersMin != nil, workersMax != nil, extraMb != nil].count { $0 }
        guard count != 0 else { return .success(nil) }
        guard let minW = workersMin, let maxW = workersMax, let extra = extraMb else {
            return .failure(
                WireError(
                    code: .usage,
                    message: "worker scaling requires --workers-min, --workers-max, and --extra-mb together"))
        }
        let scale = BudgetWorkerScale(extraMb: extra, maxWorkers: maxW, minWorkers: minW)
        if let error = scale.refusal() {
            return .failure(error)
        }
        return .success(scale)
    }

    static func resolvedLabel(explicit: String?, command: [String]) -> String {
        if let explicit, !explicit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return explicit
        }
        let joined = command.joined(separator: " ")
        if joined.count <= maxDefaultLabelLength {
            return joined
        }
        return String(joined.prefix(maxDefaultLabelLength - 1)) + "…"
    }

    static func usageError(
        memoryMb: Int,
        kind: String,
        label: String?,
        workersMin: Int?,
        workersMax: Int?,
        extraMb: Int?,
        command: [String]
    ) -> WireError? {
        guard !command.isEmpty else {
            return WireError(
                code: .usage,
                hint: "run: directa budget run --mb <N> -- <command>",
                message: "directa budget run needs a command after `--`; its own options go before it")
        }
        let scaleResult = parseScale(workersMin: workersMin, workersMax: workersMax, extraMb: extraMb)
        let scale: BudgetWorkerScale?
        switch scaleResult {
        case .success(let value):
            scale = value
        case .failure(let error):
            return error
        }
        let params = BudgetAcquireParams(
            checkout: "/",
            kind: kind,
            label: resolvedLabel(explicit: label, command: command),
            memoryMb: memoryMb,
            pid: 1,
            scale: scale)
        return params.refusal()
    }

    /** The holder is this process: `budget run` lives exactly as long as the
        command it wraps, so a lease handed to the next daemon is reclaimed
        when it exits. */
    static func acquireParams(
        checkout: String,
        command: [String],
        kind: String,
        label: String?,
        memoryMb: Int,
        priority: BudgetPriority? = nil,
        scale: BudgetWorkerScale?
    ) -> BudgetAcquireParams {
        BudgetAcquireParams(
            checkout: canonicalProjectPath(checkout),
            holderPid: Int(getpid()),
            kind: kind,
            label: resolvedLabel(explicit: label, command: command),
            memoryMb: memoryMb,
            pid: Int(getpid()),
            priority: priority,
            scale: scale)
    }

    func run() async throws {
        if let error = Self.usageError(
            memoryMb: memoryMb,
            kind: kind,
            label: label,
            workersMin: workersMin,
            workersMax: workersMax,
            extraMb: extraMb,
            command: command)
        {
            CLIRunner.fail(error, json: global.json)
        }
        let scale = try Self.parseScale(
            workersMin: workersMin, workersMax: workersMax, extraMb: extraMb
        ).get()
        let callerCwd = FileManager.default.currentDirectoryPath
        guard callerCwd.hasPrefix("/") else {
            CLIRunner.fail(GlobalOptions.goneWorkingDirectory, json: global.json)
        }
        let inherited = ProcessInfo.processInfo.environment

        if BudgetPolicy.shouldBypass(environment: inherited) {
            let env = BudgetPolicy.fallbackEnvironment(inherited: inherited, scale: scale)
            let status = await BudgetChildRunner.run(command, cwd: callerCwd, environment: env)
            Foundation.exit(status)
        }

        let params = Self.acquireParams(
            checkout: checkout ?? callerCwd,
            command: command,
            kind: kind,
            label: label,
            memoryMb: memoryMb,
            priority: priority.wireValue,
            scale: scale)

        let outcome = await Self.acquireWithFallback(
            params: params,
            bootstrap: !global.noBootstrap && !DirectaPaths.hasEnvironmentOverride(inherited),
            socketPath: DirectaPaths.fromEnvironment(inherited).socketPath,
            note: { CLIRunner.note($0) })

        switch outcome {
        case .leased(let client, let result):
            if let ancestorPid = result.joinedAncestorPid {
                CLIRunner.note(
                    "\(BudgetPolicy.waitLinePrefix) warning: joined ancestor lease (pid \(ancestorPid)) because \(BudgetPolicy.leaseEnvironmentKey) did not reach this process."
                )
            }
            let env = BudgetPolicy.leasedEnvironment(
                inherited: inherited,
                leaseId: result.leaseId,
                workers: result.workers,
                scale: scale)
            let status = await BudgetChildRunner.run(command, cwd: callerCwd, environment: env)
            if result.joinedAncestorPid == nil {
                _ = try? await client.request(
                    .budgetRelease,
                    params: BudgetReleaseParams(leaseId: result.leaseId),
                    expecting: WireEmpty.self,
                    responseTimeoutSeconds: 2)
            }
            await client.close()
            Foundation.exit(status)

        case .fallback(let reason):
            CLIRunner.note(reason)
            let env = BudgetPolicy.fallbackEnvironment(inherited: inherited, scale: scale)
            let status = await BudgetChildRunner.run(command, cwd: callerCwd, environment: env)
            Foundation.exit(status)
        }
    }

    enum AcquireOutcome {
        case fallback(String)
        case leased(DaemonClient, BudgetAcquireResult)
    }

    /** Connects, waits out `.daemonStarting` or mid-wait daemon restarts,
        streams `budget.waiting` lines to stderr, and falls back gracefully if
        the daemon is unavailable or predates `budget.acquire`. The reconnect
        and restore budgets cover one outage: a `budget.waiting` event on a
        new connection proves the daemon came back and requeued this client,
        so the next outage gets a fresh budget rather than what is left of the
        first one's. */
    static func acquireWithFallback(
        params: BudgetAcquireParams,
        bootstrap: Bool,
        socketPath: String,
        reconnectBudgetSeconds: Double = BudgetRun.reconnectBudgetSeconds,
        restoreWaitSeconds: Double = BudgetRun.restoreWaitSeconds,
        note: @escaping @Sendable (String) -> Void
    ) async -> AcquireOutcome {
        var didBootstrap = false
        var restoreDeadline: ContinuousClock.Instant?
        var reconnectDeadline: ContinuousClock.Instant?
        var everConnected = false

        while true {
            let client = DaemonClient(socketPath: socketPath)
            let kind = params.kind
            let label = params.label
            let connectTimeout: Double = reconnectDeadline == nil ? 10 : 2
            let sawWaiting = OSAllocatedUnfairLock(initialState: false)
            do {
                let result = try await client.requestWithEvents(
                    .budgetAcquire,
                    params: params,
                    expecting: BudgetAcquireResult.self,
                    connectTimeoutSeconds: connectTimeout,
                    readTimeoutSeconds: readTimeoutSeconds,
                    onEvent: { eventName, frame in
                        guard eventName == BudgetWireEvent.waiting else { return }
                        sawWaiting.withLock { $0 = true }
                        guard
                            let decoded = try? JSONCoding.decoder().decode(
                                WireEvent<BudgetWaitingEvent>.self, from: frame)
                        else { return }
                        note(BudgetWaitLine.format(kind: kind, label: label, event: decoded.params))
                    })
                return .leased(client, result)
            } catch let error as WireError {
                /** A completed hello handshake proves the daemon was reachable
                    before this failure (e.g. daemon restarted mid-wait). */
                if await client.didCompleteHello {
                    everConnected = true
                }
                await client.close()
                if sawWaiting.withLock({ $0 }) {
                    reconnectDeadline = nil
                    restoreDeadline = nil
                }

                if error.isUnknownMethod(.budgetAcquire) {
                    return .fallback(
                        "\(BudgetPolicy.waitLinePrefix) running daemon predates machine budget support; running without a budget lease (run: directa daemon restart)"
                    )
                }

                if error.code == .daemonStarting {
                    everConnected = true
                    let deadline =
                        restoreDeadline
                        ?? ContinuousClock.now.advanced(by: .seconds(restoreWaitSeconds))
                    restoreDeadline = deadline
                    if ContinuousClock.now < deadline {
                        try? await Task.sleep(for: .milliseconds(250))
                        continue
                    }
                    return .fallback(
                        "\(BudgetPolicy.waitLinePrefix) daemon still restoring after \(Int(restoreWaitSeconds))s; running without a budget lease (run: directa daemon status)"
                    )
                }

                if error.code == .daemonUnreachable {
                    if error.isReadTimeout {
                        return .fallback(
                            "\(BudgetPolicy.waitLinePrefix) daemon did not answer in time; running without a budget lease (run: directa daemon restart)"
                        )
                    }
                    if !everConnected, bootstrap, !didBootstrap {
                        didBootstrap = true
                        if await CLIRunner.attemptBootstrap() {
                            continue
                        }
                    }
                    if everConnected {
                        let deadline =
                            reconnectDeadline
                            ?? ContinuousClock.now.advanced(by: .seconds(reconnectBudgetSeconds))
                        reconnectDeadline = deadline
                        if ContinuousClock.now < deadline {
                            try? await Task.sleep(for: .milliseconds(250))
                            continue
                        }
                    }
                    return .fallback(
                        "\(BudgetPolicy.waitLinePrefix) daemon unreachable; running without a budget lease (run: directa daemon start)"
                    )
                }

                return .fallback(
                    "\(BudgetPolicy.waitLinePrefix) \(error.message); running without a budget lease"
                )
            } catch {
                await client.close()
                return .fallback(
                    "\(BudgetPolicy.waitLinePrefix) \(error.localizedDescription); running without a budget lease"
                )
            }
        }
    }
}

/** Acquires a machine budget lease, prints its grant to stdout, and holds the
    socket open until stdin reaches EOF or SIGINT/SIGTERM arrives. Designed for
    multi-command shell scripts and programmatic runners (Node, Python, Vitest)
    that want a socket-bound lease without wrapping a single command. */
struct BudgetHold: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hold",
        abstract: "Acquire a machine budget lease and hold it until stdin closes or SIGTERM."
    )

    @OptionGroup var global: GlobalOptions

    @Option(name: .customLong("mb"), help: "Estimated peak memory in MB (1..1048576).")
    var memoryMb: Int

    @Option(name: .customLong("kind"), help: "Workload kind (e.g. test, typecheck, build).")
    var kind = "run"

    @Option(name: .customLong("label"), help: "Human label for status and wait lines.")
    var label = "hold"

    @Option(name: .customLong("checkout"), help: "Checkout directory for status and wait lines.")
    var checkout: String?

    @Option(name: .customLong("pid"), help: "Owner PID to record on the lease (defaults to this process).")
    var ownerPid: Int?

    @Option(
        name: .customLong("priority"),
        help: "Scheduling lane: auto (default, fast when --mb fits the small-job cap), fast, or normal."
    )
    var priority: BudgetPriorityOption = .auto

    @Option(name: .customLong("workers-min"), help: "Minimum workers when scaling.")
    var workersMin: Int?

    @Option(name: .customLong("workers-max"), help: "Maximum workers when scaling.")
    var workersMax: Int?

    @Option(name: .customLong("extra-mb"), help: "Extra MB per worker above --workers-min.")
    var extraMb: Int?

    static func usageError(
        memoryMb: Int,
        kind: String,
        label: String,
        ownerPid: Int?,
        workersMin: Int?,
        workersMax: Int?,
        extraMb: Int?
    ) -> WireError? {
        let scaleResult = BudgetRun.parseScale(
            workersMin: workersMin, workersMax: workersMax, extraMb: extraMb)
        let scale: BudgetWorkerScale?
        switch scaleResult {
        case .success(let value):
            scale = value
        case .failure(let error):
            return error
        }
        let params = BudgetAcquireParams(
            checkout: "/",
            kind: kind,
            label: label,
            memoryMb: memoryMb,
            pid: ownerPid ?? 1,
            scale: scale)
        return params.refusal()
    }

    static func formatHumanGrant(_ result: BudgetAcquireResult) -> String {
        var lines = ["\(BudgetPolicy.leaseEnvironmentKey)=\(result.leaseId)"]
        if let workers = result.workers {
            lines.append("\(BudgetPolicy.workersEnvironmentKey)=\(workers)")
        }
        return lines.joined(separator: "\n")
    }

    static func fallbackWorkers(
        inherited: [String: String], scale: BudgetWorkerScale?
    ) -> Int? {
        guard let scale else { return nil }
        if let raw = inherited[BudgetPolicy.workersEnvironmentKey],
            let parsed = Int(raw), parsed > 0
        {
            return parsed
        }
        return scale.minWorkers
    }

    /** The holder is this process, not the `--pid` owner: the hold ends when
        this process does, so a lease handed to the next daemon is reclaimed
        then, while the owner still decides ancestor joins and the pid status
        shows. */
    static func acquireParams(
        checkout: String,
        kind: String,
        label: String,
        memoryMb: Int,
        ownerPid: Int?,
        priority: BudgetPriority? = nil,
        scale: BudgetWorkerScale?
    ) -> BudgetAcquireParams {
        BudgetAcquireParams(
            checkout: canonicalProjectPath(checkout),
            holderPid: Int(getpid()),
            kind: kind,
            label: label,
            memoryMb: memoryMb,
            pid: ownerPid ?? Int(getpid()),
            priority: priority,
            scale: scale)
    }

    func run() async throws {
        if let error = Self.usageError(
            memoryMb: memoryMb,
            kind: kind,
            label: label,
            ownerPid: ownerPid,
            workersMin: workersMin,
            workersMax: workersMax,
            extraMb: extraMb)
        {
            CLIRunner.fail(error, json: global.json)
        }
        let scale = try BudgetRun.parseScale(
            workersMin: workersMin, workersMax: workersMax, extraMb: extraMb
        ).get()
        let callerCwd = FileManager.default.currentDirectoryPath
        guard callerCwd.hasPrefix("/") else {
            CLIRunner.fail(GlobalOptions.goneWorkingDirectory, json: global.json)
        }
        let inherited = ProcessInfo.processInfo.environment

        if BudgetPolicy.shouldBypass(environment: inherited) {
            let leaseId =
                inherited[BudgetPolicy.leaseEnvironmentKey].flatMap { $0.isEmpty ? nil : $0 }
                ?? "bypass"
            let synthetic = BudgetAcquireResult(
                backfill: false,
                budgetMb: 0,
                leaseId: leaseId,
                memoryMb: 0,
                workers: Self.fallbackWorkers(inherited: inherited, scale: scale))
            Self.emitGrant(synthetic, json: global.json)
            await BudgetHoldWaiter.waitUntilReleased()
            return
        }

        let params = Self.acquireParams(
            checkout: checkout ?? callerCwd,
            kind: kind,
            label: label,
            memoryMb: memoryMb,
            ownerPid: ownerPid,
            priority: priority.wireValue,
            scale: scale)

        let outcome = await BudgetRun.acquireWithFallback(
            params: params,
            bootstrap: !global.noBootstrap && !DirectaPaths.hasEnvironmentOverride(inherited),
            socketPath: DirectaPaths.fromEnvironment(inherited).socketPath,
            note: { CLIRunner.note($0) })

        switch outcome {
        case .leased(let client, var result):
            if let ancestorPid = result.joinedAncestorPid {
                CLIRunner.note(
                    "\(BudgetPolicy.waitLinePrefix) warning: joined ancestor lease (pid \(ancestorPid)) because \(BudgetPolicy.leaseEnvironmentKey) did not reach this process."
                )
                if result.workers == nil {
                    result.workers = Self.fallbackWorkers(inherited: inherited, scale: scale)
                }
            }
            Self.emitGrant(result, json: global.json)
            await BudgetHoldWaiter.waitUntilReleased()
            if result.joinedAncestorPid == nil {
                _ = try? await client.request(
                    .budgetRelease,
                    params: BudgetReleaseParams(leaseId: result.leaseId),
                    expecting: WireEmpty.self,
                    responseTimeoutSeconds: 2)
            }
            await client.close()

        case .fallback(let reason):
            CLIRunner.note(reason)
            let synthetic = BudgetAcquireResult(
                backfill: false,
                budgetMb: 0,
                leaseId: "fallback",
                memoryMb: 0,
                workers: Self.fallbackWorkers(inherited: inherited, scale: scale))
            Self.emitGrant(synthetic, json: global.json)
            await BudgetHoldWaiter.waitUntilReleased()
        }
    }

    private static func emitGrant(_ result: BudgetAcquireResult, json: Bool) {
        CLIRunner.emit(result, json: json) { Self.formatHumanGrant($0) }
        fflush(stdout)
    }
}

/** Suspends off the cooperative pool until `stdin` reaches EOF or `SIGINT`/
    `SIGTERM` arrives, so a parent process that crashes or closes the pipe
    releases its `directa budget hold` lease immediately. */
enum BudgetHoldWaiter {
    static func waitUntilReleased(inputFd: Int32 = STDIN_FILENO) async {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "dev.quantizor.directa.budget.hold")
            let settled = OSAllocatedUnfairLock(initialState: false)
            let previousSigInt = signal(SIGINT, SIG_IGN)
            let previousSigTerm = signal(SIGTERM, SIG_IGN)

            let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
            let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
            let readSource = DispatchSource.makeReadSource(fileDescriptor: inputFd, queue: queue)

            let finish: @Sendable () -> Void = {
                let first = settled.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard first else { return }
                readSource.cancel()
                intSource.cancel()
                termSource.cancel()
                signal(SIGINT, previousSigInt)
                signal(SIGTERM, previousSigTerm)
                continuation.resume()
            }

            intSource.setEventHandler { finish() }
            termSource.setEventHandler { finish() }
            readSource.setEventHandler {
                var scratch = [UInt8](repeating: 0, count: 256)
                let n = Darwin.read(inputFd, &scratch, scratch.count)
                if n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN) {
                    finish()
                }
            }

            intSource.resume()
            termSource.resume()
            readSource.resume()
        }
    }
}

/** Shows machine budget capacity, health floors, live leases, and wait queue. */
struct BudgetStatus: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Show machine budget capacity, health floors, live leases, and wait queue."
    )

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        let result: BudgetStatusResult = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) {
            client in
            do {
                return try await client.request(
                    .budgetStatus, params: WireEmpty(), expecting: BudgetStatusResult.self)
            } catch let error as WireError where error.isUnknownMethod(.budgetStatus) {
                throw BudgetCommandErrors.daemonTooOld
            }
        }
        CLIRunner.emit(result, json: global.json) { status in
            BudgetStatusFormatter.format(status)
        }
    }
}

/** Persists the machine run budget percentage (10-95%) or resets to default 75%. */
struct BudgetSet: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Configure the machine run budget percentage (default 75%)."
    )

    @OptionGroup var global: GlobalOptions

    @Option(name: .customLong("percent"), help: "Usable RAM and CPU share (10..95).")
    var percent: Int?

    @Flag(name: .customLong("reset"), help: "Reset to the default 75%.")
    var reset = false

    static func usageError(percent: Int?, reset: Bool) -> WireError? {
        if reset && percent != nil {
            return WireError(
                code: .usage,
                hint: "run: directa budget set --percent 75",
                message: "pass either --percent <10-95> or --reset, not both")
        }
        if !reset && percent == nil {
            return WireError(
                code: .usage,
                hint: "run: directa budget set --percent 75",
                message: "pass --percent <10-95> or --reset")
        }
        return BudgetConfigureParams(usablePercent: reset ? nil : percent).refusal()
    }

    func run() async throws {
        if let error = Self.usageError(percent: percent, reset: reset) {
            CLIRunner.fail(error, json: global.json)
        }
        let target: Int? = reset ? nil : percent
        let result: BudgetStatusResult = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) {
            client in
            do {
                return try await client.request(
                    .budgetConfigure,
                    params: BudgetConfigureParams(usablePercent: target),
                    expecting: BudgetStatusResult.self)
            } catch let error as WireError where error.isUnknownMethod(.budgetConfigure) {
                throw BudgetCommandErrors.daemonTooOld
            }
        }
        CLIRunner.emit(result, json: global.json) { status in
            BudgetStatusFormatter.format(status)
        }
    }
}

enum BudgetCommandErrors {
    static let daemonTooOld = WireError(
        code: .versionMismatch,
        hint: "run: directa daemon restart",
        message: "the running daemon predates machine budget support")
}

/** Spawns a child command with `posix_spawn` (`POSIX_SPAWN_SETSIGDEF` so
    `SIG_IGN` in the wrapper is never inherited by the child) and awaits exit
    off the Swift cooperative pool via `DispatchSource.makeProcessSource`. */
enum BudgetChildRunner {
    static func run(_ command: [String], cwd: String, environment: [String: String]) async -> Int32 {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        _ = posix_spawn_file_actions_addchdir(&actions, cwd)

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }

        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        sigaddset(&defaultSignals, SIGINT)
        sigaddset(&defaultSignals, SIGTERM)
        posix_spawnattr_setsigdefault(&attr, &defaultSignals)

        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        posix_spawnattr_setsigmask(&attr, &emptyMask)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))

        let argvStrings = ["/usr/bin/env", "--"] + command
        let cArgv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        defer { for ptr in cArgv { free(ptr) } }

        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        let cEnvp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer { for ptr in cEnvp { free(ptr) } }

        let previousSigInt = signal(SIGINT, SIG_IGN)
        let previousSigTerm = signal(SIGTERM, SIG_IGN)

        var childPid: pid_t = 0
        let spawnRc = posix_spawn(&childPid, "/usr/bin/env", &actions, &attr, cArgv, cEnvp)
        guard spawnRc == 0, childPid > 0 else {
            signal(SIGINT, previousSigInt)
            signal(SIGTERM, previousSigTerm)
            CLIRunner.note(
                "\(BudgetPolicy.waitLinePrefix) cannot run command: \(String(cString: strerror(spawnRc)))")
            return 1
        }

        let signalQueue = DispatchQueue(label: "dev.quantizor.directa.budget.child")
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        termSource.setEventHandler {
            _ = kill(childPid, SIGTERM)
        }
        termSource.resume()

        let exitStatus = await waitForChildExit(pid: childPid, queue: signalQueue)

        termSource.cancel()
        signal(SIGINT, previousSigInt)
        signal(SIGTERM, previousSigTerm)
        return exitStatus
    }

    /** Suspends until `pid` exits without blocking any cooperative-pool thread. */
    private static func waitForChildExit(pid: pid_t, queue: DispatchQueue) async -> Int32 {
        await withCheckedContinuation { continuation in
            let settled = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable (Int32) -> Void = { rawStatus in
                let first = settled.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard first else { return }
                continuation.resume(returning: decodeWaitStatus(rawStatus))
            }

            let source = DispatchSource.makeProcessSource(
                identifier: pid, eventMask: .exit, queue: queue)
            source.setEventHandler {
                var status: Int32 = 0
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid {
                    source.cancel()
                    finish(status)
                }
            }
            source.resume()

            /** Reap immediately if the child exited before `source.resume()`
                installed the kqueue filter. */
            queue.async {
                var status: Int32 = 0
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid {
                    source.cancel()
                    finish(status)
                } else if waited < 0, errno == ECHILD {
                    source.cancel()
                    finish(0)
                }
            }
        }
    }

    /** Converts a raw `waitpid` status into standard POSIX exit code
        (`128 + signal` when terminated by an uncaught signal). */
    static func decodeWaitStatus(_ status: Int32) -> Int32 {
        let low7 = status & 0x7F
        if low7 == 0 {
            return (status >> 8) & 0xFF
        }
        if low7 != 0x7F {
            return 128 + low7
        }
        return 1
    }
}
