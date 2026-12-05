import ArgumentParser
import DirectaKit
import DirectaTestSupport
import Foundation
import os
import Testing

@testable import directa

enum LaneSubject: String, CaseIterable, Sendable {
    case hold
    case run
}

struct LaneCase: CustomTestStringConvertible, Sendable {
    enum Expected: Sendable {
        case conflict
        case lane(BudgetLane)
    }

    let arguments: [String]
    let expected: Expected

    var testDescription: String { arguments.isEmpty ? "no flags" : arguments.joined(separator: " ") }
}

let laneCases = [
    LaneCase(arguments: [], expected: .lane(.default)),
    LaneCase(arguments: ["--fast"], expected: .lane(.fast)),
    LaneCase(arguments: ["--idle"], expected: .lane(.idle)),
    LaneCase(arguments: ["--fast", "--idle"], expected: .conflict),
    LaneCase(arguments: ["--priority", "fast"], expected: .lane(.fast)),
    LaneCase(arguments: ["--priority", "fast", "--idle"], expected: .conflict),
    LaneCase(arguments: ["--priority", "normal", "--idle"], expected: .lane(.idle)),
    LaneCase(arguments: ["--priority", "auto"], expected: .lane(.default)),
    LaneCase(
        arguments: [
            "--mb", "6000", "--priority", "normal", "--workers-min", "2", "--workers-max", "6", "--extra-mb", "1200",
        ],
        expected: .lane(.default)),
]

enum HoldInputKind: CaseIterable, CustomTestStringConvertible, Sendable {
    case anonymousPipe
    case namedPipeBlockingRead
    case namedPipeNonBlockingRead

    var testDescription: String {
        switch self {
        case .anonymousPipe: "anonymous pipe"
        case .namedPipeBlockingRead: "named pipe, blocking read end"
        case .namedPipeNonBlockingRead: "named pipe, non-blocking read end"
        }
    }

    func open(in directory: URL) throws -> (readFd: Int32, writeFd: Int32) {
        switch self {
        case .anonymousPipe:
            var fds: [Int32] = [0, 0]
            try #require(pipe(&fds) == 0)
            return (fds[0], fds[1])
        case .namedPipeBlockingRead, .namedPipeNonBlockingRead:
            let path = directory.appending(path: "input.fifo").path
            try #require(mkfifo(path, 0o600) == 0)
            let readFd = Darwin.open(path, O_RDONLY | O_NONBLOCK)
            try #require(readFd >= 0)
            let writeFd = Darwin.open(path, O_WRONLY)
            try #require(writeFd >= 0)
            if self == .namedPipeBlockingRead {
                let flags = fcntl(readFd, F_GETFL)
                try #require(fcntl(readFd, F_SETFL, flags & ~O_NONBLOCK) == 0)
            }
            return (readFd, writeFd)
        }
    }
}

@Suite(.serialized, .temporaryTree) struct BudgetCommandTests {
    private static let bothLanesMessage =
        "--fast and --idle are two different lanes; pass one (the legacy --priority fast counts as --fast)"
    private static let bothLanesError = WireError(
        code: .usage,
        hint: "run: directa run --fast -- <command> or directa run --idle -- <command>",
        message: bothLanesMessage)
    private static let bothLanesHoldError = WireError(
        code: .usage,
        hint: "run: directa budget hold --fast or directa budget hold --idle",
        message: bothLanesMessage)

    @Test(arguments: [["run"], ["budget", "run"]])
    func topLevelRunAndTheHiddenBudgetRunAliasParseTheSameOptionsAndVerbatimCommand(root: [String]) throws {
        let parsed = try Directa.parseAsRoot(
            root + [
                "--fast",
                "--kind", "test",
                "--label", "unit suite",
                "--checkout", "/tmp/proj",
                "--",
                "pnpm", "test", "--", "--reporter=dot",
            ])
        let options =
            root == ["run"]
            ? try #require(parsed as? Run).options
            : try #require(parsed as? BudgetRunAlias).options

        #expect(options.kind == "test")
        #expect(options.label == "unit suite")
        #expect(options.checkout == "/tmp/proj")
        #expect(options.command == ["pnpm", "test", "--", "--reporter=dot"])
        #expect(options.laneOptions.resolvedLane(hint: "") == .success(.fast))
        #expect(Run.usageError(kind: options.kind, label: options.label, command: options.command) == nil)
    }

    @Test func anUnknownRunOptionNamesTheCommandPathOnceAtTheTopLevelAndUnderBudget() {
        func message(_ root: [String]) -> String {
            do {
                _ = try Directa.parseAsRoot(root + ["--bogus", "--", "true"])
                return "parsed"
            } catch {
                return Directa.fullMessage(for: error)
            }
        }

        func expected(_ path: String) -> String {
            """
            Error: Unknown option '--bogus'
            Usage: \(path) [--json] [--no-bootstrap] [--project <project>] [--fast] [--idle] [--kind <kind>] [--label <label>] [--checkout <checkout>] -- [<command> ...]
              See '\(path) --help' for more information.
            """
        }

        #expect(message(["run"]) == expected("directa run"))
        #expect(message(["budget", "run"]) == expected("directa budget run"))
    }

    @Test func budgetHelpListsEverySubcommandButTheHiddenRunAlias() {
        let lines = BudgetCommand.helpMessage(columns: 80).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let listed = lines.drop { $0 != "SUBCOMMANDS:" }.dropFirst().prefix { !$0.isEmpty }
        #expect(
            Array(listed) == [
                "  hold                    Acquire a machine budget lease and hold it until",
                "                          stdin closes or SIGTERM.",
                "  status (default)        Show machine budget capacity, health floors, live",
                "                          leases, and wait queue.",
                "  set                     Configure the machine run budget percentage (default",
                "                          75%).",
            ])
    }

    @Test(arguments: LaneSubject.allCases, laneCases)
    func laneFlagsPickTheLaneAndFastWithIdleIsAUsageError(subject: LaneSubject, laneCase: LaneCase) throws {
        let resolved = try Self.resolvedLane(subject, arguments: laneCase.arguments)
        switch laneCase.expected {
        case .lane(let lane):
            #expect(resolved == .success(lane))
        case .conflict:
            let expectedError = subject == .run ? Self.bothLanesError : Self.bothLanesHoldError
            #expect(resolved == .failure(expectedError))
            #expect(CLIRunner.exitStatus(for: expectedError.code) == 2)
        }
    }

    private static func resolvedLane(
        _ subject: LaneSubject, arguments: [String]
    ) throws -> Result<BudgetLane, WireError> {
        switch subject {
        case .run:
            try Run.parse(arguments + ["--", "true"]).options.laneOptions.resolvedLane(hint: Run.laneChoiceHint)
        case .hold:
            try BudgetHold.parse(arguments).laneOptions.resolvedLane(hint: BudgetHold.laneChoiceHint)
        }
    }

    @Test func theLaneFlagsAreListedInHelpAndEverySizeClaimFlagIsHidden() {
        let expectedLaneLines = [
            "  --fast                  Fast lane for a short run expected to finish quickly",
            "                          (lint, one test file, a typecheck).",
            "  --idle                  Idle lane for background work that can wait for spare",
            "                          CPU.",
        ]
        for help in [Run.helpMessage(columns: 80), BudgetHold.helpMessage(columns: 80)] {
            let lines = help.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let fromFast = lines.drop { !$0.hasPrefix("  --fast") }
            #expect(Array(fromFast.prefix(4)) == expectedLaneLines)
            for hidden in ["--mb", "--priority", "--workers-min", "--workers-max", "--extra-mb"] {
                #expect(!help.contains(hidden), "\(hidden) must not appear in help")
            }
        }
    }

    @Test func rejectsMissingCommandAndBlankKind() throws {
        let emptyCmd = try #require(Run.usageError(kind: "run", label: nil, command: []))
        #expect(
            emptyCmd
                == WireError(
                    code: .usage,
                    hint: "run: directa run -- <command>",
                    message: "directa run needs a command after `--`; its own options go before it"))

        let blankKind = try #require(Run.usageError(kind: "  ", label: nil, command: ["true"]))
        #expect(blankKind == WireError(code: .usage, message: "kind must not be empty"))
    }

    @Test func budgetSetValidatesPercentAndResetFlags() throws {
        let setHint = "run: directa budget set --percent 75"
        #expect(BudgetSet.usageError(percent: 60, reset: false) == nil)
        #expect(BudgetSet.usageError(percent: nil, reset: true) == nil)
        #expect(
            BudgetSet.usageError(percent: 60, reset: true)
                == WireError(
                    code: .usage, hint: setHint, message: "pass either --percent <10-95> or --reset, not both"))
        #expect(
            BudgetSet.usageError(percent: nil, reset: false)
                == WireError(code: .usage, hint: setHint, message: "pass --percent <10-95> or --reset"))
        #expect(
            BudgetSet.usageError(percent: 5, reset: false)
                == WireError(
                    code: .usage, hint: setHint, message: "sharePercent must be between 10 and 95, got 5"))
    }

    @Test func acquireWithFallbackReturnsGracefulFallbackWhenDaemonUnreachable() async throws {
        let dir = try TemporaryTree.directory(named: "budget-fallback")
        let missingSocket = dir.appending(path: "missing.sock").path
        let params = BudgetAcquireParams(checkout: dir.path, kind: "test", label: "echo hi", pid: Int(getpid()))
        let outcome = await Run.acquireWithFallback(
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
        let outcome = await Run.acquireWithFallback(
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
        #expect(cmd.kind == "vitest")
        #expect(cmd.label == "unit suite")
        #expect(cmd.ownerPid == 12_345)
        #expect(cmd.global.json)
        #expect(BudgetHold.usageError(kind: cmd.kind, label: cmd.label, ownerPid: cmd.ownerPid) == nil)
        #expect(
            BudgetHold.usageError(kind: "run", label: "x", ownerPid: 0)
                == WireError(code: .usage, message: "pid must be between 1 and 2147483647, got 0"))

        #expect(
            BudgetHold.formatHumanGrant(BudgetAcquireResult(lane: .fast, leaseId: "lease-9"))
                == "DIRECTA_BUDGET_LEASE=lease-9")
        #expect(Run.resolvedLabel(explicit: "   ", command: ["pnpm", "test"]) == "pnpm test")
        #expect(
            Run.resolvedLabel(explicit: nil, command: [String(repeating: "a", count: 150)])
                == String(repeating: "a", count: 119) + "…")
    }

    @Test func budgetHoldGrantsTheInheritedLeaseIdOrBypass() {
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

    @Test(arguments: HoldInputKind.allCases)
    func budgetHoldWaiterIgnoresBytesAndReleasesOnceTheLastWriterCloses(kind: HoldInputKind) async throws {
        let dir = try TemporaryTree.directory(named: "budget-hold-input")
        let (readFd, writeFd) = try kind.open(in: dir)
        let writerOpen = OSAllocatedUnfairLock(initialState: true)
        let closeWriter = {
            let wasOpen = writerOpen.withLock { isOpen -> Bool in
                defer { isOpen = false }
                return isOpen
            }
            if wasOpen { close(writeFd) }
        }
        defer { closeWriter() }

        let finished = OSAllocatedUnfairLock(initialState: false)
        Task {
            await BudgetHoldWaiter.waitUntilReleased(inputFd: readFd)
            finished.withLock { $0 = true }
        }
        let wrote = Array("keep-open\n".utf8)
        try #require(write(writeFd, wrote, wrote.count) == wrote.count)
        #expect(!(try await eventually(within: .milliseconds(300)) { finished.withLock { $0 } }))

        closeWriter()
        let released = try await eventually(within: .seconds(5)) { finished.withLock { $0 } }
        #expect(released)
        if released { close(readFd) }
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
        let firstCalls = OSAllocatedUnfairLock(initialState: 0)
        input.onClose { firstCalls.withLock { $0 += 1 } }
        try pipe.fileHandleForWriting.close()
        let ended = try await eventually(within: .seconds(5)) { firstCalls.withLock { $0 } == 1 }
        try #require(ended)

        let lateCalls = OSAllocatedUnfairLock(initialState: 0)
        input.onClose { lateCalls.withLock { $0 += 1 } }
        #expect(lateCalls.withLock { $0 } == 1)
        #expect(firstCalls.withLock { $0 } == 1)
    }

    @Test func aGrantThatArrivesBeforeTheInputEndsCannotBeAbandonedAfterwards() async throws {
        let daemon = RestartingDaemon()
        let answer = BudgetAcquireResult(lane: .default, leaseId: "lease-granted")
        let lives = daemon.run(waiting: [], reply: .answer(answer))
        let pipe = Pipe()
        let input = BudgetHoldInput(inputFd: pipe.fileHandleForReading.fileDescriptor)
        let abandoned = OSAllocatedUnfairLock(initialState: 0)
        let params = BudgetAcquireParams(
            checkout: "/tmp/p", holderPid: Int(getpid()), kind: "test", label: "granted", pid: Int(getpid()))

        let outcome = await BudgetHold.acquire(
            params: params, bootstrap: false, socketPath: daemon.path, input: input,
            abandon: { abandoned.withLock { $0 += 1 } },
            note: { _ in })
        guard case .leased(let client, let result) = outcome else {
            Issue.record("expected the grant, got \(outcome)")
            return
        }
        #expect(result == answer)

        try pipe.fileHandleForWriting.close()
        #expect(!(try await eventually(within: .milliseconds(300)) { abandoned.withLock { $0 } > 0 }))

        let laterCalls = OSAllocatedUnfairLock(initialState: 0)
        input.onClose { laterCalls.withLock { $0 += 1 } }
        let ranAtOnce = try await eventually(within: .seconds(5)) { laterCalls.withLock { $0 } == 1 }
        #expect(ranAtOnce)

        await client.close()
        for await _ in lives {}
    }

    @Test func runNamesThisProcessAsBothHolderAndRoot() throws {
        let dir = try TemporaryTree.directory(named: "budget-holder-pid")
        let me = Int(getpid())

        #expect(
            Run.acquireParams(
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

        let outcome = await Run.acquireWithFallback(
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
