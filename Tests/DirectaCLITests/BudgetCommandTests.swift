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
            "--workers-min", "2",
            "--workers-max", "6",
            "--extra-mb", "800",
            "--json",
        ])
        #expect(cmd.memoryMb == 4_096)
        #expect(cmd.kind == "vitest")
        #expect(cmd.label == "unit suite")
        #expect(cmd.ownerPid == 12_345)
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
}
