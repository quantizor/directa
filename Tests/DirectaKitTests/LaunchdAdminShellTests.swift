import DirectaTestSupport
import Foundation
import Testing
import os

@testable import DirectaKit

/** The synchronous forms under test block their thread on the child, so each
    runs through `offPool`, never on the test's own pool thread. */
@Suite struct LaunchdAdminShellTests {
    @Test func capturesStatusAndOutput() async {
        let result = await offPool { LaunchdAdmin.shell("/bin/echo", ["hello"]) }
        #expect(result.status == 0)
        #expect(result.output == "hello\n")
    }

    @Test func nonZeroExitIsReported() async {
        let result = await offPool { LaunchdAdmin.shell("/usr/bin/false", []) }
        #expect(result.status != 0)
    }

    /** A child that writes more than one pipe buffer (macOS defaults to 64 KB)
        before exiting must not deadlock the caller: waiting for the child to
        exit before reading the pipe blocks the child on a full buffer it can
        never drain, and blocks this process on an exit that can now never
        happen. `shell` reads the pipe to its end before waiting, so the
        child's writes always have somewhere to go. */
    @Test func aChildWritingPastOnePipeBufferStillReturnsInFull() async {
        let target = 200_000
        let result = await offPool { LaunchdAdmin.shell("/bin/sh", ["-c", "yes | head -c \(target)"]) }
        #expect(result.status == 0)
        #expect(result.output.utf8.count == target)
    }

    /** The timed path polls the pipe on the calling thread up to its
        deadline; it returns the same full output. */
    @Test func aTimedChildWritingPastOnePipeBufferStillReturnsInFull() async {
        let target = 200_000
        let result = await offPool {
            LaunchdAdmin.shell("/bin/sh", ["-c", "yes | head -c \(target)"], timeoutSeconds: 10)
        }
        #expect(result.status == 0)
        #expect(result.output.utf8.count == target)
    }

    @Test func aCommandThatCannotStartReportsMinusOneOnEitherPath() async {
        let missing = "/nonexistent/directa-shell-\(UUID().uuidString)"
        #expect(await offPool { LaunchdAdmin.shell(missing, []) }.status == -1)
        #expect(await offPool { LaunchdAdmin.shell(missing, [], timeoutSeconds: 1) }.status == -1)
    }

    @Test func theOutcomeOfAFinishedChildCarriesItsStatusAndOutput() async {
        let timed = await offPool {
            LaunchdAdmin.shellOutcome("/bin/sh", ["-c", "echo hello; exit 3"], timeoutSeconds: 10)
        }
        let untimed = await offPool { LaunchdAdmin.shellOutcome("/bin/echo", ["hi"]) }
        #expect(timed == .exited(status: 3, output: "hello\n"))
        #expect(untimed == .exited(status: 0, output: "hi\n"))
    }

    @Test func aChildThatCannotStartIsNotAnExit() async {
        let missing = "/nonexistent/directa-shell-\(UUID().uuidString)"
        for timeout in [nil, 1.0] {
            let outcome = await offPool { LaunchdAdmin.shellOutcome(missing, [], timeoutSeconds: timeout) }
            guard case .failedToRun = outcome else {
                Issue.record("a missing executable read as \(outcome)")
                continue
            }
        }
    }

    /** A timed-out child keeps what it wrote before the deadline, so a slow
        `log show` still yields the lines it found. */
    @Test func aTimedOutChildKeepsItsPartialOutput() async {
        let (outcome, elapsed) = await offPool {
            let started = ContinuousClock.now
            let outcome = LaunchdAdmin.shellOutcome("/bin/sh", ["-c", "echo early; sleep 5"], timeoutSeconds: 0.5)
            return (outcome, started.duration(to: .now))
        }
        #expect(outcome == .timedOut(partialOutput: "early\n"))
        #expect(elapsed < .seconds(3))
    }

    /** The `(status, output)` form says a timeout happened, with the deadline,
        instead of answering a bare -1 and an empty string, and appends what
        the child wrote first. */
    @Test func aTimedOutChildReportsTheDeadlineAndItsPartialOutput() async {
        let result = await offPool {
            LaunchdAdmin.shell("/bin/sh", ["-c", "echo early; sleep 5"], timeoutSeconds: 0.5)
        }
        #expect(result.status == -1)
        #expect(result.output == "timed out after 0.5 seconds; output so far: early\n")
    }

    @Test func aTimedOutChildWithNoOutputReportsOnlyTheDeadline() async {
        let result = await offPool { LaunchdAdmin.shell("/bin/sleep", ["5"], timeoutSeconds: 1) }
        #expect(result.status == -1)
        #expect(result.output == "timed out after 1 seconds")
    }

    /** The deadline a caller never named (launchctl's default) reads as a whole
        number of seconds. */
    @Test func aDefaultDeadlineReadsWithoutADecimal() {
        #expect(
            LaunchdAdmin.timedOutOutput(deadlineSeconds: HelperCommand.launchctlTimeoutSeconds, partialOutput: "")
                == "timed out after 10 seconds")
    }

    /** `capturedPath` reads a timed-out shell, or one that never started, as
        no answer, never as the partial output or the error reason, so the
        PATH floor applies. */
    @Test func aPathCaptureWithoutAnExitFallsBackToTheFloor() {
        #expect(
            LaunchdAdmin.capturedPath(from: .timedOut(partialOutput: "/partial/bin:")) == LaunchdAdmin.pathFloor)
        #expect(
            LaunchdAdmin.capturedPath(from: .failedToRun("The file “zsh” doesn’t exist."))
                == LaunchdAdmin.pathFloor)
        #expect(
            LaunchdAdmin.capturedPath(from: .exited(status: 0, output: "/usr/bin:/opt/bin\n")) == "/usr/bin:/opt/bin")
        #expect(LaunchdAdmin.capturedPath(from: .exited(status: 0, output: "\n")) == LaunchdAdmin.pathFloor)
    }

    /** Every caller of `isAgentLoaded` acts on "not loaded" by registering or
        replacing the agent, so a print killed at its deadline (launchd slow,
        the job still there) reads as loaded; only an answer of no job, or a
        launchctl that would not start, reads as not loaded. */
    @Test func aPrintThatNeverAnsweredReadsAsLoaded() {
        #expect(LaunchdAdmin.agentLoaded(from: .exited(status: 0, output: "state = running\n")))
        #expect(LaunchdAdmin.agentLoaded(from: .timedOut(partialOutput: "")))
        #expect(LaunchdAdmin.agentLoaded(from: .outputLimitExceeded(partialOutput: "state = running\n")))
        #expect(!LaunchdAdmin.agentLoaded(from: .exited(status: 113, output: "Could not find service")))
        #expect(!LaunchdAdmin.agentLoaded(from: .failedToRun("no such file")))
    }

    /** A child that exits while a process it started still holds the output
        open ends at the deadline rather than waiting on that process. The
        call is timed on the thread that makes it, so a busy pool delaying the
        test's resumption is not counted. */
    @Test func anOutputHeldOpenPastTheDeadlineEndsTheWait() async {
        let (outcome, elapsed) = await offPool {
            let started = ContinuousClock.now
            let outcome = LaunchdAdmin.shellOutcome(
                "/bin/sh", ["-c", "echo started; sleep 4 & exit 0"], timeoutSeconds: 0.5)
            return (outcome, started.duration(to: .now))
        }
        #expect(outcome == .timedOut(partialOutput: "started\n"))
        #expect(elapsed < .seconds(3))
    }

    /** A runaway writer is killed at the output cap, on the timed and the
        untimed path alike, and answers the first cap's worth of what it wrote
        long before its deadline. */
    @Test(arguments: [nil, 5.0])
    func aRunawayWriterIsKilledAtTheOutputCap(timeout: Double?) async {
        let (outcome, elapsed) = await offPool {
            let started = ContinuousClock.now
            let outcome = LaunchdAdmin.shellOutcome("/usr/bin/yes", [], timeoutSeconds: timeout)
            return (outcome, started.duration(to: .now))
        }
        guard case .outputLimitExceeded(let partialOutput) = outcome else {
            Issue.record("a child writing without end read as \(String("\(outcome)".prefix(60)))")
            return
        }
        #expect(partialOutput.utf8.count == HelperCommand.outputLimitBytes)
        #expect(elapsed < .seconds(3))
    }

    /** Exactly the cap is an answer; one byte more is a runaway. */
    @Test func theOutputCapAdmitsExactlyItsOwnSize() async {
        let cap = HelperCommand.outputLimitBytes
        let atCap = await offPool {
            LaunchdAdmin.shellOutcome("/bin/sh", ["-c", "yes | head -c \(cap)"], timeoutSeconds: 30)
        }
        let pastCap = await offPool {
            LaunchdAdmin.shellOutcome("/bin/sh", ["-c", "yes | head -c \(cap + 1)"], timeoutSeconds: 30)
        }
        guard case .exited(status: 0, let output) = atCap else {
            Issue.record("output exactly at the cap read as \(String("\(atCap)".prefix(60)))")
            return
        }
        #expect(output.utf8.count == cap)
        guard case .outputLimitExceeded(let partialOutput) = pastCap else {
            Issue.record("output one byte past the cap read as \(String("\(pastCap)".prefix(60)))")
            return
        }
        #expect(partialOutput.utf8.count == cap)
    }

    /** The `(status, output)` form names the cap and leaves the partial
        output out, so an error message built from it stays small. */
    @Test func aRunawayWriterReportsTheCapInTheStatusForm() async {
        let result = await offPool { LaunchdAdmin.shell("/usr/bin/yes", [], timeoutSeconds: 5) }
        #expect(result.status == -1)
        #expect(result.output == "output exceeded \(HelperCommand.outputLimitBytes) bytes")
    }

    /** `capturedPath` reads a runaway shell as no answer too. */
    @Test func aPathCaptureThatRanAwayFallsBackToTheFloor() {
        #expect(
            LaunchdAdmin.capturedPath(from: .outputLimitExceeded(partialOutput: "/partial/bin:"))
                == LaunchdAdmin.pathFloor)
    }

    /** The helpers the daemon runs on a fixed-width lane get a deadline when
        the caller names none, so a hung one cannot hold a lane thread forever;
        a launchctl verb that waits for a job to exit gets room for launchd's
        60-second `ExitTimeOut` ceiling. Everything else still waits. */
    @Test func helpersTheDaemonRunsGetADeadlineByDefault() {
        let launchctl = "/bin/launchctl"
        #expect(
            HelperCommand.defaultTimeoutSeconds(executable: launchctl, arguments: ["list"])
                == HelperCommand.launchctlTimeoutSeconds)
        #expect(
            HelperCommand.defaultTimeoutSeconds(executable: launchctl, arguments: ["print", "gui/501/x"])
                == HelperCommand.launchctlTimeoutSeconds)
        #expect(
            HelperCommand.defaultTimeoutSeconds(executable: launchctl, arguments: ["kickstart", "gui/501/x"])
                == HelperCommand.launchctlTimeoutSeconds)
        #expect(
            HelperCommand.defaultTimeoutSeconds(executable: launchctl, arguments: ["bootout", "gui/501/x"])
                == HelperCommand.launchctlJobExitTimeoutSeconds)
        #expect(
            HelperCommand.defaultTimeoutSeconds(executable: launchctl, arguments: ["kickstart", "-k", "gui/501/x"])
                == HelperCommand.launchctlJobExitTimeoutSeconds)
        #expect(HelperCommand.launchctlJobExitTimeoutSeconds > 60)
        #expect(
            HelperCommand.defaultTimeoutSeconds(executable: "/usr/sbin/lsof", arguments: ["-nP"])
                == HelperCommand.lsofTimeoutSeconds)
        #expect(
            HelperCommand.defaultTimeoutSeconds(executable: "/bin/ps", arguments: ["-p", "1"])
                == HelperCommand.psTimeoutSeconds)
        #expect(HelperCommand.defaultTimeoutSeconds(executable: "/usr/bin/git", arguments: ["fetch"]) == nil)
        #expect(HelperCommand.defaultTimeoutSeconds(executable: "/usr/bin/open", arguments: ["x"]) == nil)
    }

    /** Output parsed as a value (a `--version` string) excludes stderr, so a
        warning on stderr cannot corrupt it; the default keeps both. */
    @Test func stdoutAloneWhenStderrIsExcluded() async {
        let script = ["-c", "echo warning >&2; echo 1.2.3"]
        for timeout in [nil, 10.0] {
            let alone = await offPool {
                LaunchdAdmin.shell("/bin/sh", script, includeStderr: false, timeoutSeconds: timeout).output
            }
            let merged = await offPool { LaunchdAdmin.shell("/bin/sh", script, timeoutSeconds: timeout).output }
            #expect(alone == "1.2.3\n")
            #expect(merged == "warning\n1.2.3\n")
        }
    }

    @Test func theAsyncFormExcludesStderrToo() async {
        let script = ["-c", "echo warning >&2; echo 1.2.3"]
        #expect(await LaunchdAdmin.shell("/bin/sh", script, includeStderr: false).output == "1.2.3\n")
    }

    /** The form async code calls answers exactly like the synchronous one. */
    @Test func theAsyncFormReturnsStatusAndFullOutput() async {
        let target = 200_000
        let result = await LaunchdAdmin.shell("/bin/sh", ["-c", "yes | head -c \(target); exit 4"])
        #expect(result.status == 4)
        #expect(result.output.utf8.count == target)
    }
}

/** A re-ensure sent while the new daemon still restores is refused with
    `daemon-starting`, so a bounce waits the restore out first. */
@Suite struct LaunchdAdminRestoreWaitTests {
    /** Answers `daemon.info` from a script, repeating the last entry, and
        counts the reads. */
    private final class ScriptedInfo: Sendable {
        private let answers: [DaemonInfo?]
        private let reads = OSAllocatedUnfairLock(initialState: 0)

        init(_ answers: [DaemonInfo?]) {
            self.answers = answers
        }

        var readCount: Int { reads.withLock { $0 } }

        func read() -> DaemonInfo? {
            let index = reads.withLock { value -> Int in
                defer { value += 1 }
                return min(value, answers.count - 1)
            }
            return answers[index]
        }
    }

    private static func info(restoring: Bool?) -> DaemonInfo {
        DaemonInfo(
            dataDir: "/d", daemonVersion: "1", logsDir: "/l", pid: 1, proto: 1, restoring: restoring,
            socketPath: "/s")
    }

    private func wait(on script: ScriptedInfo, timeoutSeconds: Double = 30) async {
        await LaunchdAdmin.awaitRestoreFinished(
            timeoutSeconds: timeoutSeconds, interval: .milliseconds(1), readInfo: { script.read() })
    }

    @Test func waitsUntilTheDaemonStopsRestoring() async {
        let script = ScriptedInfo([Self.info(restoring: true), Self.info(restoring: true), Self.info(restoring: nil)])
        await wait(on: script)
        #expect(script.readCount == 3)
    }

    @Test func aDaemonThatStopsAnsweringEndsTheWait() async {
        let script = ScriptedInfo([Self.info(restoring: true), nil])
        await wait(on: script)
        #expect(script.readCount == 2)
    }

    @Test func aServingDaemonIsReadOnce() async {
        let script = ScriptedInfo([Self.info(restoring: nil)])
        await wait(on: script)
        #expect(script.readCount == 1)
    }

    /** A restore that never finishes ends at the bound rather than hanging. */
    @Test func aRestoreThatNeverFinishesEndsAtTheBound() async {
        let script = ScriptedInfo([Self.info(restoring: true)])
        await wait(on: script, timeoutSeconds: 0.05)
        #expect(script.readCount >= 2)
    }
}

@Suite(.temporaryTree) struct LaunchdAdminHandoffTests {
    /** Scripted launchd and daemon: `reads` is the sequence `daemon.info` answers
        (the last repeats), and every effect lands in `journal`. The successor
        wait defaults long, since the wait sleeps between reads and a throttled
        runner overruns each sleep: a test that reaches a later answer must not
        race the deadline. A test of the deadline itself passes `.deadline`. */
    private final class Script: Sendable {
        static let deadline = Duration.milliseconds(400)

        let agentPid: Int?
        let journal = OSAllocatedUnfairLock(initialState: [String]())
        let killAccepted: Bool
        let kickstartStatus: Int32
        private let readTally = OSAllocatedUnfairLock(initialState: 0)
        private let reads: [DaemonInfo?]
        private let successorWait: Duration

        var readCount: Int { readTally.withLock { $0 } }

        init(
            agentPid: Int? = nil, killAccepted: Bool = true, kickstartStatus: Int32 = 0, reads: [DaemonInfo?],
            successorWait: Duration = .seconds(30)
        ) {
            self.agentPid = agentPid
            self.killAccepted = killAccepted
            self.kickstartStatus = kickstartStatus
            self.reads = reads
            self.successorWait = successorWait
        }

        /** Every launchctl call `restart` makes lands in `journal` as its arguments. */
        var launchctl: LaunchdAdmin.Launchctl {
            { [self] arguments in
                journal.withLock { $0.append("launchctl " + arguments.joined(separator: " ")) }
                return (status: kickstartStatus, output: "")
            }
        }

        var effects: LaunchdAdmin.HandoffEffects {
            LaunchdAdmin.HandoffEffects(
                agentPid: { [self] in
                    journal.withLock { $0.append("agent pid") }
                    return agentPid
                },
                killAgent: { [self] in
                    journal.withLock { $0.append("kill") }
                    return killAccepted
                },
                readInfo: { [self] in
                    let index = readTally.withLock { value -> Int in
                        defer { value += 1 }
                        return min(value, reads.count - 1)
                    }
                    return reads[index]
                },
                requestHandoff: { [self] in journal.withLock { $0.append("handoff") } },
                successorWait: successorWait)
        }
    }

    private static func info(pid: Int, version: String, restoring: Bool? = nil) -> DaemonInfo {
        DaemonInfo(
            dataDir: "/d", daemonVersion: version, logsDir: "/l", pid: pid, proto: 1, restoring: restoring,
            socketPath: "/s")
    }

    @Test func noDaemonAnsweringAsksNothingOfLaunchd() async {
        let script = Script(reads: [nil])
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .nothingRunning)
        #expect(script.journal.withLock { $0 } == [])
    }

    @Test func aDaemonThatHonorsTheFieldIsHandedOffWithoutAskingLaunchd() async {
        let script = Script(agentPid: 7, reads: [Self.info(pid: 7, version: "3.1.0")])
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .handedOff)
        #expect(script.journal.withLock { $0 } == ["handoff"])
    }

    @Test func aPreHandoffAgentIsKilledAndItsNewerSuccessorHandedOff() async {
        let script = Script(
            agentPid: 7,
            reads: [
                Self.info(pid: 7, version: "3.0.0"), Self.info(pid: 7, version: "3.0.0"), nil,
                Self.info(pid: 8, version: "3.1.0"),
            ])
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .handedOff)
        #expect(script.journal.withLock { $0 } == ["agent pid", "kill", "handoff"])
    }

    @Test func aPreHandoffAgentRelaunchedAsTheSameOldBinaryWasRestartedByIt() async {
        let script = Script(
            agentPid: 7, reads: [Self.info(pid: 7, version: "3.0.0"), nil, Self.info(pid: 8, version: "3.0.0")])
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .restartedByRelaunch)
        #expect(script.journal.withLock { $0 } == ["agent pid", "kill"])
    }

    /** The successor answers `daemon.info` mid-restore; a handoff sent then
        would exit it before its adoption finished. */
    @Test func aSuccessorStillRestoringIsHandedOffOnlyOnceRestoreFinishes() async {
        let script = Script(
            agentPid: 7,
            reads: [
                Self.info(pid: 7, version: "3.0.0"), nil,
                Self.info(pid: 8, version: "3.1.0", restoring: true),
                Self.info(pid: 8, version: "3.1.0", restoring: true),
                Self.info(pid: 8, version: "3.1.0"),
            ])
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .handedOff)
        #expect(script.journal.withLock { $0 } == ["agent pid", "kill", "handoff"])
        #expect(script.readCount == 5)
    }

    /** The wait ends at the clock deadline with no handoff sent. */
    @Test func aSuccessorStillRestoringAtTheDeadlineIsHandedOffAnyway() async {
        let script = Script(
            agentPid: 7,
            reads: [Self.info(pid: 7, version: "3.0.0"), Self.info(pid: 8, version: "3.1.0", restoring: true)],
            successorWait: Script.deadline)
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .handedOff)
        #expect(script.journal.withLock { $0 } == ["agent pid", "kill", "handoff"])
    }

    @Test func aKilledAgentThatNeverComesBackLeavesNothingRunning() async {
        let script = Script(agentPid: 7, reads: [Self.info(pid: 7, version: "3.0.0"), nil], successorWait: Script.deadline)
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .nothingRunning)
        #expect(script.journal.withLock { $0 } == ["agent pid", "kill"])
    }

    @Test func aKilledPidThatKeepsAnsweringIsNotASuccessor() async {
        let script = Script(agentPid: 7, reads: [Self.info(pid: 7, version: "3.0.0")], successorWait: Script.deadline)
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .nothingRunning)
    }

    @Test func aPreHandoffDaemonThatIsNotTheAgentGetsTheRequestNotAKill() async {
        let script = Script(agentPid: 8, reads: [Self.info(pid: 7, version: "3.0.0")])
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .handedOff)
        #expect(script.journal.withLock { $0 } == ["agent pid", "handoff"])
    }

    @Test func anUnknownAgentPidIsNeverKilled() async {
        let script = Script(agentPid: nil, reads: [Self.info(pid: 7, version: "3.0.0")])
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .handedOff)
        #expect(script.journal.withLock { $0 } == ["agent pid", "handoff"])
    }

    @Test func aKillLaunchctlRefusesFallsBackToTheRequest() async {
        let script = Script(agentPid: 7, killAccepted: false, reads: [Self.info(pid: 7, version: "3.0.0")])
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .handedOff)
        #expect(script.journal.withLock { $0 } == ["agent pid", "kill", "handoff"])
    }

    @Test func aMalformedVersionOnTheAgentIsKilled() async {
        let script = Script(
            agentPid: 7, reads: [Self.info(pid: 7, version: "dev"), Self.info(pid: 8, version: "3.1.0")])
        let outcome = await LaunchdAdmin.handOffRunningDaemon(effects: script.effects)
        #expect(outcome == .handedOff)
        #expect(script.journal.withLock { $0 } == ["agent pid", "kill", "handoff"])
    }

    private static let kickstart = "launchctl kickstart -k \(LaunchdJobs.guiDomain)/\(LaunchdAdmin.label)"

    private func restart(_ script: Script) async throws {
        let dir = try TemporaryTree.path(named: "restart")
        let paths = DirectaPaths(dataDir: dir, logsDir: dir.appending(path: "logs"))
        _ = try await LaunchdAdmin.restart(
            paths: paths, effects: script.effects, launchctl: script.launchctl, awaitDaemon: {})
    }

    @Test func restartAfterAHandoffKickstartsTheJob() async throws {
        let script = Script(agentPid: 7, reads: [Self.info(pid: 7, version: "3.1.0")])
        try await restart(script)
        #expect(script.journal.withLock { $0 } == ["handoff", Self.kickstart])
    }

    @Test func restartWithNoDaemonRunningKickstartsTheJob() async throws {
        let script = Script(reads: [nil])
        try await restart(script)
        #expect(script.journal.withLock { $0 } == [Self.kickstart])
    }

    /** The killed daemon's relaunch was the restart; a `kickstart -k` now would
        SIGTERM the relaunched daemon into a drain. */
    @Test func restartAfterARelaunchOfTheSameOldBinaryRunsNoKickstart() async throws {
        let script = Script(
            agentPid: 7, reads: [Self.info(pid: 7, version: "3.0.0"), nil, Self.info(pid: 8, version: "3.0.0")])
        try await restart(script)
        #expect(script.journal.withLock { $0 } == ["agent pid", "kill"])
    }

    @Test func aRefusedKickstartFailsTheRestartWithTheInstallHint() async throws {
        let script = Script(kickstartStatus: 113, reads: [nil])
        let error = await #expect(throws: WireError.self) { try await restart(script) }
        #expect(error?.hint == "run: directa daemon install")
    }

    @Test func handoffUsesShortResponseTimeout() {
        #expect(LaunchdAdmin.handoffResponseTimeoutSeconds == 5)
    }

    @Test func uninstallUpgradeSkipsDrainingShutdownWhilePlainUninstallDrains() async throws {
        let dir = try TemporaryTree.path(named: "uninstall-effects")
        let paths = DirectaPaths(dataDir: dir, logsDir: dir.appending(path: "logs"))
        let events = OSAllocatedUnfairLock(initialState: [String]())
        let effects = LaunchdAdmin.UninstallEffects(
            applicationsAppPresent: { true },
            bootout: { events.withLock { $0.append("bootout") } },
            removePlist: { events.withLock { $0.append("removePlist") } },
            requestAppAgentUnregister: { events.withLock { $0.append("unregisterAgent") } },
            requestAppLaunchItemsUnregister: { events.withLock { $0.append("unregisterAll") } },
            requestShutdown: { events.withLock { $0.append("shutdown") } },
            waitUntilAgentUnloaded: { events.withLock { $0.append("waitUnloaded") } })

        await LaunchdAdmin.uninstall(
            effects: effects, loginItem: false, paths: paths, purge: false, upgrade: true)
        #expect(
            events.withLock { $0 } == ["unregisterAgent", "waitUnloaded", "bootout", "removePlist"])

        events.withLock { $0.removeAll() }
        await LaunchdAdmin.uninstall(
            effects: effects, loginItem: true, paths: paths, purge: false, upgrade: false)
        #expect(
            events.withLock { $0 }
                == ["shutdown", "unregisterAll", "waitUnloaded", "bootout", "removePlist"])
    }

    @Test func attemptBootstrapHonorsRebindOverDeliberateStopAndClearsBothMarkers() async throws {
        let dir = try TemporaryTree.path(named: "bootstrap-rebind")
        let paths = DirectaPaths(dataDir: dir, logsDir: dir.appending(path: "logs"))
        try FileManager.default.createDirectory(at: paths.dataDir, withIntermediateDirectories: true)
        try AtomicFile.write(Data(), to: paths.stoppedIntentFile)

        let started = OSAllocatedUnfairLock(initialState: 0)
        let skipped = await LaunchdAdmin.attemptBootstrap(paths: paths, environment: [:]) {
            started.withLock { $0 += 1 }
        }
        #expect(!skipped)
        #expect(started.withLock { $0 } == 0)
        #expect(LaunchdAdmin.deliberatelyStopped(paths: paths))

        try LaunchdAdmin.markAgentRebindNeeded(paths: paths)
        let failedStart = await LaunchdAdmin.attemptBootstrap(paths: paths, environment: [:]) {
            started.withLock { $0 += 1 }
            throw WireError(code: .daemonUnreachable, message: "not up yet")
        }
        #expect(!failedStart)
        #expect(started.withLock { $0 } == 1)
        #expect(LaunchdAdmin.deliberatelyStopped(paths: paths))
        #expect(LaunchdAdmin.agentRebindNeeded(paths: paths))

        let succeeded = await LaunchdAdmin.attemptBootstrap(paths: paths, environment: [:]) {
            started.withLock { $0 += 1 }
        }
        #expect(succeeded)
        #expect(started.withLock { $0 } == 2)
        #expect(!LaunchdAdmin.deliberatelyStopped(paths: paths))
        #expect(!LaunchdAdmin.agentRebindNeeded(paths: paths))
    }
}
