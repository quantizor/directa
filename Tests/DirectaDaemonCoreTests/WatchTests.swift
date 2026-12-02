import DirectaKit
import DirectaTestSupport
import Foundation
import Testing

@testable import DirectaDaemonCore

/** A dev server reused across sessions keeps running its old config, so a
    correct config fix looks like it did nothing and a harness keeps asserting
    against stale behavior. A server can now name the files it reads at boot.

    Every case drives `sweepWatches(now:)` with an explicit clock rather than
    sleeping out the settle and quiet windows. */
@Suite(.serialized, .temporaryTree) struct WatchTests {
    /** `offset` picks the port inside this run's block. */
    private func env(offset: Int, watch: String?, locks: Bool = false) throws -> RouterEnv {
        let env = try makeRouterEnv(named: "watch")
        try Data("v1\n".utf8).write(
            to: URL(fileURLWithPath: env.project).appending(path: "app.config.json"))
        try writeConfig(env, offset: offset, watch: watch, locks: locks)
        return env
    }

    private func writeConfig(_ env: RouterEnv, offset: Int, watch: String?, locks: Bool = false)
        throws
    {
        let project = URL(fileURLWithPath: env.project)
        let port = TestPorts.port(offset)
        let fixture = try #require(fixtureServerExecutable())
        let watchKey = watch.map { "\"watch\": [\"\($0)\"]," } ?? ""
        let locksKey = locks ? "\"locks\": [\"data\"]," : ""
        let body = """
            {
              "servers": {
                "web": {
                  "command": ["\(fixture)", "--listen-tcp", "\(port)"],
                  "healthcheck": { "type": "tcp", "port": \(port) },
                  \(locksKey)
                  \(watchKey)
                  "port": \(port)
                }
              },
              "version": 1
            }
            """
        try Data(body.utf8).write(to: project.appending(path: "devservers.json"))
    }

    private func start(_ router: Router, _ project: String) async throws -> ServerStatus {
        try await router.call(
            .serverEnsure,
            EnsureParams(name: "web", project: project, timeoutSeconds: 10), EnsureResult.self
        ).server
    }

    private func stop(_ router: Router, _ project: String) async {
        _ = try? await router.call(
            .serverStop, ServerTargetParams(name: "web", project: project),
            ServerResult.self)
    }

    /** Sweeps from an armed baseline through the quiet window, which is what a
        real daemon does at its own cadence. */
    private func settle(_ router: Router, from: Date) async -> [String] {
        var restarted: [String] = []
        for offset in [3.0, 4.0, 6.0] {
            restarted += await router.sweepWatches(now: from.addingTimeInterval(offset))
        }
        return restarted
    }

    /** The idle daemon sweeps every 500 ms, so a supervisor with nothing to
        watch must cost the sweep nothing, and the answer must follow the
        committed config as it changes. */
    @Test func aSweepEvaluatesOnlyServersThatDeclareAWatch() async throws {
        let env = try env(offset: 428, watch: nil)
        let registry = Registry(paths: env.paths)
        try await registry.setTrusted(project: env.project)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let params = ProjectParams(project: env.project)
        let now = Date()

        /** Start and stop the server so a resident supervisor exists, with no
            watch yet. */
        _ = try await start(router, env.project)
        _ = try await router.call(
            .serverStop, ServerTargetParams(name: "web", project: env.project),
            ServerResult.self)
        _ = await router.sweepWatches(now: now)
        #expect(await router.watchEvaluationCount == 0)

        try writeConfig(env, offset: 428, watch: "app.config.json")
        _ = try await router.call(.serverStatus, params, ServerListResult.self)
        _ = await router.sweepWatches(now: now)
        #expect(await router.watchEvaluationCount == 1)

        try writeConfig(env, offset: 428, watch: nil)
        _ = try await router.call(.serverStatus, params, ServerListResult.self)
        _ = await router.sweepWatches(now: now)
        #expect(await router.watchEvaluationCount == 1)
    }

    @Test func aWatchedFileChangeRestartsTheServer() async throws {
        let env = try env(offset: 420, watch: "app.config.json")
        let registry = Registry(paths: env.paths)
        try await registry.setTrusted(project: env.project)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let first = try await start(router, env.project)
        let now = Date()
        /** Arms the baseline once the run is past the settle window. */
        _ = await router.sweepWatches(now: now.addingTimeInterval(3))

        try Data("v2\n".utf8)
            .write(to: URL(fileURLWithPath: env.project).appending(path: "app.config.json"))
        let restarted = await settle(router, from: now)
        #expect(restarted.count == 1)

        let after = try await router.call(
            .serverStatus, ProjectParams(project: env.project), ServerListResult.self)
        let server = try #require(after.servers.first)
        #expect(server.phase == .running)
        #expect(server.pid != first.pid)
        await stop(router, env.project)
    }

    /** The reason a watch restart tore the server down must survive in the
        server's own log (OSLog does not persist) and on the `stopped` event,
        naming the file that changed, not just "code=0". */
    @Test func aWatchRestartLogsAndEventsTheChangedPathAsTheReason() async throws {
        let env = try env(offset: 427, watch: "app.config.json")
        let registry = Registry(paths: env.paths)
        try await registry.setTrusted(project: env.project)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        _ = try await start(router, env.project)
        let now = Date()
        _ = await router.sweepWatches(now: now.addingTimeInterval(3))
        try Data("v2\n".utf8)
            .write(to: URL(fileURLWithPath: env.project).appending(path: "app.config.json"))
        #expect(await settle(router, from: now).count == 1)

        let logs = try await router.call(
            .logsQuery,
            LogsQueryParams(name: "web", project: env.project, streams: [.sys]),
            LogsQueryResult.self)
        #expect(logs.lines.contains { $0.text == "stopping: watch change in app.config.json" })

        let events = try await router.call(
            .eventsQuery, EventsQueryParams(project: env.project), EventsQueryResult.self)
        let stopped = try #require(events.events.last { $0.kind == .stopped })
        #expect(stopped.detail == "watch change in app.config.json")
        await stop(router, env.project)
    }

    /** A watch restart whose new run is refused because a listener outlived the
        stop leaves the server down with nobody asking for that. The `stopped`
        event it records names the held port, so status, events, and the hooks
        say why. */
    @Test func aWatchRestartRefusedForAHeldPortRecordsAStoppedEventNamingThePort() async throws {
        let env = try env(offset: 446, watch: "app.config.json")
        let port = TestPorts.port(446)
        let lingering = LingeringListener(reports: .outsider)
        let registry = Registry(paths: env.paths)
        try await registry.setTrusted(project: env.project)
        let router = Router(
            launcher: SubprocessLauncher(), paths: env.paths, portProbe: lingering.probe,
            registry: registry,
            stopTiming: StopTiming(graceSeconds: 2, overtimeSeconds: 2, portClearSeconds: 0.3))
        let first = try await start(router, env.project)
        lingering.watch(pid: pid_t(try #require(first.pid)))
        let now = Date()
        _ = await router.sweepWatches(now: now.addingTimeInterval(3))
        try Data("v2\n".utf8)
            .write(to: URL(fileURLWithPath: env.project).appending(path: "app.config.json"))

        #expect(await settle(router, from: now).isEmpty)

        let events = try await router.call(
            .eventsQuery, EventsQueryParams(project: env.project), EventsQueryResult.self)
        let stopped = events.events.filter { $0.kind == .stopped }.map(\.detail)
        #expect(
            stopped == [
                "watch change in app.config.json",
                "restart refused: port \(port) is still held by pid \(lingering.reportedPid) (stand-in listener) after stopping 'web'; the new run was not started",
            ])
        let after = try #require(
            try await router.call(
                .serverStatus, ProjectParams(name: "web", project: env.project), ServerListResult.self
            ).servers.first)
        #expect(after.phase == .stopped)
    }

    /** The baseline is taken after the settle window, so a write that lands
        while the server is still booting (very often the server generating its
        own config) is folded into the baseline instead of bouncing it. */
    @Test func aWriteInsideTheSettleWindowDoesNotRestart() async throws {
        let env = try env(offset: 426, watch: "app.config.json")
        let registry = Registry(paths: env.paths)
        try await registry.setTrusted(project: env.project)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let first = try await start(router, env.project)
        let now = Date()
        /** Written before any sweep gets past the settle window. */
        try Data("v2\n".utf8)
            .write(to: URL(fileURLWithPath: env.project).appending(path: "app.config.json"))
        #expect(await settle(router, from: now).isEmpty)
        let after = try await router.call(
            .serverStatus, ProjectParams(project: env.project), ServerListResult.self)
        #expect(try #require(after.servers.first).pid == first.pid)
        await stop(router, env.project)
    }

    /** The declare-nothing contract: a server whose framework reloads its own
        config must behave exactly as it did before this feature existed. */
    @Test func aServerWithNoWatchIsNeverRestarted() async throws {
        let env = try env(offset: 421, watch: nil)
        let registry = Registry(paths: env.paths)
        try await registry.setTrusted(project: env.project)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let first = try await start(router, env.project)
        let now = Date()
        _ = await router.sweepWatches(now: now.addingTimeInterval(3))
        try Data("v2\n".utf8)
            .write(to: URL(fileURLWithPath: env.project).appending(path: "app.config.json"))
        #expect(await settle(router, from: now).isEmpty)

        let after = try await router.call(
            .serverStatus, ProjectParams(project: env.project), ServerListResult.self)
        #expect(try #require(after.servers.first).pid == first.pid)
        await stop(router, env.project)
    }

    /** A stopped server has no armed watch, so an edit does not resurrect one
        somebody deliberately took down. */
    @Test func aStoppedServerIsNotResurrectedByAnEdit() async throws {
        let env = try env(offset: 422, watch: "app.config.json")
        let registry = Registry(paths: env.paths)
        try await registry.setTrusted(project: env.project)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        _ = try await start(router, env.project)
        let now = Date()
        _ = await router.sweepWatches(now: now.addingTimeInterval(3))
        await stop(router, env.project)

        try Data("v2\n".utf8)
            .write(to: URL(fileURLWithPath: env.project).appending(path: "app.config.json"))
        #expect(await settle(router, from: now).isEmpty)
        let after = try await router.call(
            .serverStatus, ProjectParams(project: env.project), ServerListResult.self)
        #expect(try #require(after.servers.first).phase == .stopped)
    }

    /** A watch hit must not bounce a server a harness is holding a lock against,
        and the pending edit must survive to fire once the hold releases. */
    @Test func aWatchHitUnderALiveLockIsDeferredNotDropped() async throws {
        let env = try env(offset: 423, watch: "app.config.json", locks: true)
        let registry = Registry(paths: env.paths)
        try await registry.setTrusted(project: env.project)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        let first = try await start(router, env.project)
        let now = Date()
        _ = await router.sweepWatches(now: now.addingTimeInterval(3))
        _ = try await router.call(
            .lockAcquire,
            LockParams(
                holderPid: Int(getpid()), pause: false, project: env.project, resource: "data",
                resumeTimeoutSeconds: 10), LockResult.self)

        try Data("v2\n".utf8)
            .write(to: URL(fileURLWithPath: env.project).appending(path: "app.config.json"))
        #expect(await settle(router, from: now).isEmpty)
        let held = try await router.call(
            .serverStatus, ProjectParams(project: env.project), ServerListResult.self)
        #expect(try #require(held.servers.first).pid == first.pid)

        _ = try await router.call(
            .lockRelease,
            LockParams(
                holderPid: Int(getpid()), project: env.project, resource: "data",
                resumeTimeoutSeconds: 10), LockResult.self)
        /** Continue the same synthetic timeline: a fresh wall clock would be
            earlier than the timestamps already injected, so the quiet window
            would never elapse. The edit is still pending, so it fires now that
            the hold is gone. */
        #expect(await settle(router, from: now.addingTimeInterval(10)).count == 1)
        let resumed = try await router.call(
            .serverStatus, ProjectParams(project: env.project), ServerListResult.self)
        #expect(try #require(resumed.servers.first).pid != first.pid)
        await stop(router, env.project)
    }

    @Test func theKillSwitchStopsTheSweepEntirely() async throws {
        let env = try env(offset: 424, watch: "app.config.json")
        let registry = Registry(paths: env.paths)
        try await registry.setTrusted(project: env.project)
        let router = Router(
            launcher: SubprocessLauncher(), paths: env.paths, registry: registry,
            watchEnabled: false)
        let first = try await start(router, env.project)
        let now = Date()
        try Data("v2\n".utf8)
            .write(to: URL(fileURLWithPath: env.project).appending(path: "app.config.json"))
        #expect(await settle(router, from: now).isEmpty)
        let after = try await router.call(
            .serverStatus, ProjectParams(project: env.project), ServerListResult.self)
        #expect(try #require(after.servers.first).pid == first.pid)
        await stop(router, env.project)
    }

    /** A watch hit is not a spec change, so it must not also raise specStale:
        the two answer different questions and conflating them would make a
        vite.config edit look like a devservers.json edit. */
    @Test func aWatchRestartDoesNotSetSpecStale() async throws {
        let env = try env(offset: 425, watch: "app.config.json")
        let registry = Registry(paths: env.paths)
        try await registry.setTrusted(project: env.project)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)
        _ = try await start(router, env.project)
        let now = Date()
        _ = await router.sweepWatches(now: now.addingTimeInterval(3))
        try Data("v2\n".utf8)
            .write(to: URL(fileURLWithPath: env.project).appending(path: "app.config.json"))
        #expect(await settle(router, from: now).count == 1)
        let after = try await router.call(
            .serverStatus, ProjectParams(project: env.project), ServerListResult.self)
        #expect(try #require(after.servers.first).specStale != true)
        await stop(router, env.project)
    }
}
