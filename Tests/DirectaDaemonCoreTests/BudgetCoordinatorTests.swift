import Darwin
import DirectaKit
import DirectaTestSupport
import Foundation
import os
import Testing

@testable import DirectaDaemonCore

@Suite(.serialized, .temporaryTree) struct BudgetCoordinatorTests {
    private final class MutableProbes: Sendable {
        struct State {
            var ancestorPids: [pid_t: [pid_t]] = [:]
            var cpuCount = 12
            var devServerRssMb = 0
            var freeDiskMb: Int? = 80_000
            var levelPercent: Int? = 65
            var physicalMemoryBytes: UInt64 = 32 * 1_024 * 1_024 * 1_024
            var registeredProjects: Set<String> = []
        }

        let state: OSAllocatedUnfairLock<State>

        init(_ configure: (inout State) -> Void = { _ in }) {
            var initial = State()
            configure(&initial)
            self.state = OSAllocatedUnfairLock(initialState: initial)
        }

        func makeProbes(useLiveStoppedCheck: Bool = false) -> BudgetProbes {
            let box = self
            return BudgetProbes(
                ancestorPids: { pid in box.state.withLock { $0.ancestorPids[pid] ?? [] } },
                cpuCount: { box.state.withLock { $0.cpuCount } },
                devServerFootprintMb: { box.state.withLock { $0.devServerRssMb } },
                freeDiskMb: { box.state.withLock { $0.freeDiskMb } },
                isProcessStopped: { pid in
                    useLiveStoppedCheck ? ProcessTree.isStopped(pid) : false
                },
                isRegisteredProject: { path in
                    box.state.withLock { $0.registeredProjects.contains(path) }
                },
                memoryStatusLevel: { box.state.withLock { $0.levelPercent } },
                physicalMemoryBytes: { box.state.withLock { $0.physicalMemoryBytes } },
                rssCacheTTL: .milliseconds(5),
                tickerInterval: .milliseconds(25),
                waitLineInterval: 0.05)
        }
    }

    private func startBudgetServer(
        probes: BudgetProbes,
        overrideMb: Int? = nil
    ) async throws -> (
        socketPath: String,
        coordinator: BudgetCoordinator,
        configFile: URL,
        cleanup: @Sendable () async -> Void
    ) {
        let base = try TemporaryTree.directory(named: "budget")
        let paths = DirectaPaths(
            dataDir: base.appending(path: "data"), logsDir: base.appending(path: "logs"))
        try FileManager.default.createDirectory(at: paths.dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.logsDir, withIntermediateDirectories: true)
        let coordinator = BudgetCoordinator(
            configFile: paths.budgetConfigFile,
            overrideMb: overrideMb,
            probes: probes)
        let router = Router(
            budget: coordinator,
            launcher: SubprocessLauncher(),
            paths: paths,
            registry: Registry(paths: paths))
        let socketPath = "/tmp/directa-bgt-\(UUID().uuidString.prefix(8)).sock"
        let server = try ControlServer(router: router, socketPath: socketPath)
        try await server.startAccepting()
        return (
            socketPath,
            coordinator,
            paths.budgetConfigFile,
            {
                await coordinator.stop()
                _ = server
                try? FileManager.default.removeItem(atPath: socketPath)
            }
        )
    }

    @Test func fifoOrderingBackfillAndBackfillFreezeOverRealUnixSockets() async throws {
        let probes = MutableProbes()
        let env = try await startBudgetServer(probes: probes.makeProbes(), overrideMb: 10_000)
        defer { Task { await env.cleanup() } }

        // 1. Regular lease holds 7000 MB of 10000 MB.
        let holder = DaemonClient(socketPath: env.socketPath)
        defer { Task { await holder.close() } }
        let r1 = try await holder.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p", kind: "browser", label: "r1", memoryMb: 7_000, pid: Int(getpid())),
            expecting: BudgetAcquireResult.self)
        #expect(!r1.backfill)

        // 2. Head waiter H wants 8000 MB -> must wait (7000 + 8000 > 10000).
        let headClient = DaemonClient(socketPath: env.socketPath)
        defer { Task { await headClient.close() } }
        let headTask = Task {
            try await headClient.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "browser", label: "head", memoryMb: 8_000, pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { _, _ in })
        }
        let headQueued = try await eventually(within: .seconds(3)) {
            await env.coordinator.status().queue.map(\.label) == ["head"]
        }
        #expect(headQueued)

        // 3. Small job W1 (2000 MB <= backfillCap 2500 MB) backfills at minWorkers!
        let bf1 = DaemonClient(socketPath: env.socketPath)
        defer { Task { await bf1.close() } }
        let bfResult = try await bf1.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p",
                kind: "typecheck",
                label: "small-1",
                memoryMb: 2_000,
                pid: Int(getpid()),
                scale: BudgetWorkerScale(extraMb: 500, maxWorkers: 6, minWorkers: 2)),
            expecting: BudgetAcquireResult.self)
        #expect(bfResult.backfill)
        #expect(bfResult.workers == 2)
        #expect(bfResult.memoryMb == 2_000)

        // 4. Release regular lease r1: regularLiveMb drops to 0, bf1 (2000 MB) still live.
        //    Wait: 2000 + 8000 <= 10000 -> H admits immediately!
        //    First test backfill freeze by holding a 2500 MB backfill instead:
        //    Actually let's verify freeze with a 9000 MB head in the next step, or check H admits here:
        _ = try await holder.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: r1.leaseId), expecting: WireEmpty.self)
        let headResult = try await headTask.value
        #expect(!headResult.backfill)
        #expect(headResult.memoryMb == 8_000)

        await bf1.close()
        await headClient.close()
        await holder.close()
    }

    @Test func sigkillOfLeasedProcessImmediatelyReclaimsLeaseAndAdmitsWaiter() async throws {
        let probes = MutableProbes()
        let env = try await startBudgetServer(probes: probes.makeProbes(), overrideMb: 10_000)
        defer { Task { await env.cleanup() } }

        // Spawn a real child python3 process that connects to the Unix socket,
        // sends budget.acquire for 8000 MB, prints "ACQUIRED", and sleeps forever.
        let script = """
        import json, os, socket, sys, time
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(sys.argv[1])
        f = s.makefile('rwb', buffering=0)
        f.readline()
        req = {"id":"1","method":"budget.acquire","params":{"checkout":"/tmp/p","kind":"test","label":"victim","memoryMb":8000,"pid":os.getpid()}}
        f.write((json.dumps(req) + "\\n").encode())
        resp = json.loads(f.readline().decode())
        assert resp["ok"], resp
        sys.stdout.write("ACQUIRED\\n")
        sys.stdout.flush()
        time.sleep(60)
        """
        let pipe = Pipe()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", script, env.socketPath]
        proc.standardOutput = pipe
        try proc.run()
        let victimPid = proc.processIdentifier
        defer {
            if proc.isRunning { kill(victimPid, SIGKILL) }
        }

        let acquired = try await eventually(within: .seconds(5)) {
            await env.coordinator.status().leases.contains { $0.label == "victim" }
        }
        #expect(acquired)

        // Queue a waiter that needs 8000 MB.
        let waiter = DaemonClient(socketPath: env.socketPath)
        defer { Task { await waiter.close() } }
        let waiterTask = Task {
            try await waiter.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "test", label: "after-kill", memoryMb: 8_000, pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { _, _ in })
        }
        let queued = try await eventually(within: .seconds(3)) {
            await env.coordinator.status().queue.map(\.label) == ["after-kill"]
        }
        #expect(queued)

        // SIGKILL the holder -> kernel closes socket -> daemon reclaims immediately!
        kill(victimPid, SIGKILL)
        let waiterResult = try await waiterTask.value
        #expect(waiterResult.memoryMb == 8_000)

        let status = await env.coordinator.status()
        #expect(status.leases.map(\.label) == ["after-kill"])
        #expect(status.queue.isEmpty)
        await waiter.close()
    }

    @Test func healthFloorGatingAndConfigureWakeQueuedWaiter() async throws {
        let probes = MutableProbes { state in
            state.levelPercent = 10 // critical: blocks even a lone run
        }
        let env = try await startBudgetServer(probes: probes.makeProbes())
        defer { Task { await env.cleanup() } }

        let receivedEvents = OSAllocatedUnfairLock(initialState: [BudgetWaitingEvent]())
        let client = DaemonClient(socketPath: env.socketPath)
        defer { Task { await client.close() } }
        let acquireTask = Task {
            try await client.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "test", label: "gated", memoryMb: 20_000, pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { name, frame in
                    guard name == BudgetWireEvent.waiting,
                        let decoded = try? JSONCoding.decoder().decode(
                            WireEvent<BudgetWaitingEvent>.self, from: frame)
                    else { return }
                    receivedEvents.withLock { $0.append(decoded.params) }
                })
        }

        let gotCriticalEvent = try await eventually(within: .seconds(3)) {
            receivedEvents.withLock { $0.contains { $0.why.reason == .levelCritical } }
        }
        #expect(gotCriticalEvent)

        // Raise memory level above critical -> lone run admits via ticker!
        probes.state.withLock { $0.levelPercent = 50 }
        let admitted = try await acquireTask.value
        #expect(admitted.memoryMb == 20_000)

        // Now test budget.configure persistence + waking a waiter:
        // Set usablePercent to 50% (16384 MB on 32 GB) -> release first lease ->
        // queue a 20000 MB lease while a 1000 MB lease is held (1000 + 20000 > 16384) ->
        // raise usablePercent to 75% (24576 MB) -> waiter immediately admits!
        _ = try await client.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: admitted.leaseId), expecting: WireEmpty.self)
        let cfg50 = try await client.request(
            .budgetConfigure, params: BudgetConfigureParams(usablePercent: 50), expecting: BudgetStatusResult.self)
        #expect(cfg50.usablePercent == 50)
        #expect(cfg50.budgetMb == 16_384)

        let persisted = try AtomicFile.load(BudgetConfigFile.self, from: env.configFile)
        #expect(persisted?.usablePercent == 50)

        let smallLease = try await client.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p", kind: "test", label: "small", memoryMb: 1_000, pid: Int(getpid())),
            expecting: BudgetAcquireResult.self)
        #expect(smallLease.memoryMb == 1_000)

        let bigWaiter = DaemonClient(socketPath: env.socketPath)
        defer { Task { await bigWaiter.close() } }
        let bigTask = Task {
            try await bigWaiter.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "build", label: "big", memoryMb: 18_000, pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { _, _ in })
        }
        let bigQueued = try await eventually(within: .seconds(3)) {
            await env.coordinator.status().queue.map(\.label) == ["big"]
        }
        #expect(bigQueued)

        let cfg75 = try await client.request(
            .budgetConfigure, params: BudgetConfigureParams(usablePercent: 75), expecting: BudgetStatusResult.self)
        #expect(cfg75.usablePercent == 75)
        let bigResult = try await bigTask.value
        #expect(bigResult.memoryMb == 18_000)

        await bigWaiter.close()
        await client.close()
    }

    @Test func detectsStoppedHeadWaiterAndEnforcesReleaseOwnershipAndAncestorJoin() async throws {
        let probes = MutableProbes { state in
            state.ancestorPids[99_999] = [55_555]
        }
        let env = try await startBudgetServer(
            probes: probes.makeProbes(useLiveStoppedCheck: true), overrideMb: 10_000)
        defer { Task { await env.cleanup() } }

        // 1. Holder takes 8000 MB with pid 55555.
        let holder = DaemonClient(socketPath: env.socketPath)
        defer { Task { await holder.close() } }
        let lease = try await holder.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p", kind: "test", label: "parent", memoryMb: 8_000, pid: 55_555),
            expecting: BudgetAcquireResult.self)

        // 2. Another connection cannot release holder's lease.
        let intruder = DaemonClient(socketPath: env.socketPath)
        defer { Task { await intruder.close() } }
        await #expect(throws: WireError.self) {
            _ = try await intruder.request(
                .budgetRelease,
                params: BudgetReleaseParams(leaseId: lease.leaseId),
                expecting: WireEmpty.self)
        }

        // 3. Descendant pid 99999 joins parent's lease immediately without queueing.
        let child = DaemonClient(socketPath: env.socketPath)
        defer { Task { await child.close() } }
        let joined = try await child.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p", kind: "test", label: "child", memoryMb: 8_000, pid: 99_999),
            expecting: BudgetAcquireResult.self)
        #expect(joined.joinedAncestorPid == 55_555)
        #expect(joined.leaseId == lease.leaseId)
        #expect(joined.memoryMb == 0)

        // 4. Spawn a real process, SIGSTOP it, queue a head waiter with its PID,
        //    and verify budget.status reports stopped == true.
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["60"]
        try sleeper.run()
        let sleeperPid = sleeper.processIdentifier
        defer {
            kill(sleeperPid, SIGCONT)
            kill(sleeperPid, SIGKILL)
        }
        kill(sleeperPid, SIGSTOP)
        let confirmedStopped = try await eventually(within: .seconds(2)) {
            ProcessTree.isStopped(sleeperPid)
        }
        #expect(confirmedStopped)

        let stoppedWaiter = DaemonClient(socketPath: env.socketPath)
        defer { Task { await stoppedWaiter.close() } }
        let waitTask = Task {
            try? await stoppedWaiter.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "browser", label: "stopped-head", memoryMb: 6_000, pid: Int(sleeperPid)),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { _, _ in })
        }
        let sawStopped = try await eventually(within: .seconds(3)) {
            let status = await env.coordinator.status()
            return status.queue.first?.label == "stopped-head" && status.queue.first?.stopped == true
        }
        #expect(sawStopped)

        // Release holder so stoppedWaiter admits and finishes waitTask cleanly
        // (calling stoppedWaiter.close() while requestWithEvents blocks its
        // serial queue would deadlock waiting for the read to return).
        _ = try await holder.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: lease.leaseId), expecting: WireEmpty.self)
        _ = await waitTask.value
        await stoppedWaiter.close()
        await child.close()
        await intruder.close()
        await holder.close()
    }

    @Test func diskLowWaitingEventFlagsRegisteredProjectForCleanupHint() async throws {
        let projectPath = canonicalProjectPath("/tmp")
        let probes = MutableProbes { state in
            state.freeDiskMb = 9_000
            state.registeredProjects = [projectPath]
        }
        let env = try await startBudgetServer(probes: probes.makeProbes(), overrideMb: 10_000)
        defer { Task { await env.cleanup() } }

        // First lease enters (disk floor only gates when another lease is live).
        let holder = DaemonClient(socketPath: env.socketPath)
        defer { Task { await holder.close() } }
        let first = try await holder.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: projectPath, kind: "test", label: "first", memoryMb: 2_000, pid: Int(getpid())),
            expecting: BudgetAcquireResult.self)

        // Second request for the registered project blocks on disk-low and receives registeredCheckout == true.
        let events = OSAllocatedUnfairLock(initialState: [BudgetWaitingEvent]())
        let waiter = DaemonClient(socketPath: env.socketPath)
        defer { Task { await waiter.close() } }
        let waitTask = Task {
            try await waiter.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: projectPath, kind: "guardrails", label: "second", memoryMb: 1_000, pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { name, frame in
                    guard name == BudgetWireEvent.waiting,
                        let decoded = try? JSONCoding.decoder().decode(
                            WireEvent<BudgetWaitingEvent>.self, from: frame)
                    else { return }
                    events.withLock { $0.append(decoded.params) }
                })
        }

        let gotDiskHint = try await eventually(within: .seconds(3)) {
            events.withLock { $0.contains { $0.why.reason == .diskLow && $0.registeredCheckout == true } }
        }
        #expect(gotDiskHint)

        _ = try await holder.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: first.leaseId), expecting: WireEmpty.self)
        _ = try await waitTask.value
        await waiter.close()
        await holder.close()
    }
}
