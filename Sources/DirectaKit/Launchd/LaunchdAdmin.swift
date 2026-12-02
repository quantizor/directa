import Foundation
import os

/** launchd administration: install renders the LaunchAgent and bootstraps it;
    upgrades stage-and-rename the binary (overwriting a running signed Mach-O
    gets it SIGKILLed); restart hands the servers to the next daemon,
    kickstarts, and re-ensures what ran.
    Shared by the CLI and the menu bar app so both can bring the daemon back. */
public enum LaunchdAdmin {
    public static let label = "dev.quantizor.directa"

    /** The `launchctl` call a bounce makes, by arguments. A parameter of
        `restart` so a test records the order of a bounce's steps without a
        real launchd domain. */
    public typealias Launchctl = @Sendable (_ arguments: [String]) async -> (status: Int32, output: String)

    public static let liveLaunchctl: Launchctl = { arguments in
        await shell("/bin/launchctl", arguments)
    }

    public static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/LaunchAgents/\(label).plist")
    }

    /** Menu bar app at the standard install location. When present, agent
        registration must go through SMAppService inside that process. */
    public static var applicationsAppURL: URL {
        URL(fileURLWithPath: SetupPlanner.applicationsAppPath)
    }

    public static func applicationsAppPresent() -> Bool {
        FileManager.default.fileExists(atPath: applicationsAppURL.path)
    }

    /** Ask the menu bar app to register/ensure the SMAppService agent.
        CLI processes cannot call `SMAppService.agent` (wrong `Bundle.main`).
        Prefer `-a /Applications/directa.app` so a DMG/Downloads copy with the
        same bundle id does not steal the URL. */
    @discardableResult
    public static func requestAppAgentEnsure() -> (status: Int32, output: String) {
        openDaemonControl(.ensure)
    }

    /** Ask the menu bar app to unregister the SMAppService agent. */
    @discardableResult
    public static func requestAppAgentUnregister() -> (status: Int32, output: String) {
        openDaemonControl(.unregister)
    }

    /** Ask the menu bar app to drop the agent and Start at Login. */
    @discardableResult
    public static func requestAppLaunchItemsUnregister() -> (status: Int32, output: String) {
        openDaemonControl(.unregisterAll)
    }

    @discardableResult
    private static func openDaemonControl(_ action: DaemonControlAction) -> (
        status: Int32, output: String
    ) {
        if applicationsAppPresent() {
            return shell("/usr/bin/open", ["-a", applicationsAppURL.path, action.urlString])
        }
        return shell("/usr/bin/open", [action.urlString])
    }

    /** True when launchd currently has our agent in the gui domain, or when
        launchd did not answer in time: a job that exists behind a slow launchd
        is not one to reinstall or replace. */
    public static func isAgentLoaded() async -> Bool {
        agentLoaded(
            from: await shellOutcome("/bin/launchctl", ["print", "\(LaunchdJobs.guiDomain)/\(label)"]))
    }

    /** What a `launchctl print` of the agent says about whether it is loaded:
        a clean exit is loaded and a nonzero exit or a launchctl that could
        not start is not. A print killed at its deadline or at the output cap
        is unanswered, which reads as loaded, since every caller acts on
        "not loaded" by registering or replacing the agent. */
    static func agentLoaded(from outcome: ShellOutcome) -> Bool {
        switch outcome {
        case .exited(let status, _): status == 0
        case .failedToRun: false
        case .outputLimitExceeded, .timedOut: true
        }
    }

    /** Wait until launchd drops the agent after an unregister, then idle so BTM
        can drop the prior launch constraint. Returns false if the job is still
        loaded after the timeout (and a last-resort bootout); callers must not
        replace the helper in that case. */
    @discardableResult
    public static func waitUntilAgentUnloaded(
        timeoutSeconds: Double = 10,
        settleSeconds: Double = AgentRebindPolicy.settleSeconds
    ) async -> Bool {
        var loaded = await pollWhileLoaded(until: Date().addingTimeInterval(timeoutSeconds))
        if loaded {
            _ = await shell("/bin/launchctl", ["bootout", "\(LaunchdJobs.guiDomain)/\(label)"])
            loaded = await pollWhileLoaded(until: Date().addingTimeInterval(3))
        }
        guard !loaded else { return false }
        if settleSeconds > 0 {
            try? await Task.sleep(for: .seconds(settleSeconds))
        }
        return await !isAgentLoaded()
    }

    /** Checks every 50ms while the agent stays loaded, until `deadline`;
        answers whether it is still loaded. */
    private static func pollWhileLoaded(until deadline: Date) async -> Bool {
        var loaded = await isAgentLoaded()
        while loaded, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
            loaded = await isAgentLoaded()
        }
        return loaded
    }

    /** Marker for the Applications copy: settle, then register, after a DMG
        replace that unregistered first. */
    public static func markAgentRebindNeeded(paths: DirectaPaths = DirectaPaths()) throws {
        try FileManager.default.createDirectory(
            at: paths.dataDir, withIntermediateDirectories: true)
        try AtomicFile.write(Data(), to: paths.agentRebindFile)
    }

    public static func agentRebindNeeded(paths: DirectaPaths = DirectaPaths()) -> Bool {
        FileManager.default.fileExists(atPath: paths.agentRebindFile.path)
    }

    public static func clearAgentRebindMarker(paths: DirectaPaths = DirectaPaths()) {
        try? FileManager.default.removeItem(at: paths.agentRebindFile)
    }

    public static func pollHello(paths: DirectaPaths, timeoutSeconds: Double = 5) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var lastError: Error = WireError(code: .daemonUnreachable, message: "daemon never answered")
        while Date() < deadline {
            do {
                let client = DaemonClient(socketPath: paths.socketPath)
                _ = try await client.request(
                    .daemonInfo, params: WireEmpty(), expecting: DaemonInfo.self)
                return
            } catch {
                lastError = error
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        throw lastError
    }

    /** True when `directa daemon stop` left the deliberate-stop marker. Auto
        bootstrap honors it; an explicit Start clears it. */
    public static func deliberatelyStopped(paths: DirectaPaths = DirectaPaths()) -> Bool {
        FileManager.default.fileExists(atPath: paths.stoppedIntentFile.path)
    }

    /** First executable `ddirecta` among `extraCandidates`, then argv0 sibling,
        `~/.local/bin/ddirecta`, and the Application Support install path. */
    public static func resolveDaemonBinary(extraCandidates: [URL] = []) -> URL? {
        var candidates = extraCandidates
        /** Resolve symlinks first: invoked through a Homebrew shim, argv0 is
            `<brew prefix>/bin/directa`, whose sibling `ddirecta` does not exist,
            while the resolved path sits next to the real `ddirecta` in the bundle
            or install directory. */
        let arg0 = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        candidates.append(arg0.deletingLastPathComponent().appending(path: "ddirecta"))
        candidates.append(SetupPlanner.installedDaemonSiblingURL())
        candidates.append(DirectaPaths().daemonBinaryDir.appending(path: "ddirecta"))
        let fm = FileManager.default
        for url in candidates where fm.isExecutableFile(atPath: url.path) {
            return url
        }
        return nil
    }

    /** Auto-bootstrap: only against the default layout (never under
        `DirectaPaths.hasEnvironmentOverride`, since the agent does not run that
        layout's daemon), never past a deliberate-stop marker unless
        `agent.rebind` is present (clearing both markers once bootstrapped).
        Prefers the Applications app's SMAppService path when present;
        otherwise kickstarts/installs the legacy home LaunchAgent. */
    @discardableResult
    public static func attemptBootstrap(
        paths: DirectaPaths = DirectaPaths(),
        extraDaemonCandidates: [URL] = [],
        forceLegacy: Bool = false
    ) async -> Bool {
        await attemptBootstrap(paths: paths, environment: ProcessInfo.processInfo.environment) {
            try await startOrInstall(
                paths: paths, extraDaemonCandidates: extraDaemonCandidates, forceLegacy: forceLegacy)
        }
    }

    static func attemptBootstrap(
        paths: DirectaPaths,
        environment: [String: String],
        start: () async throws -> Void
    ) async -> Bool {
        guard !DirectaPaths.hasEnvironmentOverride(environment) else {
            return false
        }
        guard
            AgentRebindPolicy.shouldRegisterAtLaunch(
                deliberatelyStopped: deliberatelyStopped(paths: paths),
                rebindNeeded: agentRebindNeeded(paths: paths))
        else { return false }
        do {
            try await start()
        } catch {
            return false
        }
        try? FileManager.default.removeItem(at: paths.stoppedIntentFile)
        clearAgentRebindMarker(paths: paths)
        return true
    }

    /** Explicit user start: clears the stop marker, then kickstarts or installs. */
    public static func startOrInstall(
        paths: DirectaPaths = DirectaPaths(),
        extraDaemonCandidates: [URL] = [],
        forceLegacy: Bool = false
    ) async throws {
        try? FileManager.default.removeItem(at: paths.stoppedIntentFile)
        if !forceLegacy, applicationsAppPresent() {
            try writeAgentPath(paths: paths)
            _ = requestAppAgentEnsure()
            try await pollHello(paths: paths, timeoutSeconds: 12)
            return
        }
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try await start(paths: paths)
            return
        }
        guard let binary = resolveDaemonBinary(extraCandidates: extraDaemonCandidates) else {
            throw WireError(
                code: .internalError,
                hint: "run: make install  (or open the setup panel from the DMG)",
                message: "no LaunchAgent and no daemon binary found to install")
        }
        _ = try await install(daemonBinary: binary, paths: paths, forceLegacy: true)
    }

    /** Install (or upgrade) the agent. When `/Applications/directa.app` exists
        and `forceLegacy` is false, asks the app to register via SMAppService
        (correct Bundle.main). Otherwise writes the home LaunchAgent.

        Same bounce contract as restart either way: capture what is running,
        hand off to the next daemon, swap binary + bootstrap, re-ensure. The daemon's recoverAtStartup
        is the reboot path; install cannot rely on it alone because a pre-feature
        state.json may lack resumeOnBoot, and the CLI already knows the live
        names from status. */
    @discardableResult
    public static func install(
        daemonBinary: URL, paths: DirectaPaths, forceLegacy: Bool = false
    ) async throws -> [(
        project: String, name: String
    )] {
        let client = DaemonClient(socketPath: paths.socketPath)
        let runningServers = await captureActiveServers(client: client)

        if !forceLegacy, applicationsAppPresent() {
            await handOffRunningDaemon(paths: paths)
            try? FileManager.default.removeItem(at: paths.stoppedIntentFile)
            try writeAgentPath(paths: paths)
            /** Leave any legacy home plist for the app to migrate on ensure. */
            _ = requestAppAgentEnsure()
            do {
                try await pollHello(paths: paths, timeoutSeconds: 10)
            } catch {
                /** The app owns registration, so the usual reason for silence is
                    an unapproved background item. Say that instead of a timeout. */
                throw WireError(
                    code: .daemonUnreachable,
                    hint: "run: open \"x-apple.systempreferences:com.apple.LoginItems-Settings.extension\"",
                    message:
                        "asked \(SetupPlanner.applicationsAppPath) to start the daemon, but it never answered. If macOS is waiting for permission, turn on quantizor/directa in System Settings > General > Login Items & Extensions, or run: directa daemon install --legacy")
            }
            await reensure(runningServers, paths: paths)
            return runningServers
        }

        let fm = FileManager.default
        let destination = paths.daemonBinaryDir.appending(path: "ddirecta")
        try SetupPlanner.installBinary(from: daemonBinary, to: destination)
        let plist = renderPlist(daemonPath: destination.path, paths: paths)
        try fm.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(plist.utf8).write(to: plistURL)
        /** After the swap. A pre-handoff daemon running as this job's own agent
            is killed and relaunched from the new binary, which can be handed
            off. When the running agent is the app-registered job instead, its
            relaunch is the old bundled binary, and the bootout below drains it
            as before handoff existed. The outcome is not read because the
            bootout runs either way, to load the plist. */
        await handOffRunningDaemon(paths: paths)
        try? fm.removeItem(at: paths.stoppedIntentFile)
        _ = await shell("/bin/launchctl", ["bootout", "\(LaunchdJobs.guiDomain)/\(label)"])
        let bootstrap = await shell("/bin/launchctl", ["bootstrap", "\(LaunchdJobs.guiDomain)", plistURL.path])
        /** A concurrent session bootstrapping first reports already-bootstrapped;
            the socket poll below is the actual success signal. */
        if bootstrap.status != 0, !bootstrap.output.contains("already bootstrapped"),
            !bootstrap.output.contains("Bootstrap failed: 5: Input/output error")
        {
            throw WireError(
                code: .internalError,
                hint: "run: launchctl bootstrap \(LaunchdJobs.guiDomain) \(plistURL.path)",
                message: "launchctl bootstrap failed (\(bootstrap.status)): \(bootstrap.output)")
        }
        try await pollHello(paths: paths)
        await reensure(runningServers, paths: paths)
        return runningServers
    }

    struct UninstallEffects: Sendable {
        var applicationsAppPresent: @Sendable () -> Bool
        var bootout: @Sendable () async -> Void
        var removePlist: @Sendable () -> Void
        var requestAppAgentUnregister: @Sendable () -> Void
        var requestAppLaunchItemsUnregister: @Sendable () -> Void
        var requestShutdown: @Sendable () async -> Void
        var waitUntilAgentUnloaded: @Sendable () async -> Void

        static func live(paths: DirectaPaths) -> UninstallEffects {
            UninstallEffects(
                applicationsAppPresent: { LaunchdAdmin.applicationsAppPresent() },
                bootout: {
                    _ = await LaunchdAdmin.shell(
                        "/bin/launchctl", ["bootout", "\(LaunchdJobs.guiDomain)/\(LaunchdAdmin.label)"])
                },
                removePlist: {
                    try? FileManager.default.removeItem(at: LaunchdAdmin.plistURL)
                },
                requestAppAgentUnregister: {
                    _ = LaunchdAdmin.requestAppAgentUnregister()
                },
                requestAppLaunchItemsUnregister: {
                    _ = LaunchdAdmin.requestAppLaunchItemsUnregister()
                },
                requestShutdown: {
                    let client = DaemonClient(socketPath: paths.socketPath)
                    _ = try? await client.request(
                        .daemonShutdown, params: ShutdownParams(), expecting: WireEmpty.self)
                },
                waitUntilAgentUnloaded: {
                    _ = await LaunchdAdmin.waitUntilAgentUnloaded()
                })
        }
    }

    /** Tear down launchd + SMAppService. `loginItem` also drops Start at Login;
        `--agent-only` (cask upgrade) leaves that preference alone. When
        `upgrade` is true, skips the draining `daemon.shutdown` request because
        the caller already handed off the running daemon. Waits for launchd to
        drop the agent instead of a fixed sleep, then boots out and removes any
        leftover home plist. */
    public static func uninstall(
        loginItem: Bool = false, paths: DirectaPaths, purge: Bool, upgrade: Bool = false
    ) async {
        await uninstall(
            effects: .live(paths: paths), loginItem: loginItem, paths: paths, purge: purge,
            upgrade: upgrade)
    }

    static func uninstall(
        effects: UninstallEffects, loginItem: Bool = false, paths: DirectaPaths, purge: Bool,
        upgrade: Bool = false
    ) async {
        if !upgrade {
            await effects.requestShutdown()
        }
        if effects.applicationsAppPresent() {
            if loginItem {
                effects.requestAppLaunchItemsUnregister()
            } else {
                effects.requestAppAgentUnregister()
            }
            await effects.waitUntilAgentUnloaded()
        }
        await effects.bootout()
        effects.removePlist()
        if purge {
            try? FileManager.default.removeItem(at: paths.dataDir)
            try? FileManager.default.removeItem(at: paths.logsDir)
        }
    }

    public static func start(paths: DirectaPaths) async throws {
        try? FileManager.default.removeItem(at: paths.stoppedIntentFile)
        try? writeAgentPath(paths: paths)
        guard FileManager.default.fileExists(atPath: plistURL.path) else {
            throw WireError(
                code: .internalError,
                hint: "run: directa daemon install",
                message: "no LaunchAgent installed at \(plistURL.path)")
        }
        let result = await shell("/bin/launchctl", ["kickstart", "\(LaunchdJobs.guiDomain)/\(label)"])
        if result.status != 0 {
            _ = await shell("/bin/launchctl", ["bootstrap", "\(LaunchdJobs.guiDomain)", plistURL.path])
        }
        try await pollHello(paths: paths)
    }

    /** Hand off, kickstart -k, re-ensure what was running: the old daemon exits
        without stopping its servers (a daemon that cannot hand off drains them
        instead), the new one adopts what is still running, and the re-ensure
        starts whatever it could not. The stop marker is cleared after the old
        daemon is gone, since a daemon that drained writes it on its way out.
        The `kickstart -k` is skipped when a killed pre-handoff daemon's
        relaunch already restarted it (`DaemonHandoffOutcome.restartedByRelaunch`). */
    @discardableResult
    public static func restart(
        paths: DirectaPaths, launchctl: @escaping Launchctl = LaunchdAdmin.liveLaunchctl
    ) async throws -> [(project: String, name: String)] {
        try await restart(
            paths: paths, effects: .live(paths: paths, launchctl: launchctl), launchctl: launchctl,
            awaitDaemon: { try await pollHello(paths: paths) })
    }

    /** `effects` and `launchctl` carry every launchd call the bounce makes, so a
        test scripts the whole command sequence. */
    static func restart(
        paths: DirectaPaths, effects: HandoffEffects, launchctl: Launchctl,
        awaitDaemon: @Sendable () async throws -> Void
    ) async throws -> [(project: String, name: String)] {
        let client = DaemonClient(socketPath: paths.socketPath)
        let runningServers = await captureActiveServers(client: client)
        let outcome = await handOffRunningDaemon(effects: effects)
        try? FileManager.default.removeItem(at: paths.stoppedIntentFile)
        if outcome != .restartedByRelaunch {
            let result = await launchctl(["kickstart", "-k", "\(LaunchdJobs.guiDomain)/\(label)"])
            if result.status != 0 {
                throw WireError(
                    code: .internalError,
                    hint: "run: directa daemon install",
                    message: "launchctl kickstart failed (\(result.status)): \(result.output)")
            }
        }
        try await awaitDaemon()
        await reensure(runningServers, paths: paths)
        return runningServers
    }

    public static func captureActiveServers(client: DaemonClient) async -> [(
        project: String, name: String
    )] {
        guard
            let all = try? await client.request(
                .serverStatus, params: ProjectParams(project: ""), expecting: ServerListResult.self)
        else { return [] }
        return all.servers
            .filter { $0.phase == .running || $0.phase == .starting || $0.phase == .unhealthy }
            .map { (project: $0.project, name: $0.server) }
    }

    /** The effects `handOffRunningDaemon` runs, so a test scripts the daemon
        and launchd without a socket or a launchd domain. */
    struct HandoffEffects: Sendable {
        /** The pid launchd reports for the agent job, nil when it gave no answer. */
        var agentPid: @Sendable () async -> Int?
        /** `launchctl kill SIGKILL` on the agent job; true when launchctl accepted it. */
        var killAgent: @Sendable () async -> Bool
        var readInfo: @Sendable () async -> DaemonInfo?
        /** Sends `daemon.shutdown {"handoff": true}` and waits (bounded) for the daemon to stop answering. */
        var requestHandoff: @Sendable () async -> Void
        /** How long a killed agent's successor gets to answer. */
        var successorWait: Duration

        /** Only the launchd effects (`agentPid`, `killAgent`) go through `launchctl`, so one seam covers them; the daemon effects use the socket. */
        static func live(paths: DirectaPaths, launchctl: @escaping Launchctl = liveLaunchctl) -> HandoffEffects {
            HandoffEffects(
                agentPid: {
                    let printed = await launchctl(["print", "\(LaunchdJobs.guiDomain)/\(label)"])
                    guard printed.status == 0 else { return nil }
                    return LaunchdJobs.parseJobPrint(printed.output).pid.map(Int.init)
                },
                killAgent: {
                    await launchctl(["kill", "SIGKILL", "\(LaunchdJobs.guiDomain)/\(label)"]).status == 0
                },
                readInfo: { await readDaemonInfo(paths: paths) },
                requestHandoff: {
                    _ = try? await DaemonClient(socketPath: paths.socketPath).request(
                        .daemonShutdown, params: ShutdownParams(handoff: true), expecting: WireEmpty.self,
                        responseTimeoutSeconds: handoffResponseTimeoutSeconds)
                    let goneBy = ContinuousClock.now + .seconds(5)
                    while ContinuousClock.now < goneBy, FileManager.default.fileExists(atPath: paths.socketPath) {
                        if await readDaemonInfo(paths: paths) == nil { break }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                },
                successorWait: killedAgentWait)
        }
    }

    /** Short response deadline for handoff probes and shutdown requests so a
        wedged daemon never holds a restart or install for the default 120s. */
    static let handoffResponseTimeoutSeconds: Double = 5

    /** `daemon.info` on a fresh client, nil when nothing answers. */
    private static func readDaemonInfo(paths: DirectaPaths) async -> DaemonInfo? {
        try? await DaemonClient(socketPath: paths.socketPath)
            .request(
                .daemonInfo, params: WireEmpty(), expecting: DaemonInfo.self,
                responseTimeoutSeconds: handoffResponseTimeoutSeconds)
    }

    /** launchd's respawn throttle (10 s) is the longest a killed agent waits to
        be relaunched; the extra 5 s leaves the relaunched daemon time to start
        and answer before the wait gives up. */
    static let killedAgentWait = Duration.seconds(15)

    /** Asks the running daemon to hand its servers to the next one and exit,
        then waits (bounded) for it to stop answering. A daemon running as the
        background agent stops nothing; a daemon that predates the field
        (below `DaemonHandoffPolicy.firstVersion`) would drain on the request,
        so a pre-handoff agent is SIGKILLed instead: its servers are launchd
        child jobs the relaunched daemon adopts, and that daemon is handed off
        in turn, once its restore finishes or the wait runs out, so the
        caller's unregister or `kickstart -k` cannot SIGTERM it into a drain. A pre-handoff daemon that is not the agent drains.
        Sent before the bounce because launchd's own kill can outrun a SIGTERM
        drain and orphan server trees mid-escalation; after a handoff the
        daemon also skips the drain that SIGTERM would start. No daemon
        answering is not an error: the bounce then only starts one. */
    @discardableResult
    public static func handOffRunningDaemon(paths: DirectaPaths) async -> DaemonHandoffOutcome {
        await handOffRunningDaemon(effects: .live(paths: paths))
    }

    static func handOffRunningDaemon(effects: HandoffEffects) async -> DaemonHandoffOutcome {
        let first = await effects.readInfo().map(DaemonHandoffPolicy.Answer.init)
        /** launchd is asked only when the version could need a kill. */
        let needsAgentPid = first.map { !DaemonHandoffPolicy.supportsHandoff(version: $0.version) } ?? false
        let agentPid = needsAgentPid ? await effects.agentPid() : nil
        switch DaemonHandoffPolicy.step(answer: first, agentPid: agentPid) {
        case .nothingRunning:
            return .nothingRunning
        case .requestHandoff:
            await effects.requestHandoff()
            return .handedOff
        case .killAgent(let killedPid):
            guard await effects.killAgent() else {
                /** launchctl refused the kill: the plain request (which drains) is all that is left. */
                await effects.requestHandoff()
                return .handedOff
            }
            let deadline = ContinuousClock.now.advanced(by: effects.successorWait)
            var last = DaemonHandoffPolicy.Successor.none
            while ContinuousClock.now < deadline {
                let answer = await effects.readInfo().map(DaemonHandoffPolicy.Answer.init)
                last = DaemonHandoffPolicy.successor(killedPid: killedPid, answer: answer)
                switch last {
                case .handOff:
                    await effects.requestHandoff()
                    return .handedOff
                case .sameBinaryRelaunched:
                    return .restartedByRelaunch
                case .none, .restoring:
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            guard DaemonHandoffPolicy.deadlineStep(last: last) == .requestHandoff else { return .nothingRunning }
            await effects.requestHandoff()
            return .handedOff
        }
    }

    /** Returns once the daemon is no longer restoring, it stops answering, or
        `timeoutSeconds` pass. A daemon answers `daemon.info` from the moment
        it accepts but refuses real work until restore (adoption included)
        returns, so a re-ensure sent on the first answer would be refused. */
    public static func awaitRestoreFinished(
        paths: DirectaPaths, timeoutSeconds: Double = 30
    ) async {
        await awaitRestoreFinished(timeoutSeconds: timeoutSeconds, interval: .milliseconds(100)) {
            await readDaemonInfo(paths: paths)
        }
    }

    static func awaitRestoreFinished(
        timeoutSeconds: Double, interval: Duration,
        readInfo: @Sendable () async -> DaemonInfo?
    ) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSeconds))
        while let info = await readInfo(), info.restoring == true, ContinuousClock.now < deadline {
            try? await Task.sleep(for: interval)
        }
    }

    public static func reensure(
        _ servers: [(project: String, name: String)], paths: DirectaPaths
    ) async {
        await awaitRestoreFinished(paths: paths)
        let fresh = DaemonClient(socketPath: paths.socketPath)
        for server in servers {
            _ = try? await fresh.request(
                .serverEnsure,
                params: EnsureParams(name: server.name, project: server.project, timeoutSeconds: 60),
                expecting: EnsureResult.self)
        }
    }

    public static func launchdState() -> String {
        launchdState(
            from: shell("/bin/launchctl", ["print", "\(LaunchdJobs.guiDomain)/\(label)"]))
    }

    public static func launchdState(from result: (status: Int32, output: String)) -> String {
        if result.status != 0 { return "not bootstrapped" }
        let status = LaunchdJobs.parseJobPrint(result.output)
        if let state = status.state { return "state = \(state)" }
        if let pid = status.pid { return "pid = \(pid)" }
        return "bootstrapped"
    }

    /** Floor PATH for sealed in-bundle LaunchAgent plists. Dynamic user PATH
        lives in `agent.path` and is applied by the daemon at start. */
    public static let pathFloor =
        "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    /** How long a shell profile gets to finish before the capture gives up and
        falls back to `pathFloor`. Sourcing a file the user wrote means directa
        does not control how long it takes, and a profile that waits on the
        network or on a terminal that is not there would otherwise hang the app
        at launch. Generous by the standards of the same probe elsewhere: VS Code
        allows 10 seconds by default, JetBrains 20. Measured locally at about
        1.2s, so this is roughly ten times the real cost. */
    public static let pathCaptureTimeoutSeconds = 12.0

    /** "1" in the environment of the shell `capturedPath` runs, the variable
        the README tells a profile to check. */
    public static let resolvingEnvironmentKey = "DIRECTA_RESOLVING_ENVIRONMENT"

    /** The PATH the user actually has, so launchd children can find the tools
        the user installed; launchd agents otherwise get a minimal PATH. Goes
        stale after a Homebrew migration, which doctor surfaces via daemon.info.

        `.zshrc` is sourced explicitly because `-lc` is a login but NON
        interactive shell, so zsh runs `.zshenv`, `.zprofile` and `.zlogin` and
        skips `.zshrc` entirely. That is where most tools put themselves: on the
        machine this was measured, `-lc` alone missed `~/.local/bin` (so a server
        directa spawned could not run `directa`), plus pnpm, conda, gcloud and the
        rest. Sourcing it produces byte-identical output to an interactive login
        shell and costs less, without running an interactive session, so rc files
        that gate prompts and completions on interactivity stay skipped.

        Errors from the source are discarded rather than checked: a machine with
        no `.zshrc` is ordinary, and the fallback is the login-only PATH, which
        is what this returned before.

        Do not measure this from a terminal. A shell started from a shell
        inherits its parent's PATH, so `zsh -lc 'echo $PATH'` looks complete
        there and is missing entries under launchd, where there is no parent to
        inherit from. Use `env -i HOME=$HOME PATH=/usr/bin:/bin ...` to see what
        the daemon really gets.

        zsh is hardcoded on purpose. It is the macOS default and the tools that
        solve this elsewhere pick the user's shell from `$SHELL` or `getpwuid`,
        which would also mean branching the invocation per shell family, since
        fish has no login/interactive split and csh rejects these flags. That
        buys nothing until a directa user is on another shell, so it waits for
        one rather than being built on speculation. A bash or fish user gets the
        login-only PATH here, which degrades rather than breaks. */
    public static func capturedPath() -> String {
        /** Built, not inherited, so the answer is the same whoever asks. A child
            shell inherits its parent's environment, so this returned the user's
            full PATH when the CLI called it from a terminal and a much shorter
            one when the app called it under launchd, and whichever binary
            happened to write `agent.path` last decided what every spawned server
            got.

            Overriding PATH alone is not enough, which is worth stating because
            it is the obvious half-fix: an rc file can read any variable, and
            tools that initialize themselves idempotently go quiet when they see
            their own. Measured here, inheriting `CONDA_SHLVL` and `CONDA_EXE`
            made conda's hook decide it had already run, so its directory was
            missing from the captured PATH while every other entry was present.
            Only these four are set, being what a login shell can rely on. */
        let environment = [
            /** Set so a profile can tell this apart from a real session and skip
                whatever needs a terminal. VS Code and the JetBrains IDEs both
                publish one for the same purpose; ours is documented in the
                README so it is worth guarding against. */
            resolvingEnvironmentKey: "1",
            "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
            "LOGNAME": NSUserName(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "USER": NSUserName(),
        ]
        return capturedPath(
            from: shellOutcome(
                "/bin/zsh", ["-lc", #"source "$HOME/.zshrc" >/dev/null 2>&1; echo $PATH"#],
                environment: environment, timeoutSeconds: pathCaptureTimeoutSeconds))
    }

    /** Only a shell that ran to its exit answers: one that could not start
        carries an error reason, one killed at its deadline printed at most
        part of a line, and one killed at the output cap was a runaway, none of
        them a PATH, so the floor applies. */
    static func capturedPath(from outcome: ShellOutcome) -> String {
        let output =
            switch outcome {
            case .exited(_, let output): output
            case .failedToRun, .timedOut, .outputLimitExceeded: ""
            }
        let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? pathFloor : path
    }

    /** Persist the login-shell PATH for the daemon to merge at start. */
    public static func writeAgentPath(
        _ path: String = capturedPath(), paths: DirectaPaths = DirectaPaths()
    ) throws {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload = trimmed.isEmpty ? pathFloor : trimmed
        try AtomicFile.write(Data(payload.utf8), to: paths.agentPathFile)
    }

    public static func readAgentPath(paths: DirectaPaths = DirectaPaths()) -> String? {
        guard let data = try? Data(contentsOf: paths.agentPathFile),
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else { return nil }
        return text
    }

    /** Apply the persisted PATH into this process before spawning children. */
    public static func applyAgentPathToProcess(paths: DirectaPaths = DirectaPaths()) {
        guard let path = readAgentPath(paths: paths) else { return }
        setenv("PATH", path, 1)
    }

    /** LaunchAgent plist for CLI-only installs. AssociatedBundleIdentifiers is
        a best-effort BTM hint; Login Items naming for the app path comes from
        SMAppService + the responsible app's CFBundleDisplayName. Legacy plists
        still bake PATH; the daemon also reads agent.path so both stay in sync. */
    public static func renderPlist(daemonPath: String, paths: DirectaPaths) -> String {
        let path = capturedPath()
        try? writeAgentPath(path, paths: paths)
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>AssociatedBundleIdentifiers</key>
            <array>
                <string>dev.quantizor.directa.app</string>
            </array>
            <key>EnvironmentVariables</key>
            <dict>
                <key>PATH</key>
                <string>\(path)</string>
            </dict>
            <key>ExitTimeOut</key>
            <integer>60</integer>
            <key>KeepAlive</key>
            <dict>
                <key>SuccessfulExit</key>
                <false/>
            </dict>
            <key>Label</key>
            <string>\(label)</string>
            <key>ProcessType</key>
            <string>Interactive</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(daemonPath)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>StandardErrorPath</key>
            <string>\(paths.daemonLog.path)</string>
            <key>StandardOutPath</key>
            <string>\(paths.daemonLog.path)</string>
        </dict>
        </plist>
        """
    }

    /** The form async code calls: runs the synchronous `shell` on
        `BlockingLane.system`, so a slow `launchctl` parks a lane thread
        instead of a cooperative-pool thread. Swift picks this over the
        synchronous form in any async context. */
    @discardableResult
    public static func shell(
        _ path: String, _ arguments: [String], environment: [String: String]? = nil,
        includeStderr: Bool = true, timeoutSeconds: Double? = nil
    ) async -> (status: Int32, output: String) {
        await BlockingLane.system.run {
            shell(
                path, arguments, environment: environment, includeStderr: includeStderr,
                timeoutSeconds: timeoutSeconds)
        }
    }

    /** `shellOutcome` in the `(status, output)` shape most callers read: a
        child that could not start is status -1 with the reason as output, and
        one killed at its deadline or at the output cap is status -1 with
        output saying so (see `timedOutOutput`, `outputLimitExceededOutput`). A caller that must tell a timeout from a finished
        child reads `shellOutcome` instead, as `capturedPath` does. */
    @discardableResult
    public static func shell(
        _ path: String, _ arguments: [String], environment: [String: String]? = nil,
        includeStderr: Bool = true, timeoutSeconds: Double? = nil
    ) -> (status: Int32, output: String) {
        let deadline = timeoutSeconds ?? HelperCommand.defaultTimeoutSeconds(executable: path, arguments: arguments)
        switch shellOutcome(
            path, arguments, environment: environment, includeStderr: includeStderr,
            timeoutSeconds: deadline)
        {
        case .exited(let status, let output):
            return (status: status, output: output)
        case .failedToRun(let reason):
            return (status: -1, output: reason)
        case .timedOut(let partialOutput):
            return (
                status: -1,
                output: timedOutOutput(deadlineSeconds: deadline ?? 0, partialOutput: partialOutput)
            )
        case .outputLimitExceeded:
            return (status: -1, output: outputLimitExceededOutput(limitBytes: HelperCommand.outputLimitBytes))
        }
    }

    /** What a command killed at the output cap reports as its output. The
        partial output is left out: it is the whole cap, far too large to ride
        along in an error message, and a caller that wants it reads
        `shellOutcome`. */
    static func outputLimitExceededOutput(limitBytes: Int) -> String {
        "output exceeded \(limitBytes) bytes"
    }

    /** What a command killed at its deadline reports as its output: the
        deadline, then whatever it wrote before then. */
    static func timedOutOutput(deadlineSeconds: Double, partialOutput: String) -> String {
        let seconds = String(format: "%g", deadlineSeconds)
        let base = "timed out after \(seconds) seconds"
        return partialOutput.isEmpty ? base : "\(base); output so far: \(partialOutput)"
    }

    /** The async form of `shellOutcome`, on `BlockingLane.system`. Swift picks
        it over the synchronous form in any async context, so an async caller
        that forgets `await` fails to compile instead of blocking a
        cooperative-pool thread. */
    public static func shellOutcome(
        _ path: String, _ arguments: [String], environment: [String: String]? = nil,
        includeStderr: Bool = true, timeoutSeconds: Double? = nil
    ) async -> ShellOutcome {
        await BlockingLane.system.run {
            shellOutcome(
                path, arguments, environment: environment, includeStderr: includeStderr,
                timeoutSeconds: timeoutSeconds)
        }
    }

    /** Runs a command to the end on this thread alone, through
        `HelperCommand.run`. `environment` nil inherits this process's, which
        is what most callers want. Pass one to make the child's answer
        independent of who asked.

        `timeoutSeconds` nil takes `HelperCommand.defaultTimeoutSeconds`: a
        deadline for launchctl, lsof, and ps, whose hang would otherwise hold a
        daemon lane thread forever, and none for anything else, which is right
        for a command directa controls end to end. Pass one for anything that
        runs a file the user wrote: a shell profile can prompt, wait on the
        network, or expect a terminal that is not there, and waiting forever
        for it is how a menu bar app hangs at launch with nothing on screen
        explaining why. */
    public static func shellOutcome(
        _ path: String, _ arguments: [String], environment: [String: String]? = nil,
        includeStderr: Bool = true, timeoutSeconds: Double? = nil
    ) -> ShellOutcome {
        HelperCommand.run(
            path, arguments, environment: environment, includeStderr: includeStderr,
            timeoutSeconds: timeoutSeconds
                ?? HelperCommand.defaultTimeoutSeconds(executable: path, arguments: arguments))
    }
}
