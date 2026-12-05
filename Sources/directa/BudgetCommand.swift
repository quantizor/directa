import ArgumentParser
import Darwin
import DirectaKit
import Dispatch
import Foundation
import os

enum LegacyBudgetPriority: String, ExpressibleByArgument, CaseIterable {
    case auto
    case fast
    case normal
}

struct BudgetLaneOptions: ParsableArguments {
    @Flag(
        name: .customLong("fast"),
        help: "Fast lane for a short run expected to finish quickly (lint, one test file, a typecheck).")
    var fast = false

    @Flag(name: .customLong("idle"), help: "Idle lane for background work that can wait for spare CPU.")
    var idle = false

    @Option(name: .customLong("extra-mb"), help: ArgumentHelp(visibility: .private))
    var legacyExtraMb: Int?

    @Option(name: .customLong("mb"), help: ArgumentHelp(visibility: .private))
    var legacyMemoryMb: Int?

    @Option(name: .customLong("priority"), help: ArgumentHelp(visibility: .private))
    var legacyPriority: LegacyBudgetPriority?

    @Option(name: .customLong("workers-max"), help: ArgumentHelp(visibility: .private))
    var legacyWorkersMax: Int?

    @Option(name: .customLong("workers-min"), help: ArgumentHelp(visibility: .private))
    var legacyWorkersMin: Int?

    func resolvedLane(hint: String) -> Result<BudgetLane, WireError> {
        let wantsFast = fast || legacyPriority == .fast
        if wantsFast && idle {
            return .failure(
                WireError(
                    code: .usage,
                    hint: hint,
                    message: "--fast and --idle are two different lanes; pass one (the legacy --priority fast counts as --fast)"
                ))
        }
        return .success(idle ? .idle : wantsFast ? .fast : .default)
    }

    func lane(hint: String, json: Bool) -> BudgetLane {
        switch resolvedLane(hint: hint) {
        case .success(let lane): lane
        case .failure(let error): CLIRunner.fail(error, json: json)
        }
    }
}

struct BudgetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "budget",
        abstract: "Coordinate heavy commands under a machine-wide RAM share.",
        subcommands: [BudgetRunAlias.self, BudgetHold.self, BudgetStatus.self, BudgetSet.self],
        defaultSubcommand: BudgetStatus.self
    )
}

struct BudgetRunAlias: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: Run.configuration.abstract,
        shouldDisplay: false
    )

    @OptionGroup var options: RunOptions

    func run() async throws {
        try await options.execute()
    }
}

struct RunOptions: ParsableArguments {
    @OptionGroup var global: GlobalOptions

    @OptionGroup var laneOptions: BudgetLaneOptions

    @Option(name: .customLong("kind"), help: "Workload kind (e.g. test, typecheck, build).")
    var kind = "run"

    @Option(name: .customLong("label"), help: "Human label for status and wait lines.")
    var label: String?

    @Option(name: .customLong("checkout"), help: "Checkout directory for status and wait lines.")
    var checkout: String?

    @Argument(
        parsing: .postTerminator,
        help: "Command to run under the budget lease, in the caller's cwd; everything after `--`."
    )
    var command: [String] = []

    func execute() async throws {
        if let error = Run.usageError(kind: kind, label: label, command: command) {
            CLIRunner.fail(error, json: global.json)
        }
        let lane = laneOptions.lane(hint: Run.laneChoiceHint, json: global.json)
        let callerCwd = FileManager.default.currentDirectoryPath
        guard callerCwd.hasPrefix("/") else {
            CLIRunner.fail(GlobalOptions.goneWorkingDirectory, json: global.json)
        }
        let inherited = ProcessInfo.processInfo.environment

        if BudgetPolicy.shouldBypass(environment: inherited) {
            let status = await BudgetChildRunner.run(command, cwd: callerCwd, environment: inherited)
            Foundation.exit(status)
        }

        let params = Run.acquireParams(
            checkout: checkout ?? callerCwd,
            command: command,
            kind: kind,
            label: label,
            lane: lane)

        let outcome = await Run.acquireWithFallback(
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
            let env = BudgetPolicy.leasedEnvironment(inherited: inherited, leaseId: result.leaseId)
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
            let status = await BudgetChildRunner.run(command, cwd: callerCwd, environment: inherited)
            Foundation.exit(status)
        }
    }
}

struct Run: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Wait for a machine budget lease, run a command, and release on exit."
    )

    @OptionGroup var options: RunOptions

    static let laneChoiceHint = "run: directa run --fast -- <command> or directa run --idle -- <command>"
    static let maxDefaultLabelLength = 120
    static let readTimeoutSeconds: Double = 150
    static let restoreWaitSeconds: Double = 15
    static let reconnectBudgetSeconds: Double = 10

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

    static func usageError(kind: String, label: String?, command: [String]) -> WireError? {
        guard !command.isEmpty else {
            return WireError(
                code: .usage,
                hint: "run: directa run -- <command>",
                message: "directa run needs a command after `--`; its own options go before it")
        }
        let params = BudgetAcquireParams(
            checkout: "/",
            kind: kind,
            label: resolvedLabel(explicit: label, command: command),
            pid: 1)
        return params.refusal()
    }

    static func acquireParams(
        checkout: String,
        command: [String],
        kind: String,
        label: String?,
        lane: BudgetLane
    ) -> BudgetAcquireParams {
        BudgetAcquireParams(
            checkout: canonicalProjectPath(checkout),
            holderPid: Int(getpid()),
            kind: kind,
            label: resolvedLabel(explicit: label, command: command),
            lane: lane,
            pid: Int(getpid()))
    }

    func run() async throws {
        try await options.execute()
    }

    enum AcquireOutcome {
        case fallback(String)
        case leased(DaemonClient, BudgetAcquireResult)
    }

    static func acquireWithFallback(
        params: BudgetAcquireParams,
        bootstrap: Bool,
        socketPath: String,
        reconnectBudgetSeconds: Double = Run.reconnectBudgetSeconds,
        restoreWaitSeconds: Double = Run.restoreWaitSeconds,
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

struct BudgetHold: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hold",
        abstract: "Acquire a machine budget lease and hold it until stdin closes or SIGTERM."
    )

    @OptionGroup var global: GlobalOptions

    @OptionGroup var laneOptions: BudgetLaneOptions

    @Option(name: .customLong("kind"), help: "Workload kind (e.g. test, typecheck, build).")
    var kind = "run"

    @Option(name: .customLong("label"), help: "Human label for status and wait lines.")
    var label = "hold"

    @Option(name: .customLong("checkout"), help: "Checkout directory for status and wait lines.")
    var checkout: String?

    @Option(
        name: .customLong("pid"),
        help: "Root process whose memory the lease is charged for (defaults to this command's parent).")
    var ownerPid: Int?

    static let laneChoiceHint = "run: directa budget hold --fast or directa budget hold --idle"

    static func bypassGrant(lane: BudgetLane, inherited: [String: String]) -> BudgetAcquireResult {
        let leaseId = inherited[BudgetPolicy.leaseEnvironmentKey].flatMap { $0.isEmpty ? nil : $0 } ?? "bypass"
        return BudgetAcquireResult(lane: lane, leaseId: leaseId)
    }

    static func usageError(kind: String, label: String, ownerPid: Int?) -> WireError? {
        let params = BudgetAcquireParams(
            checkout: "/",
            kind: kind,
            label: label,
            pid: ownerPid ?? 1)
        return params.refusal()
    }

    static func formatHumanGrant(_ result: BudgetAcquireResult) -> String {
        "\(BudgetPolicy.leaseEnvironmentKey)=\(result.leaseId)"
    }

    static func acquireParams(
        checkout: String,
        kind: String,
        label: String,
        lane: BudgetLane,
        ownerPid: Int?,
        parentPid: Int = Int(getppid())
    ) -> BudgetAcquireParams {
        BudgetAcquireParams(
            checkout: canonicalProjectPath(checkout),
            holderPid: Int(getpid()),
            kind: kind,
            label: label,
            lane: lane,
            pid: ownerPid ?? parentPid)
    }

    func run() async throws {
        if let error = Self.usageError(kind: kind, label: label, ownerPid: ownerPid) {
            CLIRunner.fail(error, json: global.json)
        }
        let lane = laneOptions.lane(hint: Self.laneChoiceHint, json: global.json)
        let callerCwd = FileManager.default.currentDirectoryPath
        guard callerCwd.hasPrefix("/") else {
            CLIRunner.fail(GlobalOptions.goneWorkingDirectory, json: global.json)
        }
        let inherited = ProcessInfo.processInfo.environment

        if BudgetPolicy.shouldBypass(environment: inherited) {
            Self.emitGrant(Self.bypassGrant(lane: lane, inherited: inherited), json: global.json)
            await BudgetHoldWaiter.waitUntilReleased()
            return
        }

        let params = Self.acquireParams(
            checkout: checkout ?? callerCwd,
            kind: kind,
            label: label,
            lane: lane,
            ownerPid: ownerPid)

        let input = BudgetHoldInput()
        let outcome = await Self.acquire(
            params: params,
            bootstrap: !global.noBootstrap && !DirectaPaths.hasEnvironmentOverride(inherited),
            socketPath: DirectaPaths.fromEnvironment(inherited).socketPath,
            input: input,
            note: { CLIRunner.note($0) })

        switch outcome {
        case .leased(let client, let result):
            if let ancestorPid = result.joinedAncestorPid {
                CLIRunner.note(
                    "\(BudgetPolicy.waitLinePrefix) warning: joined ancestor lease (pid \(ancestorPid)) because \(BudgetPolicy.leaseEnvironmentKey) did not reach this process."
                )
            }
            Self.emitGrant(result, json: global.json)
            await BudgetHoldWaiter.waitUntilReleased(input: input)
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
            Self.emitGrant(BudgetAcquireResult(lane: lane, leaseId: "fallback"), json: global.json)
            await BudgetHoldWaiter.waitUntilReleased(input: input)
        }
    }

    static func acquire(
        params: BudgetAcquireParams,
        bootstrap: Bool,
        socketPath: String,
        input: BudgetHoldInput,
        abandon: @escaping @Sendable () -> Void = { Foundation.exit(0) },
        note: @escaping @Sendable (String) -> Void
    ) async -> Run.AcquireOutcome {
        input.onClose(abandon)
        let outcome = await Run.acquireWithFallback(
            params: params, bootstrap: bootstrap, socketPath: socketPath, note: note)
        input.clearCloseHandler()
        return outcome
    }

    private static func emitGrant(_ result: BudgetAcquireResult, json: Bool) {
        CLIRunner.emit(result, json: json) { Self.formatHumanGrant($0) }
        fflush(stdout)
    }
}

final class BudgetHoldInput: Sendable {
    private struct State {
        var closed = false
        var handler: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(inputFd: Int32 = STDIN_FILENO) {
        let reader = Thread { [self] in
            Self.drain(inputFd)
            markClosed()
        }
        reader.name = "dev.quantizor.directa.budget.hold.input"
        reader.start()
    }

    func clearCloseHandler() {
        state.withLock { $0.handler = nil }
    }

    func onClose(_ handler: @escaping @Sendable () -> Void) {
        let alreadyClosed = state.withLock { state -> Bool in
            if state.closed { return true }
            state.handler = handler
            return false
        }
        if alreadyClosed { handler() }
    }

    private func markClosed() {
        let handler = state.withLock { state -> (@Sendable () -> Void)? in
            state.closed = true
            let pending = state.handler
            state.handler = nil
            return pending
        }
        handler?()
    }

    private static func drain(_ inputFd: Int32) {
        var scratch = [UInt8](repeating: 0, count: 256)
        while true {
            let n = Darwin.read(inputFd, &scratch, scratch.count)
            if n > 0 { continue }
            if n == 0 { return }
            if errno == EINTR { continue }
            if errno == EAGAIN {
                var ready = pollfd(fd: inputFd, events: Int16(POLLIN), revents: 0)
                _ = poll(&ready, 1, nonBlockingRecheckMs)
                continue
            }
            return
        }
    }

    private static let nonBlockingRecheckMs: Int32 = 250
}

enum BudgetHoldWaiter {
    static func waitUntilReleased(inputFd: Int32 = STDIN_FILENO) async {
        await waitUntilReleased(input: BudgetHoldInput(inputFd: inputFd))
    }

    static func waitUntilReleased(input: BudgetHoldInput) async {
        await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "dev.quantizor.directa.budget.hold")
            let settled = OSAllocatedUnfairLock(initialState: false)
            let previousSigInt = signal(SIGINT, SIG_IGN)
            let previousSigTerm = signal(SIGTERM, SIG_IGN)

            let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: queue)
            let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)

            let finish: @Sendable () -> Void = {
                let first = settled.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard first else { return }
                intSource.cancel()
                termSource.cancel()
                signal(SIGINT, previousSigInt)
                signal(SIGTERM, previousSigTerm)
                continuation.resume()
            }

            intSource.setEventHandler { finish() }
            termSource.setEventHandler { finish() }
            intSource.resume()
            termSource.resume()
            input.onClose(finish)
        }
    }
}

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

struct BudgetSet: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "set",
        abstract: "Configure the machine run budget percentage (default 75%)."
    )

    @OptionGroup var global: GlobalOptions

    @Option(name: .customLong("percent"), help: "Share of this Mac's RAM that directa-run work may use (10..95).")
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
        return BudgetConfigureParams(sharePercent: reset ? nil : percent).refusal()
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
                    params: BudgetConfigureParams(sharePercent: target),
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

        let liveChild = OSAllocatedUnfairLock<pid_t?>(initialState: childPid)
        let signalQueue = DispatchQueue(label: "dev.quantizor.directa.budget.child")
        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        termSource.setEventHandler {
            liveChild.withLock { pid in
                if let pid { _ = kill(pid, SIGTERM) }
            }
        }
        termSource.resume()

        let exitStatus = await waitForChildExit(pid: childPid, liveChild: liveChild)

        termSource.cancel()
        signal(SIGINT, previousSigInt)
        signal(SIGTERM, previousSigTerm)
        return exitStatus
    }

    private static func waitForChildExit(
        pid: pid_t, liveChild: OSAllocatedUnfairLock<pid_t?>
    ) async -> Int32 {
        await withCheckedContinuation { continuation in
            let thread = Thread {
                var status: Int32 = 0
                var waited = waitpid(pid, &status, 0)
                while waited < 0, errno == EINTR { waited = waitpid(pid, &status, 0) }
                liveChild.withLock { $0 = nil }
                continuation.resume(returning: waited == pid ? decodeWaitStatus(status) : 0)
            }
            thread.name = "dev.quantizor.directa.budget.child.wait"
            thread.start()
        }
    }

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
