import ArgumentParser
import DirectaKit
import DirectaTestSupport
import Foundation
import Testing

@testable import directa

/** The background agent runs only the default layout, so the commands that
    manage it refuse while `DIRECTA_SOCKET`, `DIRECTA_DATA_DIR`, or
    `DIRECTA_LOGS_DIR` points the CLI at another one, and `uninstall --purge`
    never deletes the default folders on behalf of an overridden layout. */
@Suite(.temporaryTree) struct AgentLifecycleTests {
    @Test(arguments: ["DIRECTA_DATA_DIR", "DIRECTA_LOGS_DIR", "DIRECTA_SOCKET"])
    func anyLayoutOverrideRefusesTheLifecycleCommands(key: String) throws {
        let refusal = try #require(
            AgentLifecycle.overrideRefusal(command: "uninstall", environment: [key: "/tmp/elsewhere"]))
        #expect(refusal.code == .usage)
        #expect(refusal.hint == "run: env -u DIRECTA_DATA_DIR -u DIRECTA_LOGS_DIR -u DIRECTA_SOCKET directa uninstall")
        #expect(
            refusal.message
                == "uninstall manages the background agent, which runs only the default data, logs, and socket locations, but \(key) points this CLI at another layout; unset it to manage the agent (a daemon started by hand with --socket, --data-dir, or --logs-dir stops with directa daemon stop)"
        )
    }

    @Test func theDefaultLayoutIsNotRefused() {
        #expect(AgentLifecycle.overrideRefusal(command: "daemon install", environment: [:]) == nil)
        #expect(
            AgentLifecycle.overrideRefusal(
                command: "daemon install",
                environment: ["DIRECTA_DATA_DIR": "", "DIRECTA_LOGS_DIR": "", "DIRECTA_SOCKET": ""]) == nil)
    }

    @Test func twoOverridesAreBothNamed() throws {
        let refusal = try #require(
            AgentLifecycle.overrideRefusal(
                command: "daemon start",
                environment: ["DIRECTA_DATA_DIR": "/d", "DIRECTA_SOCKET": "/s.sock"]))
        #expect(refusal.message.contains("DIRECTA_DATA_DIR and DIRECTA_SOCKET point this CLI"))
        #expect(refusal.message.contains("unset them"))
    }

    /** Stand-ins for the default folders live in a temp tree; with an
        override set, the purge touches none of them. */
    @Test func purgeUnderAnOverrideTouchesNothing() throws {
        let fixture = try Fixture()
        let refusal = Uninstall.purgeData(
            environment: ["DIRECTA_DATA_DIR": fixture.root.appending(path: "throwaway").path],
            paths: fixture.paths, home: fixture.home)
        #expect(refusal?.code == .usage)
        for url in fixture.everything {
            #expect(FileManager.default.fileExists(atPath: url.path), "\(url.path)")
        }
    }

    @Test func purgeOfTheDefaultLayoutRemovesItsFoldersAndResidue() throws {
        let fixture = try Fixture()
        #expect(Uninstall.purgeData(environment: [:], paths: fixture.paths, home: fixture.home) == nil)
        for url in fixture.everything {
            #expect(!FileManager.default.fileExists(atPath: url.path), "\(url.path)")
        }
    }

    @Test func cliRunnerWrapsArbitraryErrorsAsInternalWireErrors() {
        struct SampleError: Error, CustomStringConvertible {
            var description: String { "disk full" }
        }
        let wire = WireError(code: .daemonUnreachable, hint: "h", message: "down")
        #expect(CLIRunner.wireError(from: wire) == wire)
        let wrapped = CLIRunner.wireError(from: SampleError())
        #expect(wrapped.code == .internalError)
        #expect(wrapped.message == "disk full")
    }

    @Test func uninstallUpgradeFlagRequiresAgentOnlyAndHandsOffBeforeUnregistering() async throws {
        let parsed = try Uninstall.parse(["--agent-only", "--upgrade", "--json"])
        #expect(parsed.agentOnly)
        #expect(parsed.upgrade)
        #expect(Uninstall.usageError(agentOnly: true, upgrade: true) == nil)

        let invalid = try #require(Uninstall.usageError(agentOnly: false, upgrade: true))
        #expect(invalid.code == .usage)
        #expect(invalid.hint == "run: directa uninstall --agent-only --upgrade")

        var upgradeLog: [String] = []
        let upgradeActions = await Uninstall.uninstallAgent(
            agentOnly: true,
            upgrade: true,
            wasStopped: false,
            handOff: {
                upgradeLog.append("handoff")
                return .handedOff
            },
            uninstall: { loginItem, upgrade in
                upgradeLog.append("uninstall(loginItem:\(loginItem),upgrade:\(upgrade))")
            },
            markRebindNeeded: {
                upgradeLog.append("rebind")
            })
        #expect(upgradeLog == ["handoff", "uninstall(loginItem:false,upgrade:true)", "rebind"])
        #expect(
            upgradeActions == [
                "handed off running servers to the next daemon",
                "unregistered the background agent",
            ])

        var stoppedUpgradeLog: [String] = []
        _ = await Uninstall.uninstallAgent(
            agentOnly: true,
            upgrade: true,
            wasStopped: true,
            handOff: {
                stoppedUpgradeLog.append("handoff")
                return .nothingRunning
            },
            uninstall: { loginItem, upgrade in
                stoppedUpgradeLog.append("uninstall(loginItem:\(loginItem),upgrade:\(upgrade))")
            },
            markRebindNeeded: {
                stoppedUpgradeLog.append("rebind")
            })
        #expect(stoppedUpgradeLog == ["handoff", "uninstall(loginItem:false,upgrade:true)"])

        var plainLog: [String] = []
        let plainActions = await Uninstall.uninstallAgent(
            agentOnly: true,
            upgrade: false,
            wasStopped: false,
            handOff: {
                plainLog.append("handoff")
                return .handedOff
            },
            uninstall: { loginItem, upgrade in
                plainLog.append("uninstall(loginItem:\(loginItem),upgrade:\(upgrade))")
            },
            markRebindNeeded: {
                plainLog.append("rebind")
            })
        #expect(plainLog == ["uninstall(loginItem:false,upgrade:false)"])
        #expect(plainActions == ["unregistered the background agent"])

        var fullLog: [String] = []
        let fullActions = await Uninstall.uninstallAgent(
            agentOnly: false,
            upgrade: false,
            wasStopped: false,
            handOff: {
                fullLog.append("handoff")
                return .handedOff
            },
            uninstall: { loginItem, upgrade in
                fullLog.append("uninstall(loginItem:\(loginItem),upgrade:\(upgrade))")
            },
            markRebindNeeded: {
                fullLog.append("rebind")
            })
        #expect(fullLog == ["uninstall(loginItem:true,upgrade:false)"])
        #expect(fullActions == ["unregistered the background agent", "unregistered Start at Login"])
    }

    @Test func deliberateStopErrorStandsDownWhenRebindMarkerIsPresent() throws {
        let dir = try TemporaryTree.path(named: "cli-stop-rebind")
        let paths = DirectaPaths(dataDir: dir, logsDir: dir.appending(path: "logs"))
        try FileManager.default.createDirectory(at: paths.dataDir, withIntermediateDirectories: true)

        #expect(CLIRunner.deliberateStopError(paths: paths) == nil)

        try AtomicFile.write(Data(), to: paths.stoppedIntentFile)
        let stoppedError = try #require(CLIRunner.deliberateStopError(paths: paths))
        #expect(stoppedError.code == .daemonUnreachable)
        #expect(stoppedError.message == CLINotice.daemonDeliberatelyStopped)
        #expect(stoppedError.hint == "run: directa daemon start")

        try LaunchdAdmin.markAgentRebindNeeded(paths: paths)
        #expect(CLIRunner.deliberateStopError(paths: paths) == nil)
    }

    private struct Fixture {
        let home: URL
        let paths: DirectaPaths
        let root: URL

        var everything: [URL] {
            [paths.dataDir, paths.logsDir] + DirectaPaths.userLibraryResidue(home: home)
        }

        init() throws {
            root = try TemporaryTree.directory(named: "lifecycle")
            home = root.appending(path: "home")
            paths = DirectaPaths(dataDir: root.appending(path: "data"), logsDir: root.appending(path: "logs"))
            for url in [paths.dataDir, paths.logsDir] + DirectaPaths.userLibraryResidue(home: home) {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
        }
    }
}
