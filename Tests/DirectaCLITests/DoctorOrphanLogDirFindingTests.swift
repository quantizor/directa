import DirectaKit
import DirectaTestSupport
import Foundation
import Testing

@testable import directa

/** `Doctor.orphanLogDirFixFinding` turns one `logs.removeOrphan` answer into
    the `orphan-log-dir` finding `doctor --fix` reports: a removal is `fixed`,
    and a refusal or a failed delete is an `error` naming the directory, never
    reported as success. */
@Suite struct DoctorOrphanLogDirFindingTests {
    private let path = URL(fileURLWithPath: "/logs/myproj-abcd1234")

    @Test func aRemovedDirectoryIsFixed() {
        let finding = Doctor.orphanLogDirFixFinding(LogsRemoveOrphanResult(path: path, removal: .removed))
        #expect(
            finding
                == Doctor.Finding(
                    detail: "removed /logs/myproj-abcd1234, which matched no registered project",
                    kind: .orphanLogDir, severity: .fixed))
    }

    @Test func aRefusedDirectoryWithNothingLeftToDoNamesOnlyTheReason() {
        let finding = Doctor.orphanLogDirFixFinding(
            LogsRemoveOrphanResult(path: path, removal: .refused(.claimed)))
        #expect(
            finding
                == Doctor.Finding(
                    detail: "left /logs/myproj-abcd1234 in place: a registered project claims it",
                    kind: .orphanLogDir, severity: .error))
    }

    @Test func aRefusedLinkNamesTheReasonAndTheNextStep() {
        let finding = Doctor.orphanLogDirFixFinding(
            LogsRemoveOrphanResult(path: path, removal: .refused(.link)))
        #expect(
            finding.detail
                == "left /logs/myproj-abcd1234 in place: it is a link to another location, not a log directory directa created; remove the link yourself if nothing needs it"
        )
        #expect(finding.severity == .error)
    }

    @Test func aFailedDeleteKeepsTheSystemMessage() {
        let finding = Doctor.orphanLogDirFixFinding(
            LogsRemoveOrphanResult(path: path, removal: .failed("permission denied")))
        #expect(
            finding
                == Doctor.Finding(
                    detail: "could not remove /logs/myproj-abcd1234: permission denied",
                    kind: .orphanLogDir, severity: .error))
    }
}

/** `Doctor.orphanLogDirFindings` over a real temp logs root with a scripted
    daemon. `--fix` asks the daemon to remove each unclaimed directory by name
    and never deletes anything itself. */
@Suite(.temporaryTree) struct DoctorOrphanLogDirPassTests {
    private struct Dropped: Error, LocalizedError {
        var errorDescription: String? { "daemon went away" }
    }

    /** Collects the names `removeOrphan` was asked for. */
    private actor Requests {
        var names: [String] = []
        func record(_ name: String) { names.append(name) }
    }

    @Test func fixAsksTheDaemonForEachUnclaimedDirectoryByNameAndReportsItsAnswer() async throws {
        let fixture = try Fixture()
        let claimedProject = fixture.root.appending(path: "live").path
        let claimedDir = fixture.logsDir.appending(path: DirectaPaths.projectLogDirName(project: claimedProject))
        let first = fixture.logsDir.appending(path: "gone-aaaaaaaa")
        let second = fixture.logsDir.appending(path: "gone-bbbbbbbb")
        for directory in [claimedDir, first, second] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let requests = Requests()

        let findings = await Doctor.orphanLogDirFindings(
            fix: true, info: fixture.info(claiming: [claimedProject])
        ) { name in
            await requests.record(name)
            return LogsRemoveOrphanResult(
                path: fixture.logsDir.appending(path: name),
                removal: name == "gone-aaaaaaaa" ? .removed : .refused(.claimed))
        }

        #expect(await requests.names == ["gone-aaaaaaaa", "gone-bbbbbbbb"])
        #expect(findings.map(\.detail) == [
            "removed \(first.path), which matched no registered project",
            "left \(second.path) in place: a registered project claims it",
        ])
        #expect(findings.map(\.severity) == [.fixed, .error])
        /** The scripted daemon deleted nothing, so every directory is still
            there: the client never removes one on its own. */
        for directory in [claimedDir, first, second] {
            #expect(FileManager.default.fileExists(atPath: directory.path))
        }
    }

    @Test func aDaemonThatPredatesTheMethodGetsTheReportAndOneRestartFinding() async throws {
        let fixture = try Fixture()
        let orphans = ["gone-aaaaaaaa", "gone-bbbbbbbb"].map { fixture.logsDir.appending(path: $0) }
        for orphan in orphans {
            try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        }
        let requests = Requests()

        let findings = await Doctor.orphanLogDirFindings(
            fix: true, info: fixture.info(claiming: [])
        ) { name in
            await requests.record(name)
            throw WireError(
                code: .usage, message: WireError.unknownMethodMessage(WireMethod.logsRemoveOrphan.rawValue))
        }

        #expect(await requests.names == ["gone-aaaaaaaa"])
        #expect(findings.map(\.detail) == [
            "\(orphans[0].path) (Zero KB) matches no registered project (run: directa doctor --fix)",
            "\(orphans[1].path) (Zero KB) matches no registered project (run: directa doctor --fix)",
            "removed no leftover log directories: the running daemon is too old to remove them safely; run: directa daemon restart, then directa doctor --fix",
        ])
        #expect(findings.map(\.severity) == [.warning, .warning, .error])
        for orphan in orphans {
            #expect(FileManager.default.fileExists(atPath: orphan.path))
        }
    }

    /** Any other failure is that directory's own error, and the pass goes on. */
    @Test func anotherFailureIsReportedPerDirectoryAndThePassContinues() async throws {
        let fixture = try Fixture()
        let first = fixture.logsDir.appending(path: "gone-aaaaaaaa")
        let second = fixture.logsDir.appending(path: "gone-bbbbbbbb")
        for directory in [first, second] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let findings = await Doctor.orphanLogDirFindings(
            fix: true, info: fixture.info(claiming: [])
        ) { name in
            if name == "gone-aaaaaaaa" {
                throw WireError(code: .daemonUnreachable, message: "daemon closed the connection")
            }
            if name == "gone-bbbbbbbb" { throw Dropped() }
            Issue.record("unexpected name \(name)")
            throw Dropped()
        }

        #expect(findings.map(\.detail) == [
            "could not remove \(first.path): daemon closed the connection",
            "could not remove \(second.path): daemon went away",
        ])
        #expect(findings.map(\.severity) == [.error, .error])
    }

    /** Report-only never deletes, so it never asks the daemon to. */
    @Test func reportOnlyWarnsAndNeverAsksForARemoval() async throws {
        let fixture = try Fixture()
        let orphan = fixture.logsDir.appending(path: "gone-project-abcd1234")
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)

        let findings = await Doctor.orphanLogDirFindings(
            fix: false, info: fixture.info(claiming: [])
        ) { name in
            Issue.record("report-only must not ask for a removal")
            return LogsRemoveOrphanResult(path: fixture.logsDir.appending(path: name), removal: .removed)
        }

        #expect(findings.map(\.detail) == [
            "\(orphan.path) (Zero KB) matches no registered project (run: directa doctor --fix)"
        ])
        #expect(findings.map(\.severity) == [.warning])
        #expect(FileManager.default.fileExists(atPath: orphan.path))
    }

    @Test func fixWithNothingUnclaimedAsksForNothing() async throws {
        let fixture = try Fixture()
        let findings = await Doctor.orphanLogDirFindings(
            fix: true, info: fixture.info(claiming: [])
        ) { name in
            Issue.record("nothing to remove, yet asked for \(name)")
            return LogsRemoveOrphanResult(path: fixture.logsDir.appending(path: name), removal: .removed)
        }
        #expect(findings.isEmpty)
    }

    /** A daemon pointed at a non-default data dir or socket while still writing
        into the default logs directory does not hold the real agent's claim
        set, so `doctor --fix` refuses orphan removal outright without calling
        `logs.removeOrphan`. */
    @Test func fixRefusesOrphanRemovalWhenDefaultLogsPairWithNonDefaultDataOrSocket() async throws {
        let fixture = try Fixture()
        let defaultPaths = DirectaPaths(
            dataDir: fixture.root.appending(path: "default-data"),
            logsDir: fixture.logsDir)
        let orphan = fixture.logsDir.appending(path: "live-other-1234abcd")
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)

        let customDataInfo = DaemonInfo(
            claimedProjects: [], dataDir: fixture.root.appending(path: "custom-data").path,
            daemonVersion: "0.0.0", logsDir: fixture.logsDir.path, pid: 1, proto: 1,
            socketPath: defaultPaths.socketPath)
        #expect(Doctor.sharesDefaultLogsWithNonDefaultDaemon(info: customDataInfo, defaultPaths: defaultPaths))

        let findings = await Doctor.orphanLogDirFindings(
            fix: true, info: customDataInfo, defaultPaths: defaultPaths
        ) { name in
            Issue.record("must not request logs.removeOrphan for \(name) on shared default logs dir")
            return LogsRemoveOrphanResult(path: fixture.logsDir.appending(path: name), removal: .removed)
        }
        #expect(findings.count == 1)
        #expect(findings[0].kind == .orphanLogDir)
        #expect(findings[0].severity == .error)
        #expect(findings[0].detail.contains("refused to remove leftover log directories"))
        #expect(FileManager.default.fileExists(atPath: orphan.path))

        let customSocketInfo = DaemonInfo(
            claimedProjects: [], dataDir: defaultPaths.dataDir.path,
            daemonVersion: "0.0.0", logsDir: fixture.logsDir.path, pid: 1, proto: 1,
            socketPath: fixture.root.appending(path: "custom.sock").path)
        #expect(Doctor.sharesDefaultLogsWithNonDefaultDaemon(info: customSocketInfo, defaultPaths: defaultPaths))

        let matchingDefaultInfo = DaemonInfo(
            claimedProjects: [], dataDir: defaultPaths.dataDir.path,
            daemonVersion: "0.0.0", logsDir: defaultPaths.logsDir.path, pid: 1, proto: 1,
            socketPath: defaultPaths.socketPath)
        #expect(!Doctor.sharesDefaultLogsWithNonDefaultDaemon(info: matchingDefaultInfo, defaultPaths: defaultPaths))
    }

    @Test func answeringDaemonIsLaunchAgentDistinguishesAgentFromCustomAndForegroundDaemons() throws {
        let fixture = try Fixture()
        let defaultPaths = DirectaPaths(
            dataDir: fixture.root.appending(path: "data"),
            logsDir: fixture.logsDir)
        let defaultInfo = DaemonInfo(
            dataDir: defaultPaths.dataDir.path, daemonVersion: "1.0.0", logsDir: defaultPaths.logsDir.path,
            pid: 500, proto: 1, socketPath: defaultPaths.socketPath)
        let customDataInfo = DaemonInfo(
            dataDir: fixture.root.appending(path: "other-data").path, daemonVersion: "1.0.0",
            logsDir: fixture.logsDir.path, pid: 500, proto: 1, socketPath: defaultPaths.socketPath)

        /** Matching default layout and matching launchd pid: this is the LaunchAgent. */
        #expect(
            Doctor.answeringDaemonIsLaunchAgent(
                agentPid: 500, defaultPaths: defaultPaths, environment: [:], info: defaultInfo))
        /** Unreachable daemon on the default layout still inspects launchd to explain why. */
        #expect(
            Doctor.answeringDaemonIsLaunchAgent(
                agentPid: nil, defaultPaths: defaultPaths, environment: [:], info: nil))
        /** Any layout environment override targets a non-agent daemon. */
        #expect(
            !Doctor.answeringDaemonIsLaunchAgent(
                agentPid: 500, defaultPaths: defaultPaths,
                environment: ["DIRECTA_SOCKET": "/tmp/custom.sock"], info: defaultInfo))
        #expect(
            !Doctor.answeringDaemonIsLaunchAgent(
                agentPid: nil, defaultPaths: defaultPaths,
                environment: ["DIRECTA_DATA_DIR": "/tmp/custom"], info: nil))
        /** Non-default data dir in daemon.info is not the LaunchAgent. */
        #expect(
            !Doctor.answeringDaemonIsLaunchAgent(
                agentPid: 500, defaultPaths: defaultPaths, environment: [:], info: customDataInfo))
        /** Foreground daemon answering on default layout when no agent pid matches. */
        #expect(
            !Doctor.answeringDaemonIsLaunchAgent(
                agentPid: nil, defaultPaths: defaultPaths, environment: [:], info: defaultInfo))
        #expect(
            !Doctor.answeringDaemonIsLaunchAgent(
                agentPid: 999, defaultPaths: defaultPaths, environment: [:], info: defaultInfo))
    }

    @Test func doctorPerConcernBuildersEmitExpectedFindings() {
        let info = DaemonInfo(
            dataDir: "/d", daemonVersion: "3.1.1", logsDir: "/l", pid: 42, proto: 1,
            searchPath: "/old/bin", socketPath: "/d/daemon.sock")
        let daemonFindings = Doctor.daemonAndPathFindings(
            info: info, livePath: "/new/bin", storedPath: "/stale/bin")
        #expect(daemonFindings.map(\.kind) == [.daemon, .pathStaleness, .pathStaleness])
        #expect(daemonFindings.map(\.severity) == [.ok, .warning, .warning])

        let downFindings = Doctor.daemonAndPathFindings(info: nil, livePath: "/bin", storedPath: nil)
        #expect(downFindings.map(\.kind) == [.daemon])
        #expect(downFindings.map(\.severity) == [.error])

        let launchd = Doctor.launchdFindings(
            printed: (status: 0, output: "state = running\nruns = 3\nlast exit reason = OS_REASON_JETSAM\n"),
            restartBurstCount: 2)
        #expect(launchd.map(\.kind) == [.launchd, .jetsam])
        #expect(launchd[1].detail.contains("2 daemon restarts in the last 24h"))

        let leftover = Doctor.leftoverJobFindings(
            jobs: [
                LaunchdJobs.ChildJob(label: "dev.quantizor.directa.child.a", pid: 100),
                LaunchdJobs.ChildJob(label: "dev.quantizor.directa.child.b", pid: 200),
            ],
            servers: [ServerStatus(logPath: "", phase: .running, pid: 100, project: "/p", server: "web")])
        #expect(leftover.map(\.kind) == [.leftoverJob])
        #expect(leftover[0].detail.contains("1 leftover directa child job"))
        #expect(leftover[0].detail.contains("dev.quantizor.directa.child.b"))
    }

    private struct Fixture {
        let logsDir: URL
        let root: URL

        init() throws {
            root = try TemporaryTree.directory(named: "doctor-orphanlogs")
            logsDir = root.appending(path: "logs")
            try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        }

        func info(claiming projects: [String]?) -> DaemonInfo {
            DaemonInfo(
                claimedProjects: projects, dataDir: root.appending(path: "data").path,
                daemonVersion: "0.0.0", logsDir: logsDir.path, pid: 1, proto: 1,
                socketPath: root.appending(path: "daemon.sock").path)
        }
    }
}
