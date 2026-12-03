import DirectaKit
import DirectaTestSupport
import Foundation
import Testing
import os

@testable import DirectaDaemonCore

/** Under the background agent a daemon restart or upgrade hands the servers to
    the next daemon: the old one exits without stopping anything, and the next
    adopts the still-running launchd child jobs the way it adopts a jetsam
    survivor. This suite holds the daemon-side half (`daemon.shutdown` with
    `handoff`), the SIGTERM that follows it, and the CLI-side order of a
    restart. */
@Suite(.serialized, .temporaryTree) struct DaemonHandoffTests {
    /** What a test's stand-in for the process exit saw, plus an optional side
        effect (the real exit is `DaemonTelemetry.exit`, which would end the
        test run). */
    private final class ExitRecorder: Sendable {
        private let onExit: @Sendable (String) -> Void
        private let seen = OSAllocatedUnfairLock(initialState: [String]())

        init(onExit: @escaping @Sendable (String) -> Void = { _ in }) {
            self.onExit = onExit
        }

        var reasons: [String] { seen.withLock { $0 } }

        func record(_ reason: String) {
            seen.withLock { $0.append(reason) }
            onExit(reason)
        }

        func firstReason() async throws -> String? {
            try await firstAnswer(within: .seconds(10)) { reasons.first }
        }
    }

    private func writeConfig(port: Int, project: String) throws {
        let fixture = try #require(fixtureServerExecutable())
        let body = """
            {
              "servers": {
                "web": {
                  "command": ["\(fixture)", "--listen-tcp", "\(port)", "--quiet"],
                  "healthcheck": { "type": "tcp", "port": \(port) },
                  "port": \(port)
                }
              },
              "version": 1
            }
            """
        try Data(body.utf8)
            .write(to: URL(fileURLWithPath: project).appending(path: "devservers.json"))
    }

    private func agentJobs(listing jobs: [LaunchdJobs.ChildJob] = []) -> AgentJobs {
        AgentJobs(bootOut: { _ in }, listChildJobs: { .listed(jobs) })
    }

    /** A router with `web` running, and the pid it runs as. */
    private func startedRouter(
        agentMode: Bool, env: RouterEnv, exits: ExitRecorder, offset: Int
    ) async throws -> (router: Router, pid: pid_t, registry: Registry) {
        try writeConfig(port: TestPorts.port(offset), project: env.project)
        let registry = Registry(paths: env.paths)
        try await registry.setTrusted(project: env.project)
        let router = Router(
            agentJobs: agentMode ? agentJobs() : nil,
            exitProcess: { exits.record($0) },
            launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let started = try await router.call(
            .serverEnsure, EnsureParams(name: "web", project: env.project, timeoutSeconds: 10),
            EnsureResult.self)
        #expect(started.server.phase == .running)
        return (router, pid_t(try #require(started.server.pid)), registry)
    }

    /** Ends the server and waits for every router's supervisor to record it,
        so no write lands in the test's tree after the test returns. */
    private func finish(pid: pid_t, routers: [Router], project: String) async throws {
        kill(pid, SIGKILL)
        for router in routers {
            let settled = try await eventually(within: .seconds(10)) {
                let phase = try await router.call(
                    .serverStatus, ProjectParams(project: project), ServerListResult.self
                ).servers.first { $0.server == "web" }?.phase
                return phase == .crashed || phase == .stopped
            }
            #expect(settled)
        }
    }

    private func eventKinds(_ router: Router, _ project: String) async throws -> [EventRecord] {
        try await router.call(
            .eventsQuery, EventsQueryParams(project: project), EventsQueryResult.self
        ).events
    }

    private func stoppedIntentExists(_ env: RouterEnv) -> Bool {
        FileManager.default.fileExists(atPath: env.paths.stoppedIntentFile.path)
    }

    /** The agent-mode handoff: nothing stops, nothing is recorded as a stop, the
        restore intent and the stop marker are untouched, and the row the next
        daemon reads names the live pid. */
    @Test func aHandoffExitLeavesTheServerRunningAndItsRowAdoptable() async throws {
        let env = try makeRouterEnv(named: "handoff")
        let exits = ExitRecorder()
        let (router, pid, registry) = try await startedRouter(
            agentMode: true, env: env, exits: exits, offset: 501)
        defer { kill(pid, SIGKILL) }
        let id = serverID(project: env.project, name: "web")
        let before = try #require(await registry.persistedState(serverID: id))

        _ = try await router.call(.daemonShutdown, ShutdownParams(handoff: true), WireEmpty.self)

        #expect(try await exits.firstReason() == "daemon.shutdown handoff")
        #expect(kill(pid, 0) == 0)
        #expect(try await eventKinds(router, env.project).filter { $0.kind == .stopped }.isEmpty)
        #expect(!stoppedIntentExists(env))
        let after = try #require(await registry.persistedState(serverID: id))
        /** The row keeps the phase the spawn recorded; a promotion to
            `running` is not persisted, and recovery reads either as live. */
        #expect(after.phase == .starting || after.phase == .running)
        #expect(after.pid == Int(pid))
        #expect(after.resumeOnBoot == true)
        #expect(after.startedAt == before.startedAt)
        #expect(after.startedAt != nil)

        try await finish(pid: pid, routers: [router], project: env.project)
    }

    /** The whole handoff: the next daemon reads the rows the first one left,
        finds the job still listed, and attaches to the same pid without
        spawning or recording a crash. */
    @Test func theNextDaemonAdoptsWhatAHandoffLeftRunning() async throws {
        let env = try makeRouterEnv(named: "handoff-adopt")
        let exits = ExitRecorder()
        let (first, pid, _) = try await startedRouter(
            agentMode: true, env: env, exits: exits, offset: 502)
        defer { kill(pid, SIGKILL) }
        _ = try await first.call(.daemonShutdown, ShutdownParams(handoff: true), WireEmpty.self)
        _ = try await exits.firstReason()

        let gate = AdoptGate()
        defer { gate.signal(.exitedStatusUnknown) }
        let next = Router(
            agentJobs: agentJobs(listing: [
                LaunchdJobs.ChildJob(label: "dev.quantizor.directa.job.handoff", pid: pid)
            ]),
            launcher: FakeAdoptLauncher(gate: gate), paths: env.paths,
            registry: Registry(paths: env.paths))
        await next.recoverAtStartup()

        let adopted = try await eventually(within: .seconds(10)) {
            try await next.call(
                .serverStatus, ProjectParams(project: env.project), ServerListResult.self
            ).servers.first { $0.server == "web" }.map { $0.pid == Int(pid) && $0.phase == .running }
                ?? false
        }
        #expect(adopted)
        #expect(await gate.callCount == 1)
        let events = try await eventKinds(next, env.project)
        #expect(events.filter { $0.kind == .crashed }.isEmpty)
        #expect(events.contains { $0.kind == .started && ($0.detail ?? "").contains("adopted pid") })
        #expect(events.filter { $0.kind == .stopped }.isEmpty)
        #expect(kill(pid, 0) == 0)

        gate.signal(.signaled(signal: Int(SIGKILL)))
        try await finish(pid: pid, routers: [first, next], project: env.project)
    }

    private func outSpool(_ env: RouterEnv) -> URL {
        env.paths.spoolOutFile(project: canonicalProjectPath(env.project), server: "web")
    }

    /** What the child prints: appended through a descriptor of its own, the
        way launchd's O_APPEND open of the spool writes. */
    private func childPrints(_ text: String, to spool: URL) throws {
        let handle = try FileHandle(forWritingTo: spool)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    /** The server's `out` lines in the structured log, as the router answers
        them. The fixture's own output is left out: its listening line, and
        its heartbeats (its stdout is a file, so they arrive in blocks or not
        at all). */
    private func outLines(_ router: Router, _ env: RouterEnv) async throws -> [String] {
        try await router.call(
            .logsQuery, LogsQueryParams(name: "web", project: env.project, streams: [.out]), LogsQueryResult.self
        ).lines.map(\.text).filter { !$0.hasPrefix("heartbeat") && !$0.hasPrefix("listening on") }
    }

    /** A second daemon over the first's files, adopting `pid`; returns once
        the adoption shows in the next daemon's status. */
    private func adoptingRouter(
        pid: pid_t, env: RouterEnv, gate: AdoptGate, registry: Registry
    ) async throws -> Router {
        let next = Router(
            agentJobs: agentJobs(listing: [
                LaunchdJobs.ChildJob(label: "dev.quantizor.directa.job.handoff-logs", pid: pid)
            ]),
            launcher: FakeAdoptLauncher(gate: gate), paths: env.paths, registry: registry)
        await next.recoverAtStartup()
        let adopted = try await eventually(within: .seconds(10)) {
            try await next.call(
                .serverStatus, ProjectParams(project: env.project), ServerListResult.self
            ).servers.first { $0.server == "web" }.map { $0.pid == Int(pid) && $0.phase == .running }
                ?? false
        }
        #expect(adopted)
        return next
    }

    /** Output the child wrote while no daemon tailed its spool (the bounce)
        reaches the structured log once. The first daemon logs up to the
        handoff, the child then finishes a torn line and writes two more, and
        the adopting daemon logs all of it plus what comes after, with no
        line repeated or dropped. The recorded positions serve that one
        adoption: the adopting daemon clears them. */
    @Test func linesWrittenDuringTheBounceReachTheAdoptingDaemonsLogOnce() async throws {
        let env = try makeRouterEnv(named: "handoff-logs")
        let exits = ExitRecorder()
        let (first, pid, registry) = try await startedRouter(
            agentMode: true, env: env, exits: exits, offset: 520)
        defer { kill(pid, SIGKILL) }
        let id = serverID(project: env.project, name: "web")
        let spool = outSpool(env)
        try childPrints("before 1\nbefore 2\ntorn-", to: spool)

        _ = try await first.call(.daemonShutdown, ShutdownParams(handoff: true), WireEmpty.self)
        _ = try await exits.firstReason()

        let loggedByFirst = try await outLines(first, env)
        #expect(loggedByFirst == ["before 1", "before 2"])
        #expect(try #require(await registry.persistedState(serverID: id)).spoolPositions?.out != nil)
        try childPrints("line\nduring 1\nduring 2\n", to: spool)

        let gate = AdoptGate()
        defer { gate.signal(.exitedStatusUnknown) }
        let nextRegistry = Registry(paths: env.paths)
        let next = try await adoptingRouter(pid: pid, env: env, gate: gate, registry: nextRegistry)
        try childPrints("after 1\n", to: spool)

        let sawLast = try await eventually(within: .seconds(10)) {
            try await outLines(next, env).contains("after 1")
        }
        #expect(sawLast)
        let loggedByNext = try await outLines(next, env)
        #expect(loggedByNext == ["before 1", "before 2", "torn-line", "during 1", "during 2", "after 1"])
        #expect(await nextRegistry.persistedState(serverID: id)?.spoolPositions == nil)

        gate.signal(.signaled(signal: Int(SIGKILL)))
        try await finish(pid: pid, routers: [first, next], project: env.project)
    }

    /** A spool replaced during the bounce is a different file from the one
        the positions describe, so the adopting daemon starts at its end and
        logs only what is written after. */
    @Test func aSpoolReplacedDuringTheBounceStartsAtItsEnd() async throws {
        let env = try makeRouterEnv(named: "handoff-replaced")
        let exits = ExitRecorder()
        let (first, pid, _) = try await startedRouter(
            agentMode: true, env: env, exits: exits, offset: 521)
        defer { kill(pid, SIGKILL) }
        let spool = outSpool(env)
        try childPrints("before 1\n", to: spool)

        _ = try await first.call(.daemonShutdown, ShutdownParams(handoff: true), WireEmpty.self)
        _ = try await exits.firstReason()

        let replacement = spool.deletingLastPathComponent().appending(path: "replacement.spool")
        try Data("old 1\nold 2\n".utf8).write(to: replacement)
        try FileManager.default.removeItem(at: spool)
        try FileManager.default.moveItem(at: replacement, to: spool)

        let gate = AdoptGate()
        defer { gate.signal(.exitedStatusUnknown) }
        let next = try await adoptingRouter(
            pid: pid, env: env, gate: gate, registry: Registry(paths: env.paths))
        /** The adopting tailer seeds at the end of the file on its first
            drain, which can land after a single write, so the child keeps
            writing markers until one is logged. */
        let sawMarker = try await eventually(within: .seconds(10), every: .milliseconds(50)) {
            try childPrints("marker\n", to: spool)
            return try await outLines(next, env).contains("marker")
        }
        #expect(sawMarker)
        let loggedByNext = try await outLines(next, env)
        #expect(loggedByNext.filter { $0 != "marker" } == ["before 1"])

        gate.signal(.signaled(signal: Int(SIGKILL)))
        try await finish(pid: pid, routers: [first, next], project: env.project)
    }

    /** Positions recorded for an adoption that never happened do not outlive
        the run: a fresh start clears them. */
    @Test func aFreshStartClearsTheRecordedPositions() async throws {
        let env = try makeRouterEnv(named: "handoff-fresh")
        let exits = ExitRecorder()
        let (first, pid, registry) = try await startedRouter(
            agentMode: true, env: env, exits: exits, offset: 522)
        defer { kill(pid, SIGKILL) }
        let id = serverID(project: env.project, name: "web")
        _ = try await first.call(.daemonShutdown, ShutdownParams(handoff: true), WireEmpty.self)
        _ = try await exits.firstReason()
        #expect(try #require(await registry.persistedState(serverID: id)).spoolPositions != nil)
        try await finish(pid: pid, routers: [first], project: env.project)

        let second = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let restarted = try await second.call(
            .serverEnsure, EnsureParams(name: "web", project: env.project, timeoutSeconds: 10),
            EnsureResult.self)
        let freshPid = pid_t(try #require(restarted.server.pid))
        defer { kill(freshPid, SIGKILL) }

        #expect(freshPid != pid)
        #expect(await registry.persistedState(serverID: id)?.spoolPositions == nil)

        try await finish(pid: freshPid, routers: [second], project: env.project)
    }

    /** Anything but an agent-mode handoff is a drain: a plain shutdown from
        `daemon stop`, uninstall, and a client that predates the field, a
        handoff that names false, and a handoff asked of a daemon that is not
        the agent (only launchd child jobs can be adopted). */
    @Test(arguments: [
        (agentMode: true, handoff: Bool?.none),
        (agentMode: true, handoff: false),
        (agentMode: false, handoff: true),
    ])
    func everyOtherShutdownDrainsAndWritesTheStopMarker(agentMode: Bool, handoff: Bool?) async throws {
        let env = try makeRouterEnv(named: "handoff-drain")
        let exits = ExitRecorder()
        let (router, pid, registry) = try await startedRouter(
            agentMode: agentMode, env: env, exits: exits, offset: 503)
        defer { kill(pid, SIGKILL) }

        _ = try await router.call(.daemonShutdown, ShutdownParams(handoff: handoff), WireEmpty.self)

        #expect(try await exits.firstReason() == "daemon.shutdown request")
        #expect(try await awaitExit(pid, within: .seconds(10)))
        let stopped = try await eventKinds(router, env.project).filter { $0.kind == .stopped }
        let expectedDetail =
            handoff == true
            ? "daemon shutting down: daemon.shutdown (handoff)"
            : "daemon shutting down: daemon.shutdown"
        #expect(stopped.map(\.detail) == [expectedDetail])
        #expect(stoppedIntentExists(env))
        let row = try #require(
            await registry.persistedState(serverID: serverID(project: env.project, name: "web")))
        #expect(row.phase == .stopped)
        #expect(row.resumeOnBoot == true)
    }

    /** A client that predates the field sends `{}`, which is a drain. */
    @Test func aShutdownWithEmptyParamsDrains() async throws {
        let env = try makeRouterEnv(named: "handoff-legacy")
        let exits = ExitRecorder()
        let (router, pid, _) = try await startedRouter(
            agentMode: true, env: env, exits: exits, offset: 504)
        defer { kill(pid, SIGKILL) }

        _ = try await router.call(.daemonShutdown, WireEmpty(), WireEmpty.self)

        #expect(try await exits.firstReason() == "daemon.shutdown request")
        #expect(try await awaitExit(pid, within: .seconds(10)))
        #expect(stoppedIntentExists(env))
    }

    /** The bounce that follows a handoff sends the old daemon SIGTERM
        (`kickstart -k`), whose handler drains. Once the handoff began the
        drain must not run, or the servers it handed on die anyway. */
    @Test func aSigtermAfterAHandoffDoesNotDrain() async throws {
        let env = try makeRouterEnv(named: "handoff-sigterm")
        let exits = ExitRecorder()
        let (router, pid, _) = try await startedRouter(
            agentMode: true, env: env, exits: exits, offset: 505)
        defer { kill(pid, SIGKILL) }
        _ = try await router.call(.daemonShutdown, ShutdownParams(handoff: true), WireEmpty.self)
        _ = try await exits.firstReason()

        await router.drainOnTermination()

        #expect(kill(pid, 0) == 0)
        #expect(try await eventKinds(router, env.project).filter { $0.kind == .stopped }.isEmpty)

        try await finish(pid: pid, routers: [router], project: env.project)
    }

    /** Without a handoff SIGTERM keeps draining (logout, machine shutdown). */
    @Test func aSigtermWithoutAHandoffStillDrains() async throws {
        let env = try makeRouterEnv(named: "handoff-sigterm-drain")
        let exits = ExitRecorder()
        let (router, pid, _) = try await startedRouter(
            agentMode: true, env: env, exits: exits, offset: 506)
        defer { kill(pid, SIGKILL) }

        await router.drainOnTermination()

        #expect(try await awaitExit(pid, within: .seconds(10)))
        let stopped = try await eventKinds(router, env.project).filter { $0.kind == .stopped }
        #expect(stopped.map(\.detail) == ["daemon shutting down: SIGTERM"])
    }

    /** The order of a restart against a real socket: the old daemon is asked to
        hand off and has exited before launchd is asked to restart the job, its
        server is still running when launchd does, the stop marker is gone
        afterward, and the next daemon holds the same pid. */
    @Test func restartHandsOffBeforeItBouncesTheJob() async throws {
        let env = try makeRouterEnv(named: "handoff-restart")
        try FileManager.default.createDirectory(at: env.paths.dataDir, withIntermediateDirectories: true)
        let socketPath = env.paths.socketPath
        let journal = OSAllocatedUnfairLock(initialState: [String]())
        let exits = ExitRecorder(onExit: { reason in
            journal.withLock { $0.append("exit: \(reason)") }
            /** The socket going away is what the CLI reads as the daemon
                having exited. */
            unlink(socketPath)
        })
        let (first, pid, _) = try await startedRouter(
            agentMode: true, env: env, exits: exits, offset: 507)
        let firstServer = try ControlServer(router: first, socketPath: socketPath)
        try await firstServer.startAccepting()
        defer { withExtendedLifetime(firstServer) {} }

        let gate = AdoptGate()
        defer { gate.signal(.exitedStatusUnknown) }
        let nextDaemon = OSAllocatedUnfairLock<(router: Router, server: ControlServer)?>(initialState: nil)
        let launchctl: LaunchdAdmin.Launchctl = { arguments in
            journal.withLock {
                $0.append("launchctl \(arguments.first ?? "")")
                $0.append("server running: \(kill(pid, 0) == 0)")
            }
            let router = Router(
                agentJobs: AgentJobs(
                    bootOut: { _ in },
                    listChildJobs: {
                        .listed([LaunchdJobs.ChildJob(label: "dev.quantizor.directa.job.restart", pid: pid)])
                    }),
                launcher: FakeAdoptLauncher(gate: gate), paths: env.paths,
                registry: Registry(paths: env.paths))
            do {
                let server = try ControlServer(router: router, socketPath: socketPath)
                await router.setRestoring(true)
                try await server.startAccepting()
                await router.recoverAtStartup()
                await router.setRestoring(false)
                nextDaemon.withLock { $0 = (router, server) }
                return (status: 0, output: "")
            } catch {
                return (status: 1, output: "\(error)")
            }
        }

        let bounced = try await LaunchdAdmin.restart(paths: env.paths, launchctl: launchctl)

        #expect(bounced.map(\.name) == ["web"])
        #expect(
            journal.withLock { $0 }
                == ["exit: daemon.shutdown handoff", "launchctl kickstart", "server running: true"])
        #expect(!stoppedIntentExists(env))
        let next = try #require(nextDaemon.withLock { $0 }).router
        let adopted = try await eventually(within: .seconds(10)) {
            try await next.call(
                .serverStatus, ProjectParams(project: env.project), ServerListResult.self
            ).servers.first { $0.server == "web" }.map { $0.pid == Int(pid) && $0.phase == .running }
                ?? false
        }
        #expect(adopted)
        #expect(await gate.callCount == 1)
        #expect(try await eventKinds(next, env.project).filter { $0.kind == .stopped }.isEmpty)

        gate.signal(.signaled(signal: Int(SIGKILL)))
        try await finish(pid: pid, routers: [first, next], project: env.project)
    }

    /** Every way a daemon exits seals the machine budget before its clients'
        sockets close: a handoff and a drain before the shutdown answer goes
        out, SIGTERM before its drain. The leases file then still holds the
        lease the client held, and the next daemon restores it while its
        holder lives. */
    @Test(arguments: ["handoff", "drain", "sigterm"])
    func aDaemonExitKeepsTheBudgetLeasesForTheNextDaemon(exit: String) async throws {
        let env = try makeRouterEnv(named: "handoff-budget-\(exit)")
        try FileManager.default.createDirectory(at: env.paths.dataDir, withIntermediateDirectories: true)
        let exits = ExitRecorder()
        let first = Router(
            agentJobs: agentJobs(),
            exitProcess: { exits.record($0) },
            launcher: SubprocessLauncher(),
            paths: env.paths,
            registry: Registry(paths: env.paths))
        let socketPath = env.paths.socketPath
        let server = try ControlServer(router: first, socketPath: socketPath)
        try await server.startAccepting()
        defer {
            withExtendedLifetime(server) {}
            try? FileManager.default.removeItem(atPath: socketPath)
        }

        let holderPid = try spawnReapedSessionLeader(["/bin/sleep", "60"])
        var holderEnded = false
        defer { if !holderEnded { kill(holderPid, SIGKILL) } }

        let client = DaemonClient(socketPath: socketPath)
        let acquired = try await client.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: env.project, holderPid: Int(holderPid), kind: "test", label: "surviving-run",
                pid: Int(holderPid)),
            expecting: BudgetAcquireResult.self)
        let held = try await first.call(.budgetStatus, WireEmpty(), BudgetStatusResult.self).leases
        #expect(held.map(\.leaseId) == [acquired.leaseId])
        let sealed = try #require(try AtomicFile.load(BudgetLeasesFile.self, from: env.paths.budgetLeasesFile))

        switch exit {
        case "handoff":
            _ = try await first.call(.daemonShutdown, ShutdownParams(handoff: true), WireEmpty.self)
            await client.close()
            #expect(try await exits.firstReason() == "daemon.shutdown handoff")
        case "drain":
            _ = try await first.call(.daemonShutdown, ShutdownParams(handoff: false), WireEmpty.self)
            await client.close()
            #expect(try await exits.firstReason() == "daemon.shutdown request")
        default:
            await first.drainOnTermination()
            await client.close()
        }
        let rewritten = try await eventually(within: .milliseconds(500)) {
            try AtomicFile.load(BudgetLeasesFile.self, from: env.paths.budgetLeasesFile) != sealed
        }
        #expect(!rewritten)

        let next = Router(
            agentJobs: agentJobs(),
            launcher: SubprocessLauncher(),
            paths: env.paths,
            registry: Registry(paths: env.paths))
        await next.recoverAtStartup()
        let restored = try await next.call(.budgetStatus, WireEmpty(), BudgetStatusResult.self).leases
        #expect(restored.map(\.leaseId) == held.map(\.leaseId))
        #expect(restored.map(\.label) == held.map(\.label))
        #expect(restored.map(\.pid) == held.map(\.pid))
        #expect(restored.map(\.warming) == [false])

        await next.drainAll()
        kill(holderPid, SIGKILL)
        #expect(try await awaitExit(holderPid, within: .seconds(5)))
        holderEnded = true
    }

    /** A shutdown that lands while boot restore is still running seals the
        budget before restore reaches it, so restore never rewrites the file
        the next daemon reads. */
    @Test func aShutdownBeforeBudgetRestoreLeavesTheLeasesFileUnwritten() async throws {
        let env = try makeRouterEnv(named: "handoff-budget-early")
        try FileManager.default.createDirectory(at: env.paths.dataDir, withIntermediateDirectories: true)
        let exited = try await TestProcess.run("/usr/bin/true", [])
        let unrestorable = PersistedBudgetLease(
            holder: ProcessIdentity(pid: exited.pid, startMicroseconds: 0, startSeconds: 1, uniqueID: nil),
            lease: PersistedLeaseDetails(
                checkout: env.project, kind: "test", label: "unrestored",
                leaseId: "unrestored", pid: Int(exited.pid),
                startedAt: Date(timeIntervalSince1970: 1_752_868_000)))
        try AtomicFile.write(
            JSONCoding.fileEncoder().encode(BudgetLeasesFile(leases: [unrestorable])),
            to: env.paths.budgetLeasesFile)
        let written = try Data(contentsOf: env.paths.budgetLeasesFile)

        let exits = ExitRecorder()
        let router = Router(
            agentJobs: agentJobs(),
            exitProcess: { exits.record($0) },
            launcher: SubprocessLauncher(),
            paths: env.paths,
            registry: Registry(paths: env.paths))
        await router.setRestoring(true)
        _ = try await router.call(.daemonShutdown, ShutdownParams(handoff: false), WireEmpty.self)
        #expect(try await exits.firstReason() == "daemon.shutdown request")
        await router.recoverAtStartup()

        #expect(try Data(contentsOf: env.paths.budgetLeasesFile) == written)
    }
}
