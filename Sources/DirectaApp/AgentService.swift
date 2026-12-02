import DirectaKit
import Foundation
import ServiceManagement

/** SMAppService registration for the daemon's in-bundle LaunchAgent
    (`dev.quantizor.directa`). */
enum AgentService {
    nonisolated static let agent = BundledAgent(plistName: "dev.quantizor.directa.plist")

    /** Register the agent. Writes agent.path first so the daemon inherits the
        login-shell PATH after start. Registering often lands in
        `requiresApproval`, which reads as success from `register()` alone, so
        that status is reported as `BundledAgent.Failure.needsApproval`. Answers
        the status registration ended in. */
    @discardableResult
    nonisolated static func register() throws -> AppAgentPolicy.RegistrationStatus {
        guard agent.bundleHasPlist else { throw BundledAgent.Failure.missingPlist(agent.plistName) }
        try LaunchdAdmin.writeAgentPath()
        migrateLegacyHomeAgent()
        let status = try agent.registerTolerant()
        if status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            throw BundledAgent.Failure.needsApproval
        }
        return status
    }

    /** The form async code calls: `register` makes synchronous Service
        Management and launchctl round trips, so it runs on
        `BlockingLane.system`. Swift picks this over the synchronous form in
        any async context. */
    @discardableResult
    nonisolated static func register() async throws -> AppAgentPolicy.RegistrationStatus {
        try await onLane { try register() }
    }

    /** Unregister then register: required after the helper binary or plist
        changes inside the bundle (SDK guidance), and the only way to reload a
        job that is registered but not running.

        Ad-hoc resigns change the helper CDHash. Registering (or KeepAlive
        respawning) before BTM drops the prior launch constraint produces
        `SIGKILL (Code Signature Invalid)` / Launch Constraint Violation. So
        unregister always waits for launchd + a BTM settle before register.

        `reason` is logged at error level first (see `AgentEscalation`). A
        running daemon is handed off first (`LaunchdAdmin.handOffRunningDaemon`
        has the cases). Its outcome is not read: a relaunch is not a
        re-registration, which exists to drop the prior launch constraint and
        load a changed helper, so unregister and register run either way. */
    nonisolated static func reregister(
        because reason: AgentEscalation, pollError: String? = nil,
        paths: DirectaPaths = DirectaPaths()
    ) async throws {
        let loaded = await LaunchdAdmin.isAgentLoaded()
        DirectaLog.app.error(reason.logLine(loaded: loaded, pollError: pollError))
        let registered = try await onLane {
            try LaunchdAdmin.writeAgentPath()
            migrateLegacyHomeAgent()
            let status = agent.service.status
            return status == .enabled || status == .requiresApproval
        }
        if registered {
            await LaunchdAdmin.handOffRunningDaemon(paths: paths)
            /** Register below is what reports a real problem; a failed
                unregister is logged so a Launch Constraint Violation that
                follows has its cause on record. */
            do {
                try await agent.service.unregister()
            } catch {
                DirectaLog.app.error("agent unregister before re-register: \(error.localizedDescription)")
            }
            let unloaded = await LaunchdAdmin.waitUntilAgentUnloaded()
            if !unloaded {
                DirectaLog.app.error(
                    "agent still loaded after unregister; register may hit a Launch Constraint Violation")
            }
        }
        let status = try await onLane {
            let service = agent.service
            try service.register()
            return service.status
        }
        if status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            throw BundledAgent.Failure.needsApproval
        }
    }

    /** Unregistering is a deliberate stand-down, so it records the stop intent
        first: without the marker the recovery poll sees an unreachable daemon a
        moment later and registers the agent right back. */
    nonisolated static func unregister(paths: DirectaPaths = DirectaPaths()) async throws {
        let registered = try await onLane {
            try AtomicFile.write(Data(), to: paths.stoppedIntentFile)
            migrateLegacyHomeAgent()
            return agent.service.status != .notRegistered
        }
        guard registered else { return }
        try await agent.service.unregister()
        DirectaLog.app.info("agent unregistered on request")
    }

    /** The daemon agent and the older Start at Login item. Full uninstall
        uses this; `--agent-only` does not, so a Homebrew upgrade keeps the
        user's login preference. The app's own agent is left to the caller,
        which unregisters it after everything else it does:
        `AppAgentService.unregister` ends this process when launchd started
        it. */
    nonisolated static func unregisterLaunchItemsButAppAgent(paths: DirectaPaths = DirectaPaths()) async throws {
        try await unregister(paths: paths)
        await BlockingLane.system.run { AppAgentService.retireLegacyLoginItem(because: "uninstall") }
    }

    /** Deep-link / recovery entry: register, then wait until the socket answers.
        `Failure.needsApproval` short-circuits the wait, since no amount of
        polling starts a job the user has not switched on.

        A status of `enabled` does not prove the job is loaded. Escalate fast when
        launchd has nothing; only wait out ThrottleInterval (~10s) when the job is
        present but still spawning after a bad first attempt. */
    nonisolated static func ensureRunning(paths: DirectaPaths = DirectaPaths()) async throws {
        try? FileManager.default.removeItem(at: paths.stoppedIntentFile)
        try await register()
        try await waitForHelloOrEscalate(paths: paths, escalate: true)
    }

    /** Runs a synchronous Service Management or launchctl call on
        `BlockingLane.system`, so its XPC round trip parks a lane thread rather
        than a cooperative-pool thread. */
    nonisolated private static func onLane<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await BlockingLane.system.run { Result { try work() } }.get()
    }

    /** At launch: keep the agent registered when this bundle can host it,
        unless the user deliberately stopped the daemon. Copies running from a
        DMG or Downloads skip registration: they share a bundle id with
        `/Applications/directa.app`, so registering from there races the relocate
        handoff and can unregister or bind BTM to the volume path.

        A post-replace `agent.rebind` marker means the DMG installer already
        unregistered. The first register often dies on an ad-hoc CDHash mismatch;
        KeepAlive's in-place LWCR repair fails (`smd` error 22), so a brief hello
        miss forces unregister+register instead of waiting out ThrottleInterval. */
    nonisolated static func ensureAtLaunchIfNeeded() async {
        guard agent.bundleHasPlist else {
            DirectaLog.app.info("no in-bundle LaunchAgent; leaving the daemon to the CLI")
            return
        }
        if SetupPlanner.isRunningOutsideApplications(bundlePath: Bundle.main.bundlePath) {
            DirectaLog.app.info(
                "running outside Applications; deferring agent register until relocated")
            return
        }
        let paths = DirectaPaths()
        let rebind = LaunchdAdmin.agentRebindNeeded(paths: paths)
        guard
            AgentRebindPolicy.shouldRegisterAtLaunch(
                deliberatelyStopped: LaunchdAdmin.deliberatelyStopped(paths: paths),
                rebindNeeded: rebind)
        else {
            DirectaLog.app.info(
                "skipping agent register: ddirecta was stopped on purpose (Start in the menu clears that)")
            return
        }
        do {
            if rebind {
                try? FileManager.default.removeItem(at: paths.stoppedIntentFile)
            }
            let status = try await register()
            DirectaLog.app.info("agent register at launch: \(status)")
            if rebind {
                let spawnMiss = await helloMiss(
                    paths: paths, timeoutSeconds: AgentRebindPolicy.postReplaceHelloSeconds)
                if let spawnMiss {
                    /** The ad-hoc LWCR repair launchd would try is a dead end. */
                    try await reregister(
                        because: .spawnMissedAfterReplace, pollError: spawnMiss, paths: paths)
                    /** Not `try`: a miss here used to throw straight out of
                        launch, which abandoned the sequence and left the daemon
                        to whatever recovery poll came next, a whole cooldown
                        later. Falling through instead keeps the escalation in
                        this call, where the marker is still set and the next
                        step is already written. */
                    let afterMiss = await helloMiss(
                        paths: paths, timeoutSeconds: AgentRebindPolicy.postReregisterHelloSeconds)
                    if afterMiss != nil {
                        try await waitForHelloOrEscalate(paths: paths, escalate: true)
                    }
                }
                LaunchdAdmin.clearAgentRebindMarker(paths: paths)
            } else {
                await bounceStaleDaemon(paths: paths)
                try await waitForHelloOrEscalate(paths: paths, escalate: true)
            }
        } catch BundledAgent.Failure.needsApproval {
            DirectaLog.app.error("agent awaiting approval in Login Items")
        } catch {
            DirectaLog.app.error("agent register at launch: \(error.localizedDescription)")
        }
    }

    /** Wait for the socket, escalating only when the daemon is confirmed
        unreachable.
        Fast path (~2s): covers a clean RunAtLoad spawn.
        Missing job: confirm with a patient re-poll before re-registering so a
        transient 2s miss on a live daemon never triggers an unregister+register.
        Spawn scheduled / running pid / silent job: wait out launchd's ~10s
        throttle and confirm silence before another unregister+register. */
    nonisolated static func waitForHelloOrEscalate(
        paths: DirectaPaths = DirectaPaths(), escalate: Bool
    ) async throws {
        guard let firstMiss = await helloMiss(paths: paths, timeoutSeconds: 2) else {
            return
        }
        let enabled = await BlockingLane.system.run { agent.service.status == .enabled }
        guard enabled else {
            throw WireError(code: .daemonUnreachable, message: "the daemon never answered")
        }
        guard !LaunchdAdmin.deliberatelyStopped(paths: paths) else { return }

        let rebindNeeded = LaunchdAdmin.agentRebindNeeded(paths: paths)
        let loaded = await LaunchdAdmin.isAgentLoaded()
        if !loaded {
            guard escalate else {
                throw WireError(
                    code: .daemonUnreachable,
                    message: "the daemon is not loaded in launchd: \(firstMiss)")
            }
            let confirmedMiss: String
            if rebindNeeded {
                confirmedMiss = firstMiss
            } else {
                guard let patientMiss = await helloMiss(paths: paths, timeoutSeconds: 4) else {
                    return
                }
                confirmedMiss = patientMiss
            }
            try await reregister(because: .notLoaded, pollError: confirmedMiss, paths: paths)
            try await LaunchdAdmin.pollHello(paths: paths, timeoutSeconds: 12)
            return
        }

        /** KeepAlive's in-place LWCR repair after a Launch Constraint Violation
            fails for ad-hoc helpers (`Unable to update LWCR with smd: 22`) and
            only burns another ThrottleInterval. Prefer a fresh register. */
        if rebindNeeded {
            guard escalate else {
                throw WireError(
                    code: .daemonUnreachable,
                    message: "the daemon never answered after rebind: \(firstMiss)")
            }
            try await reregister(because: .silentAfterReplace, pollError: firstMiss, paths: paths)
            try await LaunchdAdmin.pollHello(paths: paths, timeoutSeconds: 12)
            LaunchdAdmin.clearAgentRebindMarker(paths: paths)
            return
        }

        let jobStatus = await BlockingLane.system.run { LaunchdJobs.loadAgentStatus() }
        if jobStatus?.state?.contains("spawn scheduled") == true {
            DirectaLog.app.info("agent spawn scheduled (launchd throttle); waiting")
        } else if let pid = jobStatus?.pid {
            DirectaLog.app.info("agent already has pid=\(pid); waiting for hello before escalating")
        } else {
            /** Loaded with no live pid and no spawn scheduled: a clean exit
                (a handoff, a stop) that KeepAlive's SuccessfulExit rule leaves
                down, so no wait starts it and the throttle escalation below
                would only re-register late. A kickstart without -k leaves a
                running job alone. */
            let kickstart = await LaunchdAdmin.shell(
                "/bin/launchctl", ["kickstart", "\(LaunchdJobs.guiDomain)/\(LaunchdAdmin.label)"])
            if kickstart.status != 0 {
                DirectaLog.app.error("agent kickstart failed status=\(kickstart.status) output=\(kickstart.output)")
            }
        }
        guard let throttleMiss = await helloMiss(paths: paths, timeoutSeconds: 12) else {
            return
        }
        guard escalate else {
            throw WireError(
                code: .daemonUnreachable,
                message: "the daemon never answered: \(throttleMiss)")
        }
        guard let finalMiss = await helloMiss(paths: paths, timeoutSeconds: 2) else {
            return
        }
        try await reregister(because: .silentAfterThrottle, pollError: finalMiss, paths: paths)
        try await LaunchdAdmin.pollHello(paths: paths, timeoutSeconds: 12)
    }

    /** Nil when the daemon answered within `timeoutSeconds`, else the poll's
        last error, which an escalation logs. */
    nonisolated private static func helloMiss(paths: DirectaPaths, timeoutSeconds: Double) async -> String? {
        do {
            try await LaunchdAdmin.pollHello(paths: paths, timeoutSeconds: timeoutSeconds)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /** Restart ddirecta when the running one predates this app. Installing a new
        version replaces the helper on disk, but the old process keeps running the
        old inode and `register()` is a no-op while the service stays registered,
        so without this an upgrade silently leaves the previous daemon in charge.

        The test is the reported version, which does not move between rebuilds of
        the same version during development: use `directa daemon restart` there. */
    nonisolated static func bounceStaleDaemon(paths: DirectaPaths = DirectaPaths()) async {
        let client = AppDaemon.client
        guard
            let info = try? await client.request(
                .daemonInfo, params: WireEmpty(), expecting: DaemonInfo.self),
            info.daemonVersion != DirectaVersion.version
        else { return }
        do {
            try await reregister(
                because: .staleDaemon(running: info.daemonVersion, app: DirectaVersion.version), paths: paths)
            try await waitForHelloOrEscalate(paths: paths, escalate: false)
        } catch {
            DirectaLog.app.error("could not restart the stale daemon: \(error.localizedDescription)")
        }
    }

    /** Reopen the Login Items pane for the popover's approval affordance. */
    nonisolated static func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    /** Drop a leftover `~/Library/LaunchAgents` job so BTM does not show two rows. */
    nonisolated static func migrateLegacyHomeAgent() {
        let plist = LaunchdAdmin.plistURL
        guard FileManager.default.fileExists(atPath: plist.path) else { return }
        _ = LaunchdAdmin.shell(
            "/bin/launchctl", ["bootout", "\(LaunchdJobs.guiDomain)/\(LaunchdAdmin.label)"])
        try? FileManager.default.removeItem(at: plist)
        DirectaLog.app.info("migrated away from legacy home LaunchAgent")
    }
}
