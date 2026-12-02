import DirectaKit
import DirectaTestSupport
import Foundation
import Testing

@testable import DirectaDaemonCore

/** `daemon.info`'s `claimedProjects` is what `directa doctor`'s orphan-log-dir
    finding scans against instead of machine-wide server status, which drops a
    trusted project the instant its devservers.json cannot be parsed (mid-edit,
    or deleted): that project still claims its log directory, even though it
    has no servers to list right now. */
@Suite(.temporaryTree) struct ClaimedProjectsTests {
    private func configURL(project: String) -> URL {
        URL(fileURLWithPath: project).appending(path: "devservers.json")
    }

    @Test func aTrustedProjectWithAnInvalidConfigButALiveSupervisorIsStillClaimed() async throws {
        let env = try makeRouterEnv(named: "claimed-projects")
        try Data(
            #"{"servers":{"api":{"command":["/bin/sh","-c","sleep 60"]}},"version":1}"#.utf8
        ).write(to: configURL(project: env.project))
        let registry = Registry(paths: env.paths)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)

        _ = try await router.call(
            .serverStart, ServerTargetParams(name: "api", project: env.project),
            ServerResult.self)
        let canonicalProject = canonicalProjectPath(env.project)

        /** devservers.json is now unreadable (a mid-edit save, or a syntax
            error): the project is still trusted and its supervisor still
            resident, so it must still be a claimed project. */
        try Data("not json".utf8).write(to: configURL(project: env.project))

        let info = try await router.call(
            .daemonInfo, WireEmpty(), DaemonInfo.self)
        #expect(info.claimedProjects?.contains(canonicalProject) == true)

        /** Restore before stopping: `serverStop` re-resolves the spec through
            `mergedSpecs`, which would itself fail against the still-corrupt
            file. */
        try Data(
            #"{"servers":{"api":{"command":["/bin/sh","-c","sleep 60"]}},"version":1}"#.utf8
        ).write(to: configURL(project: env.project))
        _ = try await router.call(
            .serverStop, ServerTargetParams(name: "api", project: env.project),
            ServerResult.self)
    }

    @Test func anAdHocRegisteredProjectWithNoResidentSupervisorIsStillClaimed() async throws {
        let env = try makeRouterEnv(named: "claimed-projects")
        let registry = Registry(paths: env.paths)
        try await registry.register(
            project: env.project, spec: ServerSpec(command: ["/bin/sh", "-c", "sleep 60"], name: "web"))
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)

        let info = try await router.call(.daemonInfo, WireEmpty(), DaemonInfo.self)
        #expect(info.claimedProjects?.contains(canonicalProjectPath(env.project)) == true)
    }

    @Test func anUnrelatedProjectIsNotClaimed() async throws {
        let env = try makeRouterEnv(named: "claimed-projects")
        let registry = Registry(paths: env.paths)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)

        let info = try await router.call(.daemonInfo, WireEmpty(), DaemonInfo.self)
        #expect(info.claimedProjects?.contains("/nowhere") == false)
        #expect(info.claimedProjects == [])
    }

    @Test func readOnlyStatusDoesNotLeakSupervisorsOrClaimedProjects() async throws {
        let env = try makeRouterEnv(named: "status-no-leak")
        try Data(
            #"{"servers":{"api":{"command":["/bin/sh","-c","sleep 60"]}},"version":1}"#.utf8
        ).write(to: configURL(project: env.project))
        let registry = Registry(paths: env.paths)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)

        let list = try await router.call(
            .serverStatus, ProjectParams(project: env.project), ServerListResult.self)
        #expect(list.servers.count == 1)
        #expect(list.servers.first?.server == "api")
        #expect(list.servers.first?.phase == .stopped)
        #expect(await router.residentSupervisorIDs.isEmpty)

        let info = try await router.call(.daemonInfo, WireEmpty(), DaemonInfo.self)
        #expect(info.claimedProjects == [])
    }

    @Test func statusEvictsIdleSupervisorWhenServerIsRemovedFromConfig() async throws {
        let env = try makeRouterEnv(named: "status-evict-idle")
        try Data(
            #"{"servers":{"api":{"command":["/bin/sh","-c","sleep 60"]},"web":{"command":["/bin/sh","-c","sleep 60"]}},"version":1}"#.utf8
        ).write(to: configURL(project: env.project))
        let registry = Registry(paths: env.paths)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)

        _ = try await router.call(
            .serverStart, ServerTargetParams(name: "api", project: env.project), ServerResult.self)
        _ = try await router.call(
            .serverStop, ServerTargetParams(name: "api", project: env.project), ServerResult.self)
        let apiID = serverID(project: canonicalProjectPath(env.project), name: "api")
        #expect(await router.residentSupervisorIDs.contains(apiID))

        try Data(
            #"{"servers":{"web":{"command":["/bin/sh","-c","sleep 60"]}},"version":1}"#.utf8
        ).write(to: configURL(project: env.project))

        let list = try await router.call(
            .serverStatus, ProjectParams(project: env.project), ServerListResult.self)
        #expect(list.servers.map(\.server) == ["web"])
        #expect(!(await router.residentSupervisorIDs.contains(apiID)))
    }

    @Test func readOnlyWhyAndLogsQueryDoNotLeakSupervisorsOrClaimedProjects() async throws {
        let env = try makeRouterEnv(named: "why-logs-no-leak")
        try Data(
            #"{"servers":{"api":{"command":["/bin/sh","-c","sleep 60"]}},"version":1}"#.utf8
        ).write(to: configURL(project: env.project))
        let canonical = canonicalProjectPath(env.project)
        let logFile = env.paths.structuredLogFile(project: canonical, server: "api")
        let store = LogStore(currentURL: logFile)
        await store.append(stream: .out, text: "hello before")
        try await Task.sleep(for: .milliseconds(5))
        let mark = await store.appendMark(label: "test", text: "checkpoint")
        await store.append(stream: .out, text: "hello after")

        let registry = Registry(paths: env.paths)
        let router = Router(launcher: SubprocessLauncher(), paths: env.paths, registry: registry)

        let why = try await router.call(
            .serverWhy, ServerTargetParams(name: "api", project: env.project), WhyResult.self)
        #expect(why.findings.first?.server == "api")
        #expect(await router.residentSupervisorIDs.isEmpty)

        let logs = try await router.call(
            .logsQuery,
            LogsQueryParams(name: "api", project: env.project, sinceMark: mark.id, streams: [.out]),
            LogsQueryResult.self)
        #expect(logs.lines.map(\.text) == ["hello after"])
        #expect(await router.residentSupervisorIDs.isEmpty)

        let missingWhy = try await router.attempt(
            .serverWhy, ServerTargetParams(name: "ghost", project: env.project), WhyResult.self)
        if case .failure(let error) = missingWhy {
            #expect(error.code == .notFound)
        } else {
            Issue.record("expected notFound for missing server in server.why")
        }

        let missingLogs = try await router.attempt(
            .logsQuery, LogsQueryParams(name: "ghost", project: env.project), LogsQueryResult.self)
        if case .failure(let error) = missingLogs {
            #expect(error.code == .notFound)
        } else {
            Issue.record("expected notFound for missing server in logs.query")
        }

        let info = try await router.call(.daemonInfo, WireEmpty(), DaemonInfo.self)
        #expect(info.claimedProjects == [])
    }
}
