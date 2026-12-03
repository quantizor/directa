import ArgumentParser
import DirectaKit
import DirectaTestSupport
import Foundation
import os
import Testing

@testable import directa

@Suite(.serialized, .temporaryTree) struct BudgetCommandTests {
    @Test func parsesBudgetRunOptionsAndVerbatimCommandAfterTerminator() throws {
        let cmd = try BudgetRun.parse([
            "--mb", "6000",
            "--kind", "test",
            "--label", "unit suite",
            "--checkout", "/tmp/proj",
            "--priority", "fast",
            "--workers-min", "2",
            "--workers-max", "6",
            "--extra-mb", "1200",
            "--",
            "pnpm", "test", "--", "--reporter=dot",
        ])
        #expect(cmd.memoryMb == 6_000)
        #expect(cmd.kind == "test")
        #expect(cmd.label == "unit suite")
        #expect(cmd.checkout == "/tmp/proj")
        #expect(cmd.priority == .fast)
        #expect(cmd.priority.wireValue == .fast)
        #expect(cmd.workersMin == 2)
        #expect(cmd.workersMax == 6)
        #expect(cmd.extraMb == 1_200)
        #expect(cmd.command == ["pnpm", "test", "--", "--reporter=dot"])
        #expect(
            BudgetRun.usageError(
                memoryMb: cmd.memoryMb,
                kind: cmd.kind,
                label: cmd.label,
                workersMin: cmd.workersMin,
                workersMax: cmd.workersMax,
                extraMb: cmd.extraMb,
                command: cmd.command) == nil)
    }

    @Test func rejectsPartialWorkerGroupInvalidMbAndMissingCommand() throws {
        let partial = try #require(
            BudgetRun.usageError(
                memoryMb: 2_000, kind: "run", label: nil,
                workersMin: 2, workersMax: 6, extraMb: nil,
                command: ["true"]))
        #expect(partial.code == .usage)

        let zeroMb = try #require(
            BudgetRun.usageError(
                memoryMb: 0, kind: "run", label: nil,
                workersMin: nil, workersMax: nil, extraMb: nil,
                command: ["true"]))
        #expect(zeroMb.code == .usage)

        let emptyCmd = try #require(
            BudgetRun.usageError(
                memoryMb: 1_000, kind: "run", label: nil,
                workersMin: nil, workersMax: nil, extraMb: nil,
                command: []))
        #expect(emptyCmd.code == .usage)
    }

    @Test func budgetSetValidatesPercentAndResetFlags() throws {
        #expect(BudgetSet.usageError(percent: 60, reset: false) == nil)
        #expect(BudgetSet.usageError(percent: nil, reset: true) == nil)
        #expect(BudgetSet.usageError(percent: 60, reset: true)?.code == .usage)
        #expect(BudgetSet.usageError(percent: nil, reset: false)?.code == .usage)
        #expect(BudgetSet.usageError(percent: 5, reset: false)?.code == .usage)
        #expect(BudgetSet.usageError(percent: 99, reset: false)?.code == .usage)
    }

    @Test func acquireWithFallbackReturnsGracefulFallbackWhenDaemonUnreachable() async throws {
        let dir = try TemporaryTree.directory(named: "budget-fallback")
        let missingSocket = dir.appending(path: "missing.sock").path
        let params = BudgetAcquireParams(
            checkout: dir.path, kind: "test", label: "echo hi", memoryMb: 1_000, pid: Int(getpid()))
        let outcome = await BudgetRun.acquireWithFallback(
            params: params, bootstrap: false, socketPath: missingSocket, note: { _ in })
        switch outcome {
        case .fallback(let message):
            #expect(message.contains("daemon unreachable"))
            #expect(message.contains("running without a budget lease"))
        case .leased:
            Issue.record("expected fallback when daemon socket does not exist")
        }
    }

    @Test func childRunnerPreservesExitCodeAndEnvironment() async throws {
        let dir = try TemporaryTree.directory(named: "budget-child")
        let marker = dir.appending(path: "env.txt")
        let env = [
            "DIRECTA_BUDGET_LEASE": "lease-123",
            "DIRECTA_BUDGET_WORKERS": "4",
            "PATH": "/usr/bin:/bin",
        ]
        let code = await BudgetChildRunner.run(
            ["/bin/sh", "-c", "printf '%s:%s' \"$DIRECTA_BUDGET_LEASE\" \"$DIRECTA_BUDGET_WORKERS\" > \"\(marker.path)\"; exit 7"],
            cwd: dir.path,
            environment: env)
        #expect(code == 7)
        let written = try String(contentsOf: marker, encoding: .utf8)
        #expect(written == "lease-123:4")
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
        // Normal exit 42 -> (42 << 8)
        #expect(BudgetChildRunner.decodeWaitStatus(42 << 8) == 42)
        // Terminated by SIGKILL (9) -> 128 + 9 = 137
        #expect(BudgetChildRunner.decodeWaitStatus(SIGKILL) == 137)
    }

    @Test func budgetHoldParsesOptionsFormatsGrantAndReleasesOnInputEOF() async throws {
        let cmd = try BudgetHold.parse([
            "--mb", "4096",
            "--kind", "vitest",
            "--label", "unit suite",
            "--pid", "12345",
            "--priority", "normal",
            "--workers-min", "2",
            "--workers-max", "6",
            "--extra-mb", "800",
            "--json",
        ])
        #expect(cmd.memoryMb == 4_096)
        #expect(cmd.kind == "vitest")
        #expect(cmd.label == "unit suite")
        #expect(cmd.ownerPid == 12_345)
        #expect(cmd.priority == .normal)
        #expect(cmd.priority.wireValue == .normal)
        #expect(BudgetPriorityOption.auto.wireValue == nil)
        #expect(cmd.global.json)
        #expect(
            BudgetHold.usageError(
                memoryMb: cmd.memoryMb,
                kind: cmd.kind,
                label: cmd.label,
                ownerPid: cmd.ownerPid,
                workersMin: cmd.workersMin,
                workersMax: cmd.workersMax,
                extraMb: cmd.extraMb) == nil)
        #expect(
            BudgetHold.usageError(
                memoryMb: 1_000, kind: "run", label: "x", ownerPid: 0,
                workersMin: nil, workersMax: nil, extraMb: nil)?.code == .usage)

        let grant = BudgetAcquireResult(
            backfill: false, budgetMb: 24_576, leaseId: "lease-9", memoryMb: 4_096, workers: 4)
        #expect(
            BudgetHold.formatHumanGrant(grant)
                == "DIRECTA_BUDGET_LEASE=lease-9\nDIRECTA_BUDGET_WORKERS=4")
        #expect(
            BudgetHold.formatHumanGrant(
                BudgetAcquireResult(backfill: false, budgetMb: 24_576, leaseId: "lease-9", memoryMb: 4_096)
            ) == "DIRECTA_BUDGET_LEASE=lease-9")
        #expect(
            BudgetHold.fallbackWorkers(
                inherited: ["DIRECTA_BUDGET_WORKERS": "6"],
                scale: BudgetWorkerScale(extraMb: 500, maxWorkers: 6, minWorkers: 2)) == 6)
        #expect(BudgetRun.resolvedLabel(explicit: "   ", command: ["pnpm", "test"]) == "pnpm test")
        #expect(BudgetRun.resolvedLabel(explicit: nil, command: [String(repeating: "a", count: 150)]).count == 120)

        // Prove BudgetHoldWaiter ignores non-EOF bytes and only releases once the input pipe closes.
        let pipe = Pipe()
        let readFd = pipe.fileHandleForReading.fileDescriptor
        let writeHandle = pipe.fileHandleForWriting
        let finished = OSAllocatedUnfairLock(initialState: false)
        let holdTask = Task {
            await BudgetHoldWaiter.waitUntilReleased(inputFd: readFd)
            finished.withLock { $0 = true }
        }
        try writeHandle.write(contentsOf: Data("keep-open\n".utf8))
        let releasedEarly = try await eventually(within: .milliseconds(80)) {
            finished.withLock { $0 }
        }
        #expect(!releasedEarly)
        try writeHandle.close()
        await holdTask.value
        #expect(finished.withLock { $0 })
    }

    @Test func budgetRunAndHoldNameThisProcessAsTheHolder() throws {
        let dir = try TemporaryTree.directory(named: "budget-holder-pid")
        let me = Int(getpid())
        let scale = BudgetWorkerScale(extraMb: 500, maxWorkers: 6, minWorkers: 2)

        #expect(
            BudgetRun.acquireParams(
                checkout: dir.path, command: ["echo", "hi"], kind: "test", label: nil, memoryMb: 2_000,
                scale: scale)
                == BudgetAcquireParams(
                    checkout: canonicalProjectPath(dir.path), holderPid: me, kind: "test", label: "echo hi",
                    memoryMb: 2_000, pid: me, scale: scale))
        #expect(
            BudgetHold.acquireParams(
                checkout: dir.path, kind: "vitest", label: "hold", memoryMb: 2_000, ownerPid: 99_999, scale: nil)
                == BudgetAcquireParams(
                    checkout: canonicalProjectPath(dir.path), holderPid: me, kind: "vitest", label: "hold",
                    memoryMb: 2_000, pid: 99_999))
        #expect(
            BudgetHold.acquireParams(
                checkout: dir.path, kind: "vitest", label: "hold", memoryMb: 2_000, ownerPid: nil, scale: nil)
                == BudgetAcquireParams(
                    checkout: canonicalProjectPath(dir.path), holderPid: me, kind: "vitest", label: "hold",
                    memoryMb: 2_000, pid: me))
    }

    /** A queued client survives two daemon restarts that land further apart
        than the reconnect budget: the `budget.waiting` event on the reconnected
        socket starts the next outage's budget afresh. Each outage itself is
        shorter than the budget. */
    @Test func aQueuedClientSurvivesTwoRestartsFurtherApartThanTheReconnectBudget() async throws {
        let daemon = RestartingDaemon()
        let params = BudgetAcquireParams(
            checkout: "/tmp/p", holderPid: Int(getpid()), kind: "test", label: "queued", memoryMb: 1_000,
            pid: Int(getpid()))
        let answer = BudgetAcquireResult(
            backfill: false, budgetMb: 10_000, leaseId: "lease-after-restarts", memoryMb: 1_000)
        let lives = daemon.run(
            waiting: [
                RestartingDaemon.Life(downSeconds: 0.3, lingerSeconds: 0.1),
                RestartingDaemon.Life(downSeconds: 0.3, lingerSeconds: 1.5),
            ],
            answer: answer)
        let notes = OSAllocatedUnfairLock(initialState: 0)

        let outcome = await BudgetRun.acquireWithFallback(
            params: params, bootstrap: false, socketPath: daemon.path, reconnectBudgetSeconds: 1,
            note: { _ in notes.withLock { $0 += 1 } })

        switch outcome {
        case .leased(let client, let result):
            #expect(result == answer)
            await client.close()
        case .fallback(let reason):
            Issue.record("expected the lease after both restarts, fell back: \(reason)")
        }
        for await _ in lives {}
        #expect(daemon.received.withLock { $0 } == [params, params, params])
        #expect(notes.withLock { $0 } == 2)
    }
}

/** A daemon that dies and comes back. Each waiting life binds the socket
    path, accepts one connection, sends hello, reads the `budget.acquire`
    request, sends one `budget.waiting` event, holds the connection for
    `lingerSeconds`, then goes away (listener, path, and connection) for
    `downSeconds`, so a reconnect finds nothing to connect to. The last life
    answers the request and stays until the client closes. Runs on its own
    thread, since accept and read block. */
private final class RestartingDaemon: Sendable {
    struct Life: Sendable {
        let downSeconds: Double
        let lingerSeconds: Double
    }

    let path = "/tmp/directa-bc-\(UUID().uuidString.prefix(8)).sock"
    let received = OSAllocatedUnfairLock(initialState: [BudgetAcquireParams]())

    deinit {
        unlink(path)
    }

    func run(waiting: [Life], answer: BudgetAcquireResult) -> AsyncStream<Void> {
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
                            leases: [], memoryMb: 1_000, now: Date(), why: BudgetWaitReason(reason: .turn))),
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
            Self.send(WireResponse(id: id, ok: true, result: answer), to: connection)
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
