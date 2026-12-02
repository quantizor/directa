import DirectaKit
import DirectaTestSupport
import Foundation
import Testing

@testable import DirectaDaemonCore

/** Two checkouts of one project declare the same committed port, so every
    start-shaped path must refuse the second binder loudly instead of letting two
    processes silently fight over the port. Each test uses disjoint port offsets
    and its own scratch tree, so the suite runs in parallel. */
@Suite(.temporaryTree) struct PortOwnershipTests {
    /** A long-lived sleeper with a declared port. It never binds the port, so any
        refusal comes from directa's own bookkeeping (managed holder or persisted
        row), never from the loopback listener probe. */
    private func sleeperSpec(name: String, port: Int) -> ServerSpec {
        ServerSpec(command: ["/bin/sh", "-c", "sleep 60"], name: name, port: port)
    }

    @Test func ensureRefusesAPortAnotherProjectHolds() async throws {
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let registry = Registry(paths: env.paths)
        try await registry.register(project: env.project, spec: sleeperSpec(name: "web", port: TestPorts.port(1)))
        try await registry.register(project: sibling, spec: sleeperSpec(name: "web", port: TestPorts.port(1)))
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)

        _ = try await router.attempt(
            .serverStart, ServerTargetParams(name: "web", project: env.project), ServerResult.self)
        let refused = try await router.attempt(
            .serverEnsure, EnsureParams(name: "web", project: sibling, timeoutSeconds: 3), EnsureResult.self)
        guard case .failure(let error) = refused else {
            Issue.record("expected the second checkout to be refused")
            return
        }
        #expect(error.code == .portHeld)
        /** The message names the holding project, not a bare number. */
        #expect(error.message.contains("\(TestPorts.port(1))"))
        #expect(error.message.contains(env.project))
        try await teardown(router, env.project, "web")
    }

    @Test func groupUpRefusesWhenTheDeclaredPortIsHeld() async throws {
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let registry = Registry(paths: env.paths)
        try await registry.register(project: env.project, spec: sleeperSpec(name: "web", port: TestPorts.port(2)))
        /** Checkout B brings its server up through directa up, the path that used
            to skip the pre-check entirely. */
        try writeDevserversPort(project: sibling, name: "web", port: TestPorts.port(2))
        try await registry.setTrusted(project: sibling)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)

        _ = try await router.attempt(
            .serverStart, ServerTargetParams(name: "web", project: env.project), ServerResult.self)
        let refused = try await router.attempt(
            .groupUp, GroupParams(project: sibling, timeoutSeconds: 3), GroupResult.self)
        guard case .failure(let error) = refused else {
            Issue.record("expected group up to refuse the held port")
            return
        }
        #expect(error.code == .portHeld)
        try await teardown(router, env.project, "web")
    }

    @Test func aRunningTargetIsNotRefusedAgainstItself() async throws {
        let fixture = try #require(fixtureServerExecutable())
        let port = TestPorts.port(3)
        let env = try makeRouterEnv(named: "port")
        let registry = Registry(paths: env.paths)
        try await registry.register(
            project: env.project,
            spec: ServerSpec(
                command: [fixture, "--listen-tcp", String(port)],
                healthcheck: HealthCheckSpec(intervalMs: 50, port: port, type: .tcp),
                name: "web", port: port))
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        _ = try await router.attempt(
            .serverStart, ServerTargetParams(name: "web", project: env.project), ServerResult.self)
        /** Ensuring the same already-up server must not trip the port check on its
            own listener. */
        let again = try await router.attempt(
            .serverEnsure, EnsureParams(name: "web", project: env.project, timeoutSeconds: 3), EnsureResult.self)
        guard case .success = again else {
            Issue.record("re-ensuring a running server should not be refused")
            return
        }
        try await teardown(router, env.project, "web")
    }

    @Test func aHolderWithNoResidentSupervisorStillRefuses() async throws {
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let registry = Registry(paths: env.paths)
        /** A holder from before this daemon started: it has a persisted running
            row and a spec, but no supervisor in the pool. Model that with a real
            sleeping process whose pid the row records. */
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/bin/sleep")
        holder.arguments = ["60"]
        try holder.run()
        defer { holder.terminate() }
        try await registry.register(project: env.project, spec: sleeperSpec(name: "web", port: TestPorts.port(4)))
        let idA = serverID(project: env.project, name: "web")
        try await registry.updateState(serverID: idA, writer: .router) { entry in
            entry.phase = .running
            entry.pid = Int(holder.processIdentifier)
        }
        try await registry.register(project: sibling, spec: sleeperSpec(name: "web", port: TestPorts.port(4)))
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        /** B is the first thing this router touches, so A never becomes resident. */
        let refused = try await router.attempt(
            .serverEnsure, EnsureParams(name: "web", project: sibling, timeoutSeconds: 3), EnsureResult.self)
        guard case .failure(let error) = refused else {
            Issue.record("expected refusal from the persisted holder")
            return
        }
        #expect(error.code == .portHeld)
        #expect(error.message.contains(env.project))
    }

    /** The same holder running on the port its checkout's `directa.local.json`
        gives it, with no rebind recorded: the listener there is that managed
        server's, named as such, never an unmanaged squatter. */
    @Test func aHolderWithNoResidentSupervisorIsFoundOnItsOverlayPort() async throws {
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let registry = Registry(paths: env.paths)
        let holder = Process()
        holder.executableURL = URL(fileURLWithPath: "/bin/sleep")
        holder.arguments = ["60"]
        try holder.run()
        defer { holder.terminate() }
        try await registry.register(project: env.project, spec: sleeperSpec(name: "web", port: TestPorts.port(20)))
        try Data(#"{"servers":{"web":{"port":\#(TestPorts.port(21))}}}"#.utf8)
            .write(to: LocalOverlay.overlayURL(project: env.project))
        try await registry.updateState(serverID: serverID(project: env.project, name: "web"), writer: .router) {
            entry in
            entry.phase = .running
            entry.pid = Int(holder.processIdentifier)
        }
        try await registry.register(project: sibling, spec: sleeperSpec(name: "web", port: TestPorts.port(21)))
        let router = Router(
            launcher: SubprocessLauncher(), paths: env.paths,
            portProbe: PortProbe { $0 == TestPorts.port(21) }, registry: registry)

        let refused = try await router.attempt(
            .serverEnsure, EnsureParams(name: "web", project: sibling, timeoutSeconds: 3), EnsureResult.self)
        guard case .failure(let error) = refused else {
            Issue.record("expected refusal from the persisted holder on its overlay port")
            return
        }
        #expect(error.code == .portHeld)
        #expect(
            error.message
                == "port \(TestPorts.port(21)) is held by managed server 'web' in \(canonicalProjectPath(env.project))")
    }

    /** `why` is the command a reader reaches for after a refusal, so it has to
        name the holder itself rather than answering only "not running
        (stopped)". That requires it to annotate latent conflicts the way the
        status handler does. */
    @Test func whyNamesTheHolderOfAStoppedServersPort() async throws {
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let registry = Registry(paths: env.paths)
        try await registry.register(project: env.project, spec: sleeperSpec(name: "web", port: TestPorts.port(5)))
        try await registry.register(project: sibling, spec: sleeperSpec(name: "web", port: TestPorts.port(5)))
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        _ = try await router.attempt(
            .serverStart, ServerTargetParams(name: "web", project: env.project), ServerResult.self)

        let answer = try await router.attempt(
            .serverWhy, ServerTargetParams(name: "web", project: sibling), WhyResult.self)
        guard case .success(let why) = answer else {
            Issue.record("why should answer for a stopped server")
            try await teardown(router, env.project, "web")
            return
        }
        let rootCause = try #require(why.rootCause)
        #expect(rootCause.contains("\(TestPorts.port(5))"))
        #expect(rootCause.contains(env.project))
        /** The holder belongs in the root cause, not only buried in evidence. */
        #expect(!rootCause.hasSuffix("not running (stopped)"))
        try await teardown(router, env.project, "web")
    }

    /** The machine-wide sweep feeds `doctor` and the menu bar app, and skipped
        the annotation entirely. */
    @Test func statusAcrossAllProjectsAnnotatesTheHeldPort() async throws {
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let registry = Registry(paths: env.paths)
        try await registry.register(project: env.project, spec: sleeperSpec(name: "web", port: TestPorts.port(6)))
        try await registry.register(project: sibling, spec: sleeperSpec(name: "web", port: TestPorts.port(6)))
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        _ = try await router.attempt(
            .serverStart, ServerTargetParams(name: "web", project: env.project), ServerResult.self)

        let listed = try await router.attempt(.serverStatus, ProjectParams(project: ""), ServerListResult.self)
        guard case .success(let all) = listed else {
            Issue.record("machine-wide status should answer")
            try await teardown(router, env.project, "web")
            return
        }
        /** The registry canonicalizes project paths, so compare in that form. */
        let stopped = try #require(
            all.servers.first { $0.project == canonicalProjectPath(sibling) })
        let conflict = try #require(stopped.portConflict)
        #expect(conflict.state == .held)
        #expect(conflict.message.contains(env.project))
        try await teardown(router, env.project, "web")
    }

    /** The supervisor's status once `predicate` holds, or its latest status
        when the limit passes first. */
    private func settle(
        _ supervisor: ServerSupervisor, until predicate: @Sendable (ServerStatus) -> Bool
    ) async throws -> ServerStatus {
        var status = await supervisor.status()
        _ = try await eventually(within: .seconds(6), every: .milliseconds(100)) {
            status = await supervisor.status()
            return predicate(status)
        }
        return status
    }

    /** The `web` server of `project` as the router reports it, once it is
        `.failed` or the limit passes first; polls through the router's
        status handler, the path every reader takes. */
    private func failedStatus(_ router: Router, project: String) async throws -> ServerStatus? {
        var latest: ServerStatus?
        _ = try await eventually(within: .seconds(6), every: .milliseconds(100)) {
            let listed = try await router.attempt(
                .serverStatus, ProjectParams(name: "web", project: project), ServerListResult.self)
            if case .success(let result) = listed {
                latest = result.servers.first
            }
            return latest?.phase == .failed
        }
        return latest
    }

    /** The failure that motivated this check: another project's server holds the
        port, answers the healthcheck, and every liveness signal reads green while
        this server is not serving at all. */
    @Test func aHealthcheckAnsweredByAForeignProcessFailsTheServer() async throws {
        guard let fixture = fixtureServerExecutable() else {
            Issue.record("fixture-server is not built; run swift build")
            return
        }
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let port = TestPorts.port(7)
        let registry = Registry(paths: env.paths)
        /** The thief is another server this daemon supervises, which is what the
            real incident looked like: two projects, one port, whichever bound
            first answers for both. */
        let thiefSpec = ServerSpec(
            command: [fixture, "--listen-tcp", String(port)], name: "web", port: port)
        try await registry.register(project: sibling, spec: thiefSpec)
        let thief = ServerSupervisor(
            launcher: SubprocessLauncher(), paths: env.paths, projectPath: sibling,
            registry: registry, spec: thiefSpec)
        _ = await thief.start()
        _ = try await settle(thief) { $0.phase == .running }

        /** The victim never binds anything, so the only listener on the port
            belongs to the thief, yet its TCP healthcheck still passes. */
        let spec = ServerSpec(command: ["/bin/sh", "-c", "sleep 30"], name: "web", port: port)
        try await registry.register(project: env.project, spec: spec)
        let supervisor = ServerSupervisor(
            launcher: SubprocessLauncher(), paths: env.paths, projectPath: env.project,
            registry: registry, spec: spec)
        _ = await supervisor.start()
        let settled = try await settle(supervisor) { $0.phase == .failed }
        #expect(settled.phase == .failed)
        let conflict = try #require(settled.portConflict)
        #expect(conflict.state == .foreign)
        #expect(conflict.message.contains("\(port)"))
        /** Names the managed server, not just a pid, so the reader can act. */
        #expect(conflict.holder?.contains(sibling) == true)
        #expect(settled.spawnError?.message.contains("\(port)") == true)
        _ = await supervisor.stop(graceSeconds: 2, reason: "test cleanup")
        _ = await thief.stop(graceSeconds: 2, reason: "test cleanup")
    }

    /** A server failed for its port keeps its process running (the failure is
        a finding, not a teardown), so stopping it stops that process, and
        starting it again stops the old run before spawning a new one: two
        copies never run side by side, and the old run's exit never
        overwrites the new run's state. */
    @Test(arguments: [(TestPorts.port(11), false), (TestPorts.port(12), true)])
    func aPortFailedServerIsReallyStoppedAndRestarted(port: Int, restart: Bool) async throws {
        guard let fixture = fixtureServerExecutable() else {
            Issue.record("fixture-server is not built; run swift build")
            return
        }
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let registry = Registry(paths: env.paths)
        let thiefSpec = ServerSpec(
            command: [fixture, "--listen-tcp", String(port)], name: "web", port: port)
        try await registry.register(project: sibling, spec: thiefSpec)
        let thief = ServerSupervisor(
            launcher: SubprocessLauncher(), paths: env.paths, projectPath: sibling,
            registry: registry, spec: thiefSpec)
        _ = await thief.start()
        _ = try await settle(thief) { $0.phase == .running }

        let spec = ServerSpec(command: ["/bin/sh", "-c", "sleep 30"], name: "web", port: port)
        try await registry.register(project: env.project, spec: spec)
        let supervisor = ServerSupervisor(
            launcher: SubprocessLauncher(), paths: env.paths, projectPath: env.project,
            registry: registry, spec: spec)
        _ = await supervisor.start()
        let failed = try await settle(supervisor) { $0.phase == .failed }
        #expect(failed.phase == .failed)
        let oldPid = try #require(failed.pid)
        defer { kill(pid_t(oldPid), SIGKILL) }
        _ = await thief.stop(graceSeconds: 2, reason: "test cleanup")

        let after: ServerStatus
        if restart {
            after = await supervisor.start()
        } else {
            after = await supervisor.stop(graceSeconds: 2, reason: "test")
        }
        defer { if let pid = after.pid, pid != oldPid { kill(pid_t(pid), SIGKILL) } }
        let gone = try await awaitExit(pid_t(oldPid), within: .seconds(5))
        #expect(gone, "the failed run \(oldPid) kept running")
        if restart {
            let newPid = try #require(after.pid)
            #expect(newPid != oldPid)
            #expect(after.phase == .starting)
            let persisted = await registry.persistedState(
                serverID: serverID(project: env.project, name: "web"))
            #expect(persisted?.pid == newPid)
            #expect(persisted?.phase == .starting)
            _ = await supervisor.stop(graceSeconds: 2, reason: "test cleanup")
        } else {
            #expect(after.phase == .stopped)
            #expect(after.pid == nil)
        }
    }

    /** Forgetting a vanished checkout whose server failed for its port stops
        that live process through its own exit, which posts the one `stopped`
        event; the teardown's own post is only for a server with nothing left
        running. */
    @Test func forgettingAPortFailedServerStopsItWithOneStoppedEvent() async throws {
        guard let fixture = fixtureServerExecutable() else {
            Issue.record("fixture-server is not built; run swift build")
            return
        }
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let port = TestPorts.port(13)
        let registry = Registry(paths: env.paths)
        try await registry.register(
            project: env.project,
            spec: ServerSpec(command: ["/bin/sh", "-c", "sleep 30"], name: "web", port: port))
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let target = ServerTargetParams(name: "web", project: env.project)
        let start = try await router.attempt(.serverStart, target, ServerResult.self)
        guard case .success(let started) = start else {
            Issue.record("the victim did not start")
            return
        }
        let victim = try #require(started.server.pid)
        defer { kill(pid_t(victim), SIGKILL) }

        /** Started after the victim so the victim's port pre-check passes; its
            listener then answers the victim's healthcheck. */
        let thiefSpec = ServerSpec(
            command: [fixture, "--listen-tcp", String(port)], name: "web", port: port)
        let thief = ServerSupervisor(
            launcher: SubprocessLauncher(), paths: env.paths, projectPath: sibling,
            registry: registry, spec: thiefSpec)
        _ = await thief.start()
        #expect(try await failedStatus(router, project: env.project)?.phase == .failed)
        _ = await thief.stop(graceSeconds: 2, reason: "test cleanup")

        let canonicalProject = canonicalProjectPath(env.project)
        try FileManager.default.removeItem(atPath: env.project)
        let now = Date()
        await router.pruneMissingProjects(now: now)
        await router.pruneMissingProjects(
            now: now.addingTimeInterval(Router.missingProjectSweepIntervalSeconds))

        let gone = try await awaitExit(pid_t(victim), within: .seconds(5))
        #expect(gone, "the port-failed run \(victim) outlived its forgotten project")
        let queried = try await router.attempt(
            .eventsQuery, EventsQueryParams(project: canonicalProject), EventsQueryResult.self)
        guard case .success(let events) = queried else {
            Issue.record("events query failed")
            return
        }
        #expect(events.events.filter { $0.kind == .stopped }.map(\.detail) == ["project path gone"])
    }

    /** A port-failed run is alive until its process exits, so `wait --stopped`
        holds over it for the whole window, and resolves only once `stop` has
        taken the process down. */
    @Test func waitStoppedHoldsOverAPortFailedRunUntilItsProcessIsGone() async throws {
        let port = TestPorts.port(32)
        let env = try makeRouterEnv(named: "waitstop")
        let sibling = try env.sibling(named: "sibling")
        let registry = Registry(paths: env.paths)
        try await registry.register(
            project: env.project,
            spec: ServerSpec(command: ["/bin/sh", "-c", "sleep 30"], name: "web", port: port))
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let (failed, thief) = try await portFailedVictim(
            router: router, registry: registry, env: env, sibling: sibling, port: port)
        let victim = try #require(failed.pid)
        defer { kill(pid_t(victim), SIGKILL) }
        _ = await thief.stop(graceSeconds: 2, reason: "test cleanup")

        let held = try await router.attempt(
            .serverWait,
            WaitParams(condition: .stopped, name: "web", project: env.project, timeoutSeconds: 0.3),
            EnsureResult.self)
        guard case .success(let heldResult) = held else {
            Issue.record("wait for stopped failed: \(held)")
            return
        }
        #expect(heldResult.reason == .timeout)
        #expect(heldResult.server.phase == .failed)
        #expect(kill(pid_t(victim), 0) == 0, "the port-failed run \(victim) exited before stop")

        _ = try await router.attempt(
            .serverStop, ServerTargetParams(name: "web", project: env.project), ServerResult.self)
        let resolved = try await router.attempt(
            .serverWait,
            WaitParams(condition: .stopped, name: "web", project: env.project, timeoutSeconds: 10),
            EnsureResult.self)
        guard case .success(let resolvedResult) = resolved else {
            Issue.record("wait for stopped failed after stop: \(resolved)")
            return
        }
        #expect(resolvedResult.reason == nil)
        #expect(try await awaitExit(pid_t(victim), within: .seconds(5)))
    }

    /** Brings a router-started server to a port failure with its run still
        alive: a thief (another managed server) binds the victim's effective
        port after the victim's pre-check passed, answers its healthcheck, and
        the listen scan fails the victim for it. Polls through the router's
        status handler, the path every reader takes. */
    private func portFailedVictim(
        router: Router, registry: Registry, env: RouterEnv, sibling: String, port: Int, overridePort: Int? = nil
    ) async throws -> (failed: ServerStatus, thief: ServerSupervisor) {
        let fixture = try #require(fixtureServerExecutable())
        let target = ServerTargetParams(name: "web", port: overridePort, project: env.project)
        let start = try await router.attempt(.serverStart, target, ServerResult.self)
        guard case .success(let started) = start else {
            Issue.record("the victim did not start: \(start)")
            throw WireError(code: .internalError, message: "victim did not start")
        }
        #expect(started.server.pid != nil)
        let thiefPort = overridePort ?? port
        let thiefSpec = ServerSpec(
            command: [fixture, "--listen-tcp", String(thiefPort)], name: "web", port: thiefPort)
        let thief = ServerSupervisor(
            launcher: SubprocessLauncher(), paths: env.paths, projectPath: sibling,
            registry: registry, spec: thiefSpec)
        _ = await thief.start()
        let failed = try #require(try await failedStatus(router, project: env.project))
        #expect(failed.phase == .failed)
        #expect(failed.pid != nil)
        return (failed: failed, thief: thief)
    }

    /** A port-failed run is still a live process holding whatever the resource
        guards, so a pausing lock stops it and a non-pausing lock reports it as
        live, exactly like a running declarer. */
    @Test(arguments: [(TestPorts.port(14), true), (TestPorts.port(15), false)])
    func aLockPausesOrReportsALivePortFailedDeclarer(port: Int, pause: Bool) async throws {
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let registry = Registry(paths: env.paths)
        try await registry.register(
            project: env.project,
            spec: ServerSpec(
                command: ["/bin/sh", "-c", "sleep 30"], locks: [LockDeclaration(name: "data")],
                name: "web", port: port))
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let (failed, thief) = try await portFailedVictim(
            router: router, registry: registry, env: env, sibling: sibling, port: port)
        let victim = try #require(failed.pid)
        defer { kill(pid_t(victim), SIGKILL) }
        _ = await thief.stop(graceSeconds: 2, reason: "test cleanup")

        let acquired = try await router.attempt(
            .lockAcquire,
            LockParams(
                holderPid: Int(getpid()), pause: pause, project: env.project, resource: "data",
                resumeTimeoutSeconds: 1),
            LockResult.self)
        guard case .success(let lock) = acquired else {
            Issue.record("lock acquire failed: \(acquired)")
            return
        }
        if pause {
            #expect(lock.paused == ["web"])
            #expect(lock.live == nil)
            let gone = try await awaitExit(pid_t(victim), within: .seconds(5))
            #expect(gone, "the paused port-failed run \(victim) kept running")
        } else {
            #expect(lock.paused == [])
            #expect(lock.live == ["web"])
        }
        _ = try await router.attempt(
            .lockRelease,
            LockParams(
                holderPid: Int(getpid()), project: env.project, resource: "data",
                resumeTimeoutSeconds: 1),
            LockResult.self)
        try await teardown(router, env.project, "web")
    }

    /** A drifted run listens on a claimed secondary port instead of its
        primary. Ensuring it again must read that listener as the server's own
        live run (which `start` then replaces), never as an unmanaged squatter
        named by its own pid. */
    @Test func ensuringADriftedServerDoesNotCallItsOwnListenerUnmanaged() async throws {
        let fixture = try #require(fixtureServerExecutable())
        let env = try makeRouterEnv(named: "port")
        let port = TestPorts.port(16)
        let registry = Registry(paths: env.paths)
        try await registry.register(
            project: env.project,
            spec: ServerSpec(
                command: [fixture, "--listen-tcp", String(port + 1)],
                healthcheck: HealthCheckSpec(type: .none), name: "web",
                port: port, portSpan: 2))
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let target = ServerTargetParams(name: "web", project: env.project)
        _ = try await router.attempt(.serverStart, target, ServerResult.self)
        let drifted = try #require(try await failedStatus(router, project: env.project))
        #expect(drifted.phase == .failed)
        #expect(drifted.portConflict?.state == .drift)
        #expect(drifted.observedPort == port + 1)
        let oldPid = try #require(drifted.pid)
        defer { kill(pid_t(oldPid), SIGKILL) }

        let again = try await router.attempt(
            .serverEnsure, EnsureParams(name: "web", project: env.project, timeoutSeconds: 5), EnsureResult.self)
        guard case .success(let result) = again else {
            Issue.record("ensure refused the server's own live run: \(again)")
            return
        }
        let newPid = try #require(result.server.pid)
        #expect(newPid != oldPid)
        #expect(kill(pid_t(oldPid), 0) != 0, "the drifted run \(oldPid) kept running")
        try await teardown(router, env.project, "web")
    }

    /** A status read re-resolves committed config for a server with no live
        run. A port-failed run is live and was spawned from a materialized spec
        (here an overridden port rewrote the url), so reading its status must
        leave that spec alone. Its own foreign conflict also stays in place of
        a latent-conflict annotation. */
    @Test func aStatusReadKeepsALivePortFailedRunsSpawnSpec() async throws {
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let port = TestPorts.port(18)
        let overridePort = TestPorts.port(19)
        let registry = Registry(paths: env.paths)
        try await registry.register(
            project: env.project,
            spec: ServerSpec(
                command: ["/bin/sh", "-c", "sleep 30"], name: "web", port: port,
                url: "http://127.0.0.1:{port}/"))
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let (failed, thief) = try await portFailedVictim(
            router: router, registry: registry, env: env, sibling: sibling, port: port,
            overridePort: overridePort)
        let victim = try #require(failed.pid)
        defer { kill(pid_t(victim), SIGKILL) }
        /** Read again: the read that first saw `.failed` may have checked the
            phase a moment before the failure landed. */
        let reread = try await router.attempt(
            .serverStatus, ProjectParams(name: "web", project: env.project), ServerListResult.self)
        guard case .success(let list) = reread else {
            Issue.record("status read failed: \(reread)")
            return
        }
        let status = try #require(list.servers.first)
        #expect(status.phase == .failed)
        #expect(status.url == "http://127.0.0.1:\(overridePort)/")
        #expect(status.specStale != true)
        #expect(status.portConflict?.state == .foreign)
        _ = await thief.stop(graceSeconds: 2, reason: "test cleanup")
        try await teardown(router, env.project, "web")
    }

    /** The control. Same shape, except the supervised process owns the port, so
        the check must stay silent. Without this a probe that always reported a
        foreign owner would pass the test above and look like a working feature. */
    @Test func aServerThatOwnsItsPortStaysHealthy() async throws {
        guard let fixture = fixtureServerExecutable() else {
            Issue.record("fixture-server is not built; run swift build")
            return
        }
        let env = try makeRouterEnv(named: "port")
        let port = TestPorts.port(8)
        let registry = Registry(paths: env.paths)
        let spec = ServerSpec(
            command: [fixture, "--listen-tcp", String(port)], name: "web", port: port)
        let supervisor = ServerSupervisor(
            launcher: SubprocessLauncher(), paths: env.paths, projectPath: env.project,
            registry: registry, spec: spec)
        _ = await supervisor.start()
        /** The listen scan runs in its own task after health promotion, so wait
            for the scan's result rather than for `running` alone. */
        let settled = try await settle(supervisor) {
            ($0.phase == .running && $0.observedPort != nil) || $0.phase == .failed
        }
        #expect(settled.phase == .running)
        #expect(settled.portConflict == nil)
        #expect(settled.observedPort == port)
        let notes = await supervisor.logQuery(LogQueryOptions(streams: [.sys])).lines.map(\.text)
        #expect(!notes.contains { $0.hasPrefix("marked healthy, but nothing is listening") })
        _ = await supervisor.stop(graceSeconds: 2, reason: "test cleanup")
    }

    /** The field failure's trace: a check passed, and afterward nothing at all
        listens on the server's port, so the answer came from some other process.
        The server's own log says so once lsof has answered with no listener. */
    @Test func aPassWithNothingListeningAfterwardIsNotedInTheServersLog() async throws {
        let env = try makeRouterEnv(named: "port")
        let port = TestPorts.port(25)
        let registry = Registry(paths: env.paths)
        let spec = ServerSpec(
            command: ["/bin/sh", "-c", "sleep 30"], healthcheck: HealthCheckSpec(port: port, type: .tcp),
            name: "web", port: port)
        let supervisor = ServerSupervisor(
            launcher: SubprocessLauncher(), paths: env.paths, prober: PassingProber(),
            projectPath: env.project, registry: registry, spec: spec)
        _ = await supervisor.start()
        let noted = try await eventually(within: .seconds(6), every: .milliseconds(100)) {
            await supervisor.logQuery(LogQueryOptions(streams: [.sys])).lines.map(\.text).contains(
                "marked healthy, but nothing is listening on port \(port) now; some other process may have answered the check"
            )
        }
        #expect(noted, "the sys log never noted the empty listen scan")
        _ = await supervisor.stop(graceSeconds: 2, reason: "test cleanup")
    }

    /** An unmanaged listener on the port refuses the start with its pid and
        command in the message and `why` as the next step: the hint is a
        command to run, never a kill of a process directa does not own. */
    @Test(arguments: [true, false])
    func anUnmanagedListenerRefusesTheStartWithAWhyHint(lsofNamesIt: Bool) async throws {
        let env = try makeRouterEnv(named: "port")
        let port = TestPorts.port(33)
        let registry = Registry(paths: env.paths)
        try await registry.register(project: env.project, spec: sleeperSpec(name: "web", port: port))
        let router = Router(
            launcher: SubprocessLauncher(), paths: env.paths,
            portProbe: PortProbe(
                isListening: { $0 == port },
                listenerInfo: { _ in lsofNamesIt ? (pid: 4242, command: "stand-in listener") : nil }),
            registry: registry)

        let refused = try await router.attempt(
            .serverStart, ServerTargetParams(name: "web", project: env.project), ServerResult.self)
        guard case .failure(let error) = refused else {
            Issue.record("expected the unmanaged listener to refuse the start")
            return
        }
        #expect(error.code == .portHeld)
        #expect(
            error.message
                == (lsofNamesIt
                    ? "port \(port) is held by unmanaged pid 4242 (stand-in listener)"
                    : "port \(port) already has a listener that directa does not manage"))
        #expect(
            error.hint
                == "run: directa why web --project \(ShellWord.singleQuoted(canonicalProjectPath(env.project)))")
    }

    /** `ensure` over a port-failed run stops it first. A listener that the
        stop did not remove would answer the next run's first health check, so
        the ensure is refused with the listener named and nothing is spawned. */
    @Test func ensureOverAPortFailedRunIsRefusedWhileAListenerOutlivesItsStop() async throws {
        let fixture = try #require(fixtureServerExecutable())
        let env = try makeRouterEnv(named: "port")
        let port = TestPorts.port(26)
        let lingering = LingeringListener(reports: .outsider)
        let registry = Registry(paths: env.paths)
        try await registry.register(
            project: env.project,
            spec: ServerSpec(
                command: [fixture, "--listen-tcp", String(port + 1)],
                healthcheck: HealthCheckSpec(type: .none), name: "web",
                port: port, portSpan: 2))
        let router = Router(
            launcher: SubprocessLauncher(), paths: env.paths, portProbe: lingering.probe,
            registry: registry,
            stopTiming: StopTiming(graceSeconds: 2, overtimeSeconds: 2, portClearSeconds: 0.3))
        let target = ServerTargetParams(name: "web", project: env.project)
        _ = try await router.attempt(.serverStart, target, ServerResult.self)
        let drifted = try #require(try await failedStatus(router, project: env.project))
        #expect(drifted.phase == .failed)
        let oldPid = try #require(drifted.pid)
        defer { kill(pid_t(oldPid), SIGKILL) }
        lingering.watch(pid: pid_t(oldPid))

        let refused = try await router.attempt(
            .serverEnsure, EnsureParams(name: "web", project: env.project, timeoutSeconds: 5),
            EnsureResult.self)
        guard case .failure(let error) = refused else {
            Issue.record("ensure spawned beside a listener the stop did not remove: \(refused)")
            return
        }
        #expect(error.code == .portHeld)
        #expect(error.message.contains("pid \(getpid()) (stand-in listener)"))
        let status = try #require(
            try await router.call(
                .serverStatus, ProjectParams(name: "web", project: env.project), ServerListResult.self
            ).servers.first)
        #expect(status.phase == .stopped)
        #expect(status.pid == nil)
    }

    /** `up` prepares every member before it starts any. A later member's
        refusal ends the rollout, so a port-failed member ahead of it keeps its
        run: stopping it is part of starting it again, which never happens. */
    @Test func anUpRefusedAtALaterMemberLeavesAPortFailedMemberRunning() async throws {
        let fixture = try #require(fixtureServerExecutable())
        let env = try makeRouterEnv(named: "port")
        let port = TestPorts.port(28)
        let otherPort = TestPorts.port(31)
        let registry = Registry(paths: env.paths)
        try await registry.register(
            project: env.project,
            spec: ServerSpec(
                command: [fixture, "--listen-tcp", String(port + 1)],
                healthcheck: HealthCheckSpec(type: .none), name: "web",
                port: port, portSpan: 2))
        try await registry.register(
            project: env.project, spec: sleeperSpec(name: "x-other", port: otherPort))
        let router = Router(
            launcher: SubprocessLauncher(), paths: env.paths,
            portProbe: PortProbe(
                isListening: { $0 == otherPort },
                listenerInfo: { _ in (pid: 4242, command: "stand-in listener") }),
            registry: registry,
            stopTiming: StopTiming(graceSeconds: 2, overtimeSeconds: 2, portClearSeconds: 0.3))
        _ = try await router.attempt(
            .serverStart, ServerTargetParams(name: "web", project: env.project), ServerResult.self)
        let drifted = try #require(try await failedStatus(router, project: env.project))
        #expect(drifted.phase == .failed)
        let oldPid = try #require(drifted.pid)
        defer { kill(pid_t(oldPid), SIGKILL) }

        let refused = try await router.attempt(
            .groupUp, GroupParams(project: env.project, timeoutSeconds: 5), GroupResult.self)
        guard case .failure(let error) = refused else {
            Issue.record("expected the held port to refuse the rollout")
            return
        }
        #expect(error.code == .portHeld)

        let status = try #require(
            try await router.call(
                .serverStatus, ProjectParams(name: "web", project: env.project), ServerListResult.self
            ).servers.first)
        #expect(status.phase == .failed)
        #expect(status.pid == oldPid)
        #expect(kill(pid_t(oldPid), 0) == 0)

        _ = try await router.call(
            .serverStop, ServerTargetParams(name: "web", project: env.project), ServerResult.self)
    }

    /** ATTACK: the server's own listener lives outside its process tree. A
        container-backed server (docker compose) is the common shape: the
        listening socket belongs to the runtime, never to our children. Modelled
        here by a middle process that exits, reparenting the listener to launchd
        and out of the ppid chain the descendant sweep walks. Nothing was stolen,
        so failing this server would be wrong. */
    @Test func aServerWhoseListenerLeftTheProcessTreeIsNotTheft() async throws {
        guard let fixture = fixtureServerExecutable() else {
            Issue.record("fixture-server is not built; run swift build")
            return
        }
        let env = try makeRouterEnv(named: "port")
        let port = TestPorts.port(9)
        let registry = Registry(paths: env.paths)
        /** The inner shell exits at once, so the listener reparents away. The
            outer shell stays alive as the supervised root. */
        let spec = ServerSpec(
            command: [
                "/bin/sh", "-c",
                "/bin/sh -c '\(fixture) --listen-tcp \(port) >/dev/null 2>&1 &' ; sleep 30",
            ],
            name: "web", port: port)
        let supervisor = ServerSupervisor(
            launcher: SubprocessLauncher(), paths: env.paths, projectPath: env.project,
            registry: registry, spec: spec)
        _ = await supervisor.start()
        let settled = try await settle(supervisor) {
            $0.phase == .failed || ($0.phase == .running && $0.portConflict != nil)
        }
        _ = await supervisor.stop(graceSeconds: 2, reason: "test cleanup")
        /** The reparented listener outlives the supervised tree by construction. */
        for stray in await PortGuard.listenerPids(port: port) { kill(pid_t(stray), SIGKILL) }
        #expect(settled.phase != .failed)
    }

    /** ATTACK: a stale state row names a pid that macOS later handed to an
        unrelated process. Matching on the number alone would accuse an innocent
        managed server and fail this one for it. The row here claims a start time
        an hour before the listener actually started, which is what a recycled
        pid looks like. */
    @Test func aRecycledPidIsNotMistakenForAManagedThief() async throws {
        guard let fixture = fixtureServerExecutable() else {
            Issue.record("fixture-server is not built; run swift build")
            return
        }
        let env = try makeRouterEnv(named: "port")
        let sibling = try env.sibling(named: "sibling")
        let port = TestPorts.port(10)
        let registry = Registry(paths: env.paths)
        /** An unmanaged listener, started now. */
        let stranger = Process()
        stranger.executableURL = URL(fileURLWithPath: fixture)
        stranger.arguments = ["--listen-tcp", String(port)]
        stranger.standardOutput = FileHandle.nullDevice
        stranger.standardError = FileHandle.nullDevice
        try stranger.run()
        defer { stranger.terminate() }
        try #require(try await eventually(within: .seconds(10)) { await PortGuard.isListening(port: port) })

        /** A stale row for another project claiming that very pid, recorded an
            hour ago: the pid matches, the identity cannot. */
        try await registry.register(project: sibling, spec: sleeperSpec(name: "web", port: port))
        try await registry.updateState(serverID: serverID(project: sibling, name: "web"), writer: .router) {
            entry in
            entry.phase = .running
            entry.pid = Int(stranger.processIdentifier)
            entry.startedAt = Date().addingTimeInterval(-3600)
        }

        let spec = ServerSpec(command: ["/bin/sh", "-c", "sleep 30"], name: "web", port: port)
        try await registry.register(project: env.project, spec: spec)
        let supervisor = ServerSupervisor(
            launcher: SubprocessLauncher(), paths: env.paths, projectPath: env.project,
            registry: registry, spec: spec)
        _ = await supervisor.start()
        let settled = try await settle(supervisor) {
            $0.phase == .failed || ($0.phase == .running && $0.portConflict != nil)
        }
        _ = await supervisor.stop(graceSeconds: 2, reason: "test cleanup")
        /** Annotated, never failed: the accusation could not be substantiated. */
        #expect(settled.phase != .failed)
        #expect(settled.portConflict?.state == .foreign)
    }

    /** A port lookup that hangs (here a helper that backgrounds a process
        holding its output, standing in for an `lsof` stuck on a wedged
        socket) answers "no evidence" at its deadline rather than holding a
        lane thread until the process lets go, and the holder is killed with
        it. The holder outlives the longest deadline by far, so the two are
        told apart by a wide margin.

        An attempt whose deadline passed before the shell started the holder
        proves nothing (there is no pid file, and nothing held the output),
        and a busy machine can take longer than a short deadline to spawn it,
        so such an attempt is repeated with a longer one. The lookup runs on a
        lane of its own: the shared system lane may be queued behind other
        tests' helpers, and a wait there would be counted as this lookup's. */
    @Test func aHungPortLookupEndsAtItsDeadline() async throws {
        let base = try TemporaryTree.directory(named: "hung-lookup")
        let pidFile = base.appending(path: "holder.pid").path
        let lane = BlockingLane(name: "hung-lookup", width: 1)
        let holderLifetime = Duration.seconds(60)
        for timeoutSeconds in [0.5, 2, 8] {
            try? FileManager.default.removeItem(atPath: pidFile)
            let started = ContinuousClock.now
            let answer = await lane.run {
                PortGuard.output(
                    "/bin/sh",
                    ["-c", "echo 4242; sleep \(Int(holderLifetime / .seconds(1))) & echo $! > '\(pidFile)'"],
                    timeoutSeconds: timeoutSeconds)
            }
            let elapsed = started.duration(to: .now)
            guard
                let holder = (try? String(contentsOfFile: pidFile, encoding: .utf8))
                    .flatMap({ pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
            else { continue }
            #expect(answer == nil)
            #expect(elapsed < holderLifetime / 2, "the port lookup waited \(elapsed) for a process holding its output")
            let gone = try await awaitExit(holder, within: .seconds(5))
            if !gone { kill(holder, SIGKILL) }
            #expect(gone, "the process holding the lookup's output (pid \(holder)) outlived the deadline")
            return
        }
        Issue.record("the shell never started the holder, even with an 8 s deadline")
    }

    private func teardown(_ router: Router, _ project: String, _ name: String) async throws {
        _ = try await router.attempt(.serverStop, ServerTargetParams(name: name, project: project), ServerResult.self)
    }

    private func writeDevserversPort(project: String, name: String, port: Int) throws {
        let body = """
        {
          "servers": {
            "\(name)": { "command": ["/bin/sh", "-c", "sleep 60"], "port": \(port) }
          },
          "version": 1
        }
        """
        try Data(body.utf8).write(to: URL(fileURLWithPath: project).appending(path: "devservers.json"))
    }
}
