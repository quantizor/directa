import ArgumentParser
import DirectaKit
import DirectaTestSupport
import Foundation
import os
import Testing

@testable import directa

@Suite(.serialized, .temporaryTree) struct BudgetCommandTests {
    private static let bothLanesMessage =
        "--fast and --idle are two different lanes; pass one (the legacy --priority fast counts as --fast)"
    private static let bothLanesError = WireError(
        code: .usage,
        hint: "run: directa budget run --fast -- <command> or directa budget run --idle -- <command>",
        message: bothLanesMessage)
    private static let bothLanesHoldError = WireError(
        code: .usage,
        hint: "run: directa budget hold --fast or directa budget hold --idle",
        message: bothLanesMessage)

    @Test func parsesBudgetRunOptionsAndVerbatimCommandAfterTerminator() throws {
        let cmd = try BudgetRun.parse([
            "--fast",
            "--kind", "test",
            "--label", "unit suite",
            "--checkout", "/tmp/proj",
            "--",
            "pnpm", "test", "--", "--reporter=dot",
        ])
        #expect(cmd.laneOptions.fast)
        #expect(!cmd.laneOptions.idle)
        #expect(cmd.kind == "test")
        #expect(cmd.label == "unit suite")
        #expect(cmd.checkout == "/tmp/proj")
        #expect(cmd.command == ["pnpm", "test", "--", "--reporter=dot"])
        #expect(BudgetRun.usageError(kind: cmd.kind, label: cmd.label, command: cmd.command) == nil)
    }

    @Test func laneFlagsPickTheLaneAndDefaultToTheDefaultLane() throws {
        let none = try BudgetRun.parse(["--", "true"])
        let fast = try BudgetRun.parse(["--fast", "--", "true"])
        let idle = try BudgetRun.parse(["--idle", "--", "true"])
        #expect(try none.laneOptions.resolvedLane(hint: BudgetRun.laneChoiceHint).get() == .default)
        #expect(try fast.laneOptions.resolvedLane(hint: BudgetRun.laneChoiceHint).get() == .fast)
        #expect(try idle.laneOptions.resolvedLane(hint: BudgetRun.laneChoiceHint).get() == .idle)
    }

    @Test func fastAndIdleTogetherAreAUsageErrorForRunAndHold() throws {
        let run = try BudgetRun.parse(["--fast", "--idle", "--", "true"])
        guard case .failure(let runError) = run.laneOptions.resolvedLane(hint: BudgetRun.laneChoiceHint) else {
            Issue.record("expected --fast with --idle to fail")
            return
        }
        #expect(runError == Self.bothLanesError)
        #expect(CLIRunner.exitStatus(for: runError.code) == 2)

        let hold = try BudgetHold.parse(["--fast", "--idle"])
        guard case .failure(let holdError) = hold.laneOptions.resolvedLane(hint: BudgetHold.laneChoiceHint) else {
            Issue.record("expected --fast with --idle to fail on hold")
            return
        }
        #expect(holdError == Self.bothLanesHoldError)
    }

    @Test func everyLegacyFlagParsesAndIsIgnored() throws {
        let hint = BudgetRun.laneChoiceHint
        let legacy = try BudgetRun.parse([
            "--mb", "6000",
            "--priority", "normal",
            "--workers-min", "2",
            "--workers-max", "6",
            "--extra-mb", "1200",
            "--", "pnpm", "test",
        ])
        #expect(legacy.laneOptions.legacyMemoryMb == 6_000)
        #expect(legacy.laneOptions.legacyPriority == .normal)
        #expect(legacy.laneOptions.legacyWorkersMin == 2)
        #expect(legacy.laneOptions.legacyWorkersMax == 6)
        #expect(legacy.laneOptions.legacyExtraMb == 1_200)
        #expect(try legacy.laneOptions.resolvedLane(hint: hint).get() == .default)
        #expect(legacy.command == ["pnpm", "test"])

        let auto = try BudgetRun.parse(["--priority", "auto", "--", "true"])
        #expect(try auto.laneOptions.resolvedLane(hint: hint).get() == .default)

        let holdLegacy = try BudgetHold.parse([
            "--mb", "4096", "--priority", "normal", "--workers-min", "2", "--workers-max", "6", "--extra-mb", "800",
        ])
        #expect(holdLegacy.laneOptions.legacyMemoryMb == 4_096)
        #expect(try holdLegacy.laneOptions.resolvedLane(hint: hint).get() == .default)
    }

    @Test func legacyPriorityFastActsAsFastAndConflictsWithIdle() throws {
        let hint = BudgetRun.laneChoiceHint
        let fast = try BudgetRun.parse(["--priority", "fast", "--", "true"])
        #expect(try fast.laneOptions.resolvedLane(hint: hint).get() == .fast)

        let both = try BudgetRun.parse(["--priority", "fast", "--idle", "--", "true"])
        guard case .failure(let error) = both.laneOptions.resolvedLane(hint: hint) else {
            Issue.record("expected --priority fast with --idle to fail")
            return
        }
        #expect(error == Self.bothLanesError)

        let normalIdle = try BudgetRun.parse(["--priority", "normal", "--idle", "--", "true"])
        #expect(try normalIdle.laneOptions.resolvedLane(hint: hint).get() == .idle)
    }

    @Test func legacyFlagsAreAbsentFromHelpAndLaneFlagsAreListed() {
        for help in [BudgetRun.helpMessage(), BudgetHold.helpMessage()] {
            for hidden in ["--mb", "--priority", "--workers-min", "--workers-max", "--extra-mb"] {
                #expect(!help.contains(hidden), "\(hidden) must not appear in help")
            }
            #expect(help.contains("--fast"))
            #expect(help.contains("--idle"))
        }
    }

    @Test func rejectsMissingCommandAndBlankKind() throws {
        let emptyCmd = try #require(BudgetRun.usageError(kind: "run", label: nil, command: []))
        #expect(
            emptyCmd
                == WireError(
                    code: .usage,
                    hint: "run: directa budget run -- <command>",
                    message: "directa budget run needs a command after `--`; its own options go before it"))

        let blankKind = try #require(BudgetRun.usageError(kind: "  ", label: nil, command: ["true"]))
        #expect(blankKind.code == .usage)
    }

    @Test func budgetSetValidatesPercentAndResetFlags() throws {
        #expect(BudgetSet.usageError(percent: 60, reset: false) == nil)
        #expect(BudgetSet.usageError(percent: nil, reset: true) == nil)
        #expect(BudgetSet.usageError(percent: 60, reset: true)?.code == .usage)
        #expect(BudgetSet.usageError(percent: nil, reset: false)?.code == .usage)
        #expect(BudgetSet.usageError(percent: 5, reset: false)?.code == .usage)
    }

    @Test func acquireWithFallbackReturnsGracefulFallbackWhenDaemonUnreachable() async throws {
        let dir = try TemporaryTree.directory(named: "budget-fallback")
        let missingSocket = dir.appending(path: "missing.sock").path
        let params = BudgetAcquireParams(checkout: dir.path, kind: "test", label: "echo hi", pid: Int(getpid()))
        let outcome = await BudgetRun.acquireWithFallback(
            params: params, bootstrap: false, socketPath: missingSocket, note: { _ in })
        switch outcome {
        case .fallback(let message):
            #expect(
                message
                    == "directa budget: daemon unreachable; running without a budget lease (run: directa daemon start)")
        case .leased:
            Issue.record("expected fallback when daemon socket does not exist")
        }
    }

    @Test func acquireWithFallbackNamesTheCauseWhenTheDaemonPredatesBudgetAcquire() async throws {
        let message = try await Self.fallbackMessage(
            replyingWith: .refusal(
                WireError(code: .usage, message: WireError.unknownMethodMessage(WireMethod.budgetAcquire.rawValue))))
        #expect(
            message
                == "directa budget: running daemon predates machine budget support; running without a budget lease (run: directa daemon restart)"
        )
    }

    @Test func acquireWithFallbackNamesTheCauseWhenTheDaemonRefusesTheRequest() async throws {
        let message = try await Self.fallbackMessage(
            replyingWith: .refusal(WireError(code: .usage, message: "label must be at most 256 bytes, got 300")))
        #expect(message == "directa budget: label must be at most 256 bytes, got 300; running without a budget lease")
    }

    @Test func acquireWithFallbackFallsBackWhenTheDaemonAnswersWithAResultItCannotRead() async throws {
        let message = try await Self.fallbackMessage(replyingWith: .unreadableResult)
        let decodeFailure = try #require(
            Self.decodeFailure(
                of: WireResponse<BudgetAcquireResult>.self, from: #"{"id":"c1","ok":true,"result":{}}"#))
        #expect(message == "directa budget: \(decodeFailure.localizedDescription); running without a budget lease")
    }

    private static func decodeFailure<Value: Decodable>(of type: Value.Type, from json: String) -> (any Error)? {
        do {
            _ = try JSONCoding.decoder().decode(type, from: Data(json.utf8))
            return nil
        } catch {
            return error
        }
    }

    private static func fallbackMessage(replyingWith reply: RestartingDaemon.Reply) async throws -> String {
        let daemon = RestartingDaemon()
        let lives = daemon.run(waiting: [], reply: reply)
        let params = BudgetAcquireParams(
            checkout: "/tmp/p", holderPid: Int(getpid()), kind: "test", label: "queued", pid: Int(getpid()))
        let outcome = await BudgetRun.acquireWithFallback(
            params: params, bootstrap: false, socketPath: daemon.path, note: { _ in })
        for await _ in lives {}
        switch outcome {
        case .fallback(let message):
            return message
        case .leased(let client, _):
            await client.close()
            throw WireError(code: .internalError, message: "expected a fallback, got a lease")
        }
    }

    @Test func childRunnerPreservesExitCodeAndEnvironment() async throws {
        let dir = try TemporaryTree.directory(named: "budget-child")
        let marker = dir.appending(path: "env.txt")
        let env = BudgetPolicy.leasedEnvironment(inherited: ["PATH": "/usr/bin:/bin"], leaseId: "lease-123")
        let code = await BudgetChildRunner.run(
            ["/bin/sh", "-c", "printf '%s' \"$DIRECTA_BUDGET_LEASE\" > \"\(marker.path)\"; exit 7"],
            cwd: dir.path,
            environment: env)
        #expect(code == 7)
        let written = try String(contentsOf: marker, encoding: .utf8)
        #expect(written == "lease-123")
    }

    @Test func childRunnerReturnsTheExitCodeWhileADescendantOutlivesTheChild() async throws {
        let dir = try TemporaryTree.directory(named: "budget-descendant")
        let descendantPidFile = dir.appending(path: "descendant.pid")
        let status = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        let runner = Task {
            let code = await BudgetChildRunner.run(
                ["/bin/sh", "-c", "(sleep 60 & echo $! > \"$DESCENDANT_PID_FILE\"); exit 3"],
                cwd: dir.path,
                environment: ["DESCENDANT_PID_FILE": descendantPidFile.path, "PATH": "/usr/bin:/bin"])
            status.withLock { $0 = code }
        }
        defer {
            runner.cancel()
            if let descendant = Self.pid(in: descendantPidFile) { kill(descendant, SIGKILL) }
        }

        let returned = try await eventually(within: .seconds(5)) { status.withLock { $0 } != nil }
        #expect(returned)
        #expect(status.withLock { $0 } == 3)
        let descendant = try #require(Self.pid(in: descendantPidFile))
        #expect(kill(descendant, 0) == 0)
    }

    @Test func childRunnerIgnoresSIGINTAndReturnsOnceTheChildExits() async throws {
        let dir = try TemporaryTree.directory(named: "budget-sigint")
        let readyFile = dir.appending(path: "ready.pid")
        let status = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        let ignoredBefore = Self.ignores(SIGINT)
        let runner = Task {
            let code = await BudgetChildRunner.run(
                ["/bin/sh", "-c", "echo $$ > \"$READY_FILE\"; exec sleep 60"],
                cwd: dir.path,
                environment: ["READY_FILE": readyFile.path, "PATH": "/usr/bin:/bin"])
            status.withLock { $0 = code }
        }
        let childPid = try #require(try await firstAnswer(within: .seconds(5)) { Self.pid(in: readyFile) })
        defer {
            kill(childPid, SIGKILL)
            runner.cancel()
        }

        kill(getpid(), SIGINT)

        let returnedEarly = try await eventually(within: .milliseconds(300)) { status.withLock { $0 } != nil }
        #expect(!returnedEarly)
        #expect(kill(childPid, 0) == 0)

        kill(childPid, SIGKILL)
        let returned = try await eventually(within: .seconds(5)) { status.withLock { $0 } != nil }
        #expect(returned)
        #expect(status.withLock { $0 } == 128 + SIGKILL)
        #expect(Self.ignores(SIGINT) == ignoredBefore)
    }

    @Test func childRunnerChildDoesNotInheritTheIgnoredSIGINT() async throws {
        let dir = try TemporaryTree.directory(named: "budget-sigint-default")
        let code = await BudgetChildRunner.run(
            ["/bin/sh", "-c", "kill -INT $$; sleep 5; exit 0"],
            cwd: dir.path,
            environment: ["PATH": "/usr/bin:/bin"])
        #expect(code == 128 + SIGINT)
    }

    @Test func childRunnerForwardsSIGTERMToTheChildAndReturnsTheStatusItChose() async throws {
        let dir = try TemporaryTree.directory(named: "budget-sigterm")
        let readyFile = dir.appending(path: "ready.pid")
        let termFile = dir.appending(path: "term.txt")
        let status = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        let ignoredBefore = Self.ignores(SIGTERM)
        let runner = Task {
            let code = await BudgetChildRunner.run(
                [
                    "/bin/sh", "-c",
                    "trap 'echo seen > \"$TERM_FILE\"; exit 9' TERM; echo $$ > \"$READY_FILE\"; while :; do sleep 0.1; done",
                ],
                cwd: dir.path,
                environment: [
                    "PATH": "/usr/bin:/bin", "READY_FILE": readyFile.path, "TERM_FILE": termFile.path,
                ])
            status.withLock { $0 = code }
        }
        let childPid = try #require(try await firstAnswer(within: .seconds(5)) { Self.pid(in: readyFile) })
        defer {
            kill(childPid, SIGKILL)
            runner.cancel()
        }

        kill(getpid(), SIGTERM)

        let returned = try await eventually(within: .seconds(5)) { status.withLock { $0 } != nil }
        #expect(returned)
        #expect(status.withLock { $0 } == 9)
        #expect(try String(contentsOf: termFile, encoding: .utf8) == "seen\n")
        #expect(Self.ignores(SIGTERM) == ignoredBefore)
    }

    private static func pid(in file: URL) -> pid_t? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        return pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func ignores(_ signalNumber: Int32) -> Bool {
        var current = sigaction()
        sigaction(signalNumber, nil, &current)
        return unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
    }

    @Test func decodeWaitStatusFollowsPosixSignalConvention() {
        #expect(BudgetChildRunner.decodeWaitStatus(42 << 8) == 42)
        #expect(BudgetChildRunner.decodeWaitStatus(SIGKILL) == 137)
    }

    @Test func budgetHoldParsesOptionsAndFormatsTheGrant() throws {
        let cmd = try BudgetHold.parse([
            "--idle",
            "--kind", "vitest",
            "--label", "unit suite",
            "--pid", "12345",
            "--json",
        ])
        #expect(cmd.laneOptions.idle)
        #expect(cmd.kind == "vitest")
        #expect(cmd.label == "unit suite")
        #expect(cmd.ownerPid == 12_345)
        #expect(cmd.global.json)
        #expect(BudgetHold.usageError(kind: cmd.kind, label: cmd.label, ownerPid: cmd.ownerPid) == nil)
        #expect(BudgetHold.usageError(kind: "run", label: "x", ownerPid: 0)?.code == .usage)

        #expect(
            BudgetHold.formatHumanGrant(BudgetAcquireResult(lane: .fast, leaseId: "lease-9"))
                == "DIRECTA_BUDGET_LEASE=lease-9")
        #expect(BudgetRun.resolvedLabel(explicit: "   ", command: ["pnpm", "test"]) == "pnpm test")
        #expect(BudgetRun.resolvedLabel(explicit: nil, command: [String(repeating: "a", count: 150)]).count == 120)
    }

    @Test func budgetHoldGrantsWhenNoDaemonIsReachableOrTheLeaseIsInherited() {
        #expect(BudgetHold.fallbackGrant(lane: .idle) == BudgetAcquireResult(lane: .idle, leaseId: "fallback"))
        #expect(
            BudgetHold.bypassGrant(lane: .fast, inherited: ["DIRECTA_BUDGET_LEASE": "outer-7"])
                == BudgetAcquireResult(lane: .fast, leaseId: "outer-7"))
        #expect(
            BudgetHold.bypassGrant(lane: .default, inherited: ["CI": "true"])
                == BudgetAcquireResult(lane: .default, leaseId: "bypass"))
        #expect(
            BudgetHold.bypassGrant(lane: .default, inherited: ["DIRECTA_BUDGET_LEASE": ""])
                == BudgetAcquireResult(lane: .default, leaseId: "bypass"))
    }

    @Test func budgetHoldWaiterIgnoresNonEOFBytesAndReleasesOnceTheInputPipeCloses() async throws {
        let pipe = Pipe()
        let readFd = pipe.fileHandleForReading.fileDescriptor
        let writeHandle = pipe.fileHandleForWriting
        let finished = OSAllocatedUnfairLock(initialState: false)
        let holdTask = Task {
            await BudgetHoldWaiter.waitUntilReleased(inputFd: readFd)
            finished.withLock { $0 = true }
        }
        try writeHandle.write(contentsOf: Data("keep-open\n".utf8))
        #expect(!(try await eventually(within: .milliseconds(300)) { finished.withLock { $0 } }))
        try writeHandle.close()
        await holdTask.value
        #expect(finished.withLock { $0 })
    }

    @Test(arguments: [false, true])
    func budgetHoldWaiterReleasesWhenTheLastWriterOfANamedPipeCloses(readEndStaysNonBlocking: Bool) async throws {
        let dir = try TemporaryTree.directory(named: "budget-fifo")
        let path = dir.appending(path: "input.fifo").path
        try #require(mkfifo(path, 0o600) == 0)
        let readFd = open(path, O_RDONLY | O_NONBLOCK)
        try #require(readFd >= 0)
        defer { close(readFd) }
        let writeFd = open(path, O_WRONLY)
        try #require(writeFd >= 0)
        if !readEndStaysNonBlocking {
            let flags = fcntl(readFd, F_GETFL)
            try #require(fcntl(readFd, F_SETFL, flags & ~O_NONBLOCK) == 0)
        }

        let finished = OSAllocatedUnfairLock(initialState: false)
        Task {
            await BudgetHoldWaiter.waitUntilReleased(inputFd: readFd)
            finished.withLock { $0 = true }
        }
        let wrote = Array("keep-open\n".utf8)
        try #require(write(writeFd, wrote, wrote.count) == wrote.count)
        #expect(!(try await eventually(within: .milliseconds(300)) { finished.withLock { $0 } }))

        close(writeFd)
        let released = try await eventually(within: .seconds(5)) { finished.withLock { $0 } }
        #expect(released)
    }

    @Test func aQueuedHoldAbandonsItsAcquireWhenItsInputEndsBeforeTheGrant() async throws {
        let daemon = RestartingDaemon()
        let gate = DispatchSemaphore(value: 0)
        let answer = BudgetAcquireResult(lane: .default, leaseId: "lease-nobody-reads")
        let lives = daemon.run(waiting: [], reply: .answerOnceReleased(answer, gate))
        let pipe = Pipe()
        let input = BudgetHoldInput(inputFd: pipe.fileHandleForReading.fileDescriptor)
        let abandoned = OSAllocatedUnfairLock(initialState: 0)
        let notes = OSAllocatedUnfairLock(initialState: [String]())
        let params = BudgetAcquireParams(
            checkout: "/tmp/p", holderPid: Int(getpid()), kind: "test", label: "queued", pid: Int(getpid()))
        let acquiring = Task {
            await BudgetHold.acquire(
                params: params, bootstrap: false, socketPath: daemon.path, input: input,
                abandon: { abandoned.withLock { $0 += 1 } },
                note: { line in notes.withLock { $0.append(line) } })
        }
        defer { gate.signal() }

        let queued = try await eventually(within: .seconds(5)) { !notes.withLock { $0 }.isEmpty }
        try #require(queued)
        try pipe.fileHandleForWriting.write(contentsOf: Data("keep-open\n".utf8))
        #expect(!(try await eventually(within: .milliseconds(300)) { abandoned.withLock { $0 } > 0 }))

        try pipe.fileHandleForWriting.close()
        let abandonedAfterEnd = try await eventually(within: .seconds(5)) { abandoned.withLock { $0 } > 0 }
        #expect(abandonedAfterEnd)
        #expect(abandoned.withLock { $0 } == 1)

        gate.signal()
        if case .leased(let client, _) = await acquiring.value { await client.close() }
        for await _ in lives {}
    }

    @Test func aHoldWhoseInputAlreadyEndedRunsItsCloseHandlerAtOnce() async throws {
        let pipe = Pipe()
        let input = BudgetHoldInput(inputFd: pipe.fileHandleForReading.fileDescriptor)
        try pipe.fileHandleForWriting.close()
        let ended = try await eventually(within: .seconds(5)) { input.isClosed }
        try #require(ended)

        let calls = OSAllocatedUnfairLock(initialState: 0)
        input.onClose { calls.withLock { $0 += 1 } }
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func budgetRunNamesThisProcessAsBothHolderAndRoot() throws {
        let dir = try TemporaryTree.directory(named: "budget-holder-pid")
        let me = Int(getpid())

        #expect(
            BudgetRun.acquireParams(
                checkout: dir.path, command: ["echo", "hi"], kind: "test", label: nil, lane: .fast)
                == BudgetAcquireParams(
                    checkout: canonicalProjectPath(dir.path), holderPid: me, kind: "test", label: "echo hi",
                    lane: .fast, pid: me))
    }

    @Test func budgetHoldRootsTheLeaseAtPidElseTheParentAndHoldsAsThisProcess() throws {
        let dir = try TemporaryTree.directory(named: "budget-hold-root")
        let me = Int(getpid())

        #expect(
            BudgetHold.acquireParams(
                checkout: dir.path, kind: "vitest", label: "hold", lane: .idle, ownerPid: 99_999, parentPid: 4_242)
                == BudgetAcquireParams(
                    checkout: canonicalProjectPath(dir.path), holderPid: me, kind: "vitest", label: "hold",
                    lane: .idle, pid: 99_999))
        #expect(
            BudgetHold.acquireParams(
                checkout: dir.path, kind: "vitest", label: "hold", lane: .default, ownerPid: nil, parentPid: 4_242)
                == BudgetAcquireParams(
                    checkout: canonicalProjectPath(dir.path), holderPid: me, kind: "vitest", label: "hold",
                    lane: .default, pid: 4_242))
        #expect(
            BudgetHold.acquireParams(
                checkout: dir.path, kind: "vitest", label: "hold", lane: .default, ownerPid: nil
            ).pid == Int(getppid()))
    }

    /** A queued client survives two daemon restarts that land further apart
        than the reconnect budget: the `budget.waiting` event on the reconnected
        socket starts the next outage's budget afresh. Each outage itself is
        shorter than the budget. */
    @Test func aQueuedClientSurvivesTwoRestartsFurtherApartThanTheReconnectBudget() async throws {
        let daemon = RestartingDaemon()
        let params = BudgetAcquireParams(
            checkout: "/tmp/p", holderPid: Int(getpid()), kind: "test", label: "queued", pid: Int(getpid()))
        let answer = BudgetAcquireResult(lane: .default, leaseId: "lease-after-restarts")
        let lives = daemon.run(
            waiting: [
                RestartingDaemon.Life(downSeconds: 0.3, lingerSeconds: 0.1),
                RestartingDaemon.Life(downSeconds: 0.3, lingerSeconds: 1.5),
            ],
            reply: .answer(answer))
        let notes = OSAllocatedUnfairLock(initialState: [String]())

        let outcome = await BudgetRun.acquireWithFallback(
            params: params, bootstrap: false, socketPath: daemon.path, reconnectBudgetSeconds: 1,
            note: { line in notes.withLock { $0.append(line) } })

        switch outcome {
        case .leased(let client, let result):
            #expect(result == answer)
            await client.close()
        case .fallback(let reason):
            Issue.record("expected the lease after both restarts, fell back: \(reason)")
        }
        for await _ in lives {}
        #expect(daemon.received.withLock { $0 } == [params, params, params])
        let waitLine =
            #"directa budget: waiting to run test "queued" (default lane): another run is first in line. Live leases: none. Nothing to do: this run starts by itself when it can."#
        #expect(notes.withLock { $0 } == [waitLine, waitLine])
    }
}

/** A daemon that dies and comes back. Each waiting life binds the socket
    path, accepts one connection, sends hello, reads the `budget.acquire`
    request, sends one `budget.waiting` event, holds the connection for
    `lingerSeconds`, then goes away (listener, path, and connection) for
    `downSeconds`, so a reconnect finds nothing to connect to. The last life
    sends its `Reply` to the request and stays until the client closes. Runs
    on its own thread, since accept and read block. */
private final class RestartingDaemon: Sendable {
    struct Life: Sendable {
        let downSeconds: Double
        let lingerSeconds: Double
    }

    enum Reply: Sendable {
        case answer(BudgetAcquireResult)
        case answerOnceReleased(BudgetAcquireResult, DispatchSemaphore)
        case refusal(WireError)
        case unreadableResult
    }

    let path = "/tmp/directa-bc-\(UUID().uuidString.prefix(8)).sock"
    let received = OSAllocatedUnfairLock(initialState: [BudgetAcquireParams]())

    deinit {
        unlink(path)
    }

    func run(waiting: [Life], reply: Reply) -> AsyncStream<Void> {
        let (done, finish) = AsyncStream<Void>.makeStream()
        let firstListener = bindAndListen()
        Thread {
            defer { finish.finish() }
            var nextListener = firstListener
            for life in waiting {
                guard let listener = nextListener ?? self.bindAndListen() else { return }
                nextListener = nil
                guard let (connection, id) = self.acceptRequest(on: listener) else {
                    close(listener)
                    unlink(self.path)
                    return
                }
                _ = id
                Self.send(
                    WireEvent(
                        event: BudgetWireEvent.waiting,
                        params: BudgetWaitingEvent(
                            lane: .default, leases: [], now: Date(), why: BudgetWaitReason(reason: .turn))),
                    to: connection)
                Thread.sleep(forTimeInterval: life.lingerSeconds)
                close(listener)
                unlink(self.path)
                close(connection)
                Thread.sleep(forTimeInterval: life.downSeconds)
            }
            guard let listener = nextListener ?? self.bindAndListen() else { return }
            guard let (connection, id) = self.acceptRequest(on: listener) else {
                close(listener)
                unlink(self.path)
                return
            }
            switch reply {
            case .answer(let answer):
                Self.send(WireResponse(id: id, ok: true, result: answer), to: connection)
            case .answerOnceReleased(let answer, let gate):
                Self.send(
                    WireEvent(
                        event: BudgetWireEvent.waiting,
                        params: BudgetWaitingEvent(
                            lane: .default, leases: [], now: Date(), why: BudgetWaitReason(reason: .turn))),
                    to: connection)
                _ = gate.wait(timeout: .now() + 10)
                Self.send(WireResponse(id: id, ok: true, result: answer), to: connection)
            case .refusal(let error):
                Self.send(WireResponse<WireEmpty>(error: error, id: id, ok: false), to: connection)
            case .unreadableResult:
                Self.send(WireResponse(id: id, ok: true, result: WireEmpty()), to: connection)
            }
            var scratch = [UInt8](repeating: 0, count: 256)
            while read(connection, &scratch, scratch.count) > 0 {}
            close(listener)
            unlink(self.path)
            close(connection)
        }.start()
        return done
    }

    private func bindAndListen() -> Int32? {
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 4) == 0 else {
            close(listener)
            return nil
        }
        return listener
    }

    /** Accepts one connection on `listener`, sends hello, and reads one
        request, recording its params; nil when the accept times out or any
        step fails. */
    private func acceptRequest(on listener: Int32) -> (connection: Int32, id: String)? {
        var pfd = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, 5_000) > 0 else { return nil }
        let connection = accept(listener, nil, nil)
        guard connection >= 0 else { return nil }
        Self.send(
            WireEvent(
                event: "hello",
                params: HelloParams(daemonVersion: DirectaVersion.version, proto: DirectaVersion.proto)),
            to: connection)
        var buffer = NDJSONBuffer()
        var scratch = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(connection, &scratch, scratch.count)
            guard n > 0 else {
                close(connection)
                return nil
            }
            guard let line = buffer.feed(Data(scratch[0..<n])).first else { continue }
            guard
                let request = try? JSONCoding.decoder().decode(
                    WireRequest<BudgetAcquireParams>.self, from: line)
            else {
                close(connection)
                return nil
            }
            received.withLock { $0.append(request.params) }
            return (connection, request.id)
        }
    }

    private static func send<T: Encodable>(_ frame: T, to connection: Int32) {
        guard let data = try? NDJSON.encodeLine(frame) else { return }
        _ = data.withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
    }
}
