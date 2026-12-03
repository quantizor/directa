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
            /** nil reads the real clock, which the wait-line cadence needs. */
            var now: Date?
            var physicalMemoryBytes: UInt64 = 32 * 1_024 * 1_024 * 1_024
            var registeredProjects: Set<String> = []
        }

        let state: OSAllocatedUnfairLock<State>

        init(_ configure: (inout State) -> Void = { _ in }) {
            var initial = State()
            configure(&initial)
            self.state = OSAllocatedUnfairLock(initialState: initial)
        }

        func makeProbes(
            processIdentity: @escaping @Sendable (pid_t) -> ProcessIdentity? = { ProcessTree.identity(of: $0) },
            useLiveStoppedCheck: Bool = false
        ) -> BudgetProbes {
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
                now: { box.state.withLock { $0.now } ?? Date() },
                physicalMemoryBytes: { box.state.withLock { $0.physicalMemoryBytes } },
                processIdentity: processIdentity,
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
        leasesFile: URL,
        cleanup: @Sendable () async -> Void
    ) {
        let base = try TemporaryTree.directory(named: "budget")
        let paths = DirectaPaths(
            dataDir: base.appending(path: "data"), logsDir: base.appending(path: "logs"))
        try FileManager.default.createDirectory(at: paths.dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.logsDir, withIntermediateDirectories: true)
        let coordinator = BudgetCoordinator(
            configFile: paths.budgetConfigFile,
            leasesFile: paths.budgetLeasesFile,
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
            paths.budgetLeasesFile,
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

        // 3. Small job W1 (2500 MB == backfillCap 2500 MB) backfills at minWorkers!
        let bf1 = DaemonClient(socketPath: env.socketPath)
        defer { Task { await bf1.close() } }
        let bfResult = try await bf1.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p",
                kind: "typecheck",
                label: "small-1",
                memoryMb: 2_500,
                pid: Int(getpid()),
                scale: BudgetWorkerScale(extraMb: 500, maxWorkers: 6, minWorkers: 2)),
            expecting: BudgetAcquireResult.self)
        #expect(bfResult.backfill)
        #expect(bfResult.workers == 2)
        #expect(bfResult.memoryMb == 2_500)

        // 4. Release regular lease r1: regularLiveMb drops to 0 while bf1 (2500 MB) is still live.
        //    2500 + 8000 = 10500 > 10000 so H must still wait. Up to maxFastBypasses (4) small jobs
        //    may jump ahead of H; the 5th small job MUST freeze behind H so H never starves.
        _ = try await holder.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: r1.leaseId), expecting: WireEmpty.self)
        var bypassClients: [DaemonClient] = []
        var bypassLeaseIds: [String] = []
        defer {
            let toClose = bypassClients
            Task {
                for client in toClose { await client.close() }
            }
        }
        for i in 1...BudgetPolicy.maxFastBypasses {
            let client = DaemonClient(socketPath: env.socketPath)
            bypassClients.append(client)
            let granted = try await client.request(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "typecheck", label: "jump-\(i)", memoryMb: 500, pid: Int(getpid())),
                expecting: BudgetAcquireResult.self)
            #expect(granted.backfill)
            bypassLeaseIds.append(granted.leaseId)
        }

        let frozen = DaemonClient(socketPath: env.socketPath)
        defer { Task { await frozen.close() } }
        let frozenTask = Task {
            try await frozen.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "typecheck", label: "small-frozen", memoryMb: 500, pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { _, _ in })
        }
        let frozenQueuedBehindHead = try await eventually(within: .seconds(3)) {
            await env.coordinator.status().queue.map(\.label) == ["head", "small-frozen"]
        }
        #expect(frozenQueuedBehindHead)

        // 5. Release bf1 and the 4 jump leases -> protected head admits first, and small-frozen (500 MB) fits beside it.
        for (client, leaseId) in zip(bypassClients, bypassLeaseIds) {
            _ = try await client.request(
                .budgetRelease, params: BudgetReleaseParams(leaseId: leaseId), expecting: WireEmpty.self)
        }
        _ = try await bf1.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: bfResult.leaseId), expecting: WireEmpty.self)
        let headResult = try await headTask.value
        #expect(!headResult.backfill)
        #expect(headResult.memoryMb == 8_000)
        let frozenResult = try await frozenTask.value
        #expect(!frozenResult.backfill)

        for client in bypassClients {
            await client.close()
        }
        await frozen.close()
        await bf1.close()
        await headClient.close()
        await holder.close()
    }

    @Test func smallJobBurstsAboveFullBudgetWhileHealthyAndExplicitNormalWaits() async throws {
        let probes = MutableProbes()
        let env = try await startBudgetServer(probes: probes.makeProbes(), overrideMb: 10_000)
        defer { Task { await env.cleanup() } }

        // Large lease consumes 100% of the 10000 MB budget.
        let large = DaemonClient(socketPath: env.socketPath)
        defer { Task { await large.close() } }
        let largeGrant = try await large.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p", kind: "browser", label: "e2e", memoryMb: 10_000, pid: Int(getpid())),
            expecting: BudgetAcquireResult.self)
        #expect(!largeGrant.backfill)

        // Small job (1000 MB <= smallCap 2500 MB) bursts right through while probes are healthy.
        let small = DaemonClient(socketPath: env.socketPath)
        defer { Task { await small.close() } }
        let smallGrant = try await small.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p", kind: "typecheck", label: "tsc", memoryMb: 1_000, pid: Int(getpid())),
            expecting: BudgetAcquireResult.self)
        #expect(smallGrant.backfill)
        #expect(smallGrant.memoryMb == 1_000)

        // Same-sized job explicitly marked --priority normal must wait instead of bursting.
        let demoted = DaemonClient(socketPath: env.socketPath)
        defer { Task { await demoted.close() } }
        let demotedTask = Task {
            try await demoted.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p",
                    kind: "bench",
                    label: "long-small",
                    memoryMb: 1_000,
                    pid: Int(getpid()),
                    priority: .normal),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { _, _ in })
        }
        let demotedQueued = try await eventually(within: .seconds(3)) {
            let queue = await env.coordinator.status().queue
            return queue.map(\.label) == ["long-small"] && queue.first?.priority == .normal
        }
        #expect(demotedQueued)

        _ = try await small.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: smallGrant.leaseId), expecting: WireEmpty.self)
        _ = try await large.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: largeGrant.leaseId), expecting: WireEmpty.self)
        let demotedGrant = try await demotedTask.value
        #expect(!demotedGrant.backfill)

        await demoted.close()
        await small.close()
        await large.close()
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

    @Test func sigkillOfQueuedHeadWaiterRemovesItAndPromotesNextWaiter() async throws {
        let probes = MutableProbes()
        let env = try await startBudgetServer(probes: probes.makeProbes(), overrideMb: 10_000)
        defer { Task { await env.cleanup() } }

        // Hold 5000 MB so an 8000 MB head waiter blocks, while a 4000 MB second waiter would fit if head vanishes.
        let holder = DaemonClient(socketPath: env.socketPath)
        defer { Task { await holder.close() } }
        let held = try await holder.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p", kind: "test", label: "holder", memoryMb: 5_000, pid: Int(getpid())),
            expecting: BudgetAcquireResult.self)

        let script = """
        import json, os, socket, sys, time
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(sys.argv[1])
        f = s.makefile('rwb', buffering=0)
        f.readline()
        req = {"id":"1","method":"budget.acquire","params":{"checkout":"/tmp/p","kind":"browser","label":"queued-victim","memoryMb":8000,"pid":os.getpid()}}
        f.write((json.dumps(req) + "\\n").encode())
        time.sleep(60)
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", script, env.socketPath]
        try proc.run()
        let victimPid = proc.processIdentifier
        defer {
            if proc.isRunning { kill(victimPid, SIGKILL) }
        }

        let victimQueued = try await eventually(within: .seconds(5)) {
            await env.coordinator.status().queue.map(\.label) == ["queued-victim"]
        }
        #expect(victimQueued)

        // Waiter #2 wants 4000 MB (> backfillCap 2500 MB, so it must wait behind queued-victim).
        let waiter2 = DaemonClient(socketPath: env.socketPath)
        defer { Task { await waiter2.close() } }
        let waiter2Task = Task {
            try await waiter2.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "test", label: "second", memoryMb: 4_000, pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { _, _ in })
        }
        let bothQueued = try await eventually(within: .seconds(3)) {
            await env.coordinator.status().queue.map(\.label) == ["queued-victim", "second"]
        }
        #expect(bothQueued)

        // SIGKILL the queued head waiter -> immediately removed -> waiter2 promotes and admits (5000 + 4000 <= 10000)!
        kill(victimPid, SIGKILL)
        let admitted2 = try await waiter2Task.value
        #expect(!admitted2.backfill)
        #expect(admitted2.memoryMb == 4_000)

        let status = await env.coordinator.status()
        #expect(status.queue.isEmpty)
        #expect(Set(status.leases.map(\.label)) == ["holder", "second"])

        // Idempotent release + invalid configure refusal + reload persistence + reset to 75%.
        _ = try await holder.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: held.leaseId), expecting: WireEmpty.self)
        _ = try await holder.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: held.leaseId), expecting: WireEmpty.self)
        await #expect(throws: WireError.self) {
            _ = try await holder.request(
                .budgetConfigure, params: BudgetConfigureParams(usablePercent: 5), expecting: BudgetStatusResult.self)
        }
        _ = try await holder.request(
            .budgetConfigure, params: BudgetConfigureParams(usablePercent: 55), expecting: BudgetStatusResult.self)
        let reloaded = BudgetCoordinator(
            configFile: env.configFile, leasesFile: env.leasesFile, probes: probes.makeProbes())
        #expect(await reloaded.status().usablePercent == 55)
        await reloaded.stop()
        let resetStatus = try await holder.request(
            .budgetConfigure, params: BudgetConfigureParams(usablePercent: nil), expecting: BudgetStatusResult.self)
        #expect(resetStatus.usablePercent == 75)

        await waiter2.close()
        await holder.close()
    }

    @Test func liveDarwinProbesAndProcessTreeHelpersReturnValidReadings() {
        let selfPid = getpid()
        let ancestors = ProcessTree.ancestorPids(of: selfPid)
        #expect(ancestors.first == getppid())
        #expect(ProcessTree.ancestorPids(of: 1).isEmpty)
        #expect(ProcessTree.ancestorPids(of: selfPid, maxDepth: 1).count <= 1)
        #expect(ProcessTree.descendantAndSessionPids(of: [selfPid]).contains(selfPid))
        #expect(BudgetProbes.readFreeDiskMb(at: "/tmp") != nil)
        #expect(BudgetProbes.readFreeDiskMb(at: "/nonexistent-directa-path-check") == nil)
        #expect(BudgetProbes.sampleFootprintMb(roots: [selfPid]) > 0)
        if let level = BudgetProbes.readMemoryStatusLevel() {
            #expect((0...100).contains(level))
        }
    }

    // MARK: - Persisted leases

    /** A wall-clock instant with whole milliseconds, so a lease's `startedAt`
        survives the file's millisecond timestamps unchanged. */
    private static let fixedNow = Date(timeIntervalSince1970: 1_752_868_000)

    /** A coordinator over `budget.json` and `budget-leases.json` in `dir`,
        driven directly rather than over a socket. */
    private func directCoordinator(in dir: URL, probes: BudgetProbes) -> BudgetCoordinator {
        BudgetCoordinator(
            configFile: dir.appending(path: "budget.json"),
            leasesFile: leasesFile(in: dir),
            overrideMb: 10_000,
            probes: probes)
    }

    private func leasesFile(in dir: URL) -> URL {
        dir.appending(path: "budget-leases.json")
    }

    private func onDisk(_ dir: URL) throws -> BudgetLeasesFile? {
        try AtomicFile.load(BudgetLeasesFile.self, from: leasesFile(in: dir))
    }

    private func seed(_ rows: [PersistedBudgetLease], in dir: URL) throws {
        try AtomicFile.write(
            JSONCoding.fileEncoder().encode(BudgetLeasesFile(leases: rows)), to: leasesFile(in: dir))
    }

    private func acquireParams(
        checkout: URL, holderPid: pid_t?, label: String, memoryMb: Int, pid: pid_t,
        scale: BudgetWorkerScale? = nil
    ) -> BudgetAcquireParams {
        BudgetAcquireParams(
            checkout: checkout.path, holderPid: holderPid.map(Int.init), kind: "test", label: label,
            memoryMb: memoryMb, pid: Int(pid), scale: scale)
    }

    private func admit(
        _ coordinator: BudgetCoordinator, _ params: BudgetAcquireParams, connectionId: UUID
    ) async throws -> BudgetAcquireResult {
        let outcome = try await coordinator.acquire(
            params: params, connectionId: connectionId, isClosed: { false }, sendEvent: { _ in })
        guard case .admitted(let result) = outcome else {
            Issue.record("expected \(params.label) to be admitted, got \(outcome)")
            throw WireError(code: .internalError, message: "not admitted")
        }
        return result
    }

    /** A lease row as the coordinator should record it for `params`. */
    private func expectedLease(
        _ params: BudgetAcquireParams, _ result: BudgetAcquireResult
    ) -> BudgetLeaseInfo {
        BudgetLeaseInfo(
            backfill: result.backfill, checkout: canonicalProjectPath(params.checkout), kind: params.kind,
            label: params.label, leaseId: result.leaseId, memoryMb: result.memoryMb, pid: params.pid,
            startedAt: Self.fixedNow, workers: result.workers)
    }

    /** Holder processes a test spawns. Each ends through `end`, which waits
        for its exit; the deferred `killRemaining` kills only those a failed
        test never reached, so no pid is signaled after its process is gone
        and the number may name another. */
    private final class Holders: Sendable {
        private let live = OSAllocatedUnfairLock(initialState: Set<pid_t>())

        func spawn() throws -> (pid: pid_t, identity: ProcessIdentity) {
            let pid = try spawnReapedSessionLeader(["/bin/sleep", "60"])
            live.withLock { _ = $0.insert(pid) }
            guard let identity = ProcessTree.identity(of: pid) else {
                throw WireError(code: .internalError, message: "no identity for sleeper \(pid)")
            }
            return (pid, identity)
        }

        func end(_ pids: pid_t...) async throws {
            for pid in pids {
                kill(pid, SIGKILL)
                #expect(try await awaitExit(pid, within: .seconds(5)))
                live.withLock { _ = $0.remove(pid) }
            }
        }

        func killRemaining() {
            live.withLock { pids in
                for pid in pids { kill(pid, SIGKILL) }
                pids.removeAll()
            }
        }
    }

    private func fixedProbes() -> MutableProbes {
        MutableProbes { $0.now = Self.fixedNow }
    }

    @Test func aDistinctHolderIsPersistedWhileStatusAndAncestorJoinsUseTheOwner() async throws {
        let dir = try TemporaryTree.directory(named: "budget-holder")
        let holders = Holders()
        defer { holders.killRemaining() }
        let owner = try holders.spawn()
        let holder = try holders.spawn()
        let probes = fixedProbes()
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let firstParams = acquireParams(
            checkout: dir, holderPid: holder.pid, label: "first", memoryMb: 3_000, pid: owner.pid)
        let first = try await admit(coordinator, firstParams, connectionId: UUID())
        let firstLease = expectedLease(firstParams, first)
        #expect(await coordinator.status().leases == [firstLease])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [PersistedBudgetLease(holder: holder.identity, lease: firstLease)]))

        let ownersChild: pid_t = 70_001
        let holdersChild: pid_t = 70_002
        probes.state.withLock {
            $0.ancestorPids[ownersChild] = [owner.pid]
            $0.ancestorPids[holdersChild] = [holder.pid]
        }
        let joined = try await admit(
            coordinator,
            acquireParams(checkout: dir, holderPid: nil, label: "child", memoryMb: 1_000, pid: ownersChild),
            connectionId: UUID())
        #expect(
            joined
                == BudgetAcquireResult(
                    backfill: false, budgetMb: first.budgetMb, joinedAncestorPid: Int(owner.pid),
                    leaseId: first.leaseId, memoryMb: 0, workers: nil))

        let unrelatedParams = acquireParams(
            checkout: dir, holderPid: nil, label: "holders-child", memoryMb: 1_000, pid: holdersChild)
        let unrelated = try await admit(coordinator, unrelatedParams, connectionId: UUID())
        #expect(unrelated.joinedAncestorPid == nil)
        #expect(await coordinator.status().leases == [firstLease, expectedLease(unrelatedParams, unrelated)])

        await coordinator.stop()
        try await holders.end(owner.pid, holder.pid)
    }

    @Test func releaseAndConnectionCloseRemoveTheirRowsFromTheFile() async throws {
        let dir = try TemporaryTree.directory(named: "budget-release")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let coordinator = directCoordinator(in: dir, probes: fixedProbes().makeProbes())

        let releasedConnection = UUID()
        let closedConnection = UUID()
        let releasedParams = acquireParams(
            checkout: dir, holderPid: holder.pid, label: "released", memoryMb: 3_000, pid: holder.pid)
        let released = try await admit(coordinator, releasedParams, connectionId: releasedConnection)
        let closedParams = acquireParams(
            checkout: dir, holderPid: holder.pid, label: "closed", memoryMb: 2_000, pid: holder.pid)
        let closed = try await admit(coordinator, closedParams, connectionId: closedConnection)
        let closedRow = PersistedBudgetLease(holder: holder.identity, lease: expectedLease(closedParams, closed))
        #expect(
            try onDisk(dir)
                == BudgetLeasesFile(leases: [
                    PersistedBudgetLease(holder: holder.identity, lease: expectedLease(releasedParams, released)),
                    closedRow,
                ]))

        try await coordinator.release(leaseId: released.leaseId, connectionId: releasedConnection)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [closedRow]))

        await coordinator.connectionClosed(closedConnection)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: []))

        await coordinator.stop()
        try await holders.end(holder.pid)
    }

    @Test func stopReleasesAQueuedWaiterAndKeepsTheHoldersRowThroughItsClose() async throws {
        let dir = try TemporaryTree.directory(named: "budget-seal")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let coordinator = directCoordinator(in: dir, probes: fixedProbes().makeProbes())

        let holderConnection = UUID()
        let holderParams = acquireParams(
            checkout: dir, holderPid: holder.pid, label: "holder", memoryMb: 8_000, pid: holder.pid)
        let held = try await admit(coordinator, holderParams, connectionId: holderConnection)
        let sealed = BudgetLeasesFile(leases: [
            PersistedBudgetLease(holder: holder.identity, lease: expectedLease(holderParams, held))
        ])

        let waiterTask = Task {
            try await coordinator.acquire(
                params: acquireParams(
                    checkout: dir, holderPid: holder.pid, label: "waiter", memoryMb: 8_000, pid: holder.pid),
                connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
        }
        let queued = try await eventually(within: .seconds(3)) {
            await coordinator.status().queue.map(\.label) == ["waiter"]
        }
        #expect(queued)

        await coordinator.stop()
        await coordinator.connectionClosed(holderConnection)
        #expect(try await waiterTask.value == .disconnected)
        let rewritten = try await eventually(within: .milliseconds(300)) { try onDisk(dir) != sealed }
        #expect(!rewritten)

        try await holders.end(holder.pid)
    }

    @Test func aSealedCoordinatorKeepsTheFileWhenAClientSocketCloses() async throws {
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let env = try await startBudgetServer(probes: fixedProbes().makeProbes(), overrideMb: 10_000)
        defer { Task { await env.cleanup() } }

        let client = DaemonClient(socketPath: env.socketPath)
        let lease = try await client.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p", holderPid: Int(holder.pid), kind: "test", label: "socket-seal",
                memoryMb: 3_000, pid: Int(holder.pid)),
            expecting: BudgetAcquireResult.self)
        let sealed = try #require(try AtomicFile.load(BudgetLeasesFile.self, from: env.leasesFile))
        #expect(sealed.leases.map(\.lease.leaseId) == [lease.leaseId])

        await env.coordinator.stop()
        await client.close()
        let rewritten = try await eventually(within: .milliseconds(500)) {
            try AtomicFile.load(BudgetLeasesFile.self, from: env.leasesFile) != sealed
        }
        #expect(!rewritten)

        try await holders.end(holder.pid)
    }

    @Test func everyMutationAfterStopLeavesTheFileAndConfigAlone() async throws {
        let dir = try TemporaryTree.directory(named: "budget-sealed-mutations")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let coordinator = directCoordinator(in: dir, probes: fixedProbes().makeProbes())

        let connection = UUID()
        let params = acquireParams(
            checkout: dir, holderPid: holder.pid, label: "sealed", memoryMb: 3_000, pid: holder.pid)
        let held = try await admit(coordinator, params, connectionId: connection)
        let sealed = BudgetLeasesFile(leases: [
            PersistedBudgetLease(holder: holder.identity, lease: expectedLease(params, held))
        ])

        await coordinator.stop()
        try await coordinator.release(leaseId: held.leaseId, connectionId: connection)
        await coordinator.invalidateDevServerRssCache()
        await coordinator.restore()
        let lateAcquire = try await coordinator.acquire(
            params: params, connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
        #expect(lateAcquire == .disconnected)
        let refusal = try await #require(throws: WireError.self) {
            _ = try await coordinator.configure(usablePercent: 55)
        }
        #expect(
            refusal
                == WireError(
                    code: .daemonStarting, hint: "run: directa budget set --percent 55",
                    message: "the daemon is shutting down, so the machine budget was not changed"))
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "budget.json").path))
        #expect(try onDisk(dir) == sealed)

        try await holders.end(holder.pid)
    }

    @Test func aRetriedAcquireFromARestoredHolderAdoptsItsLease() async throws {
        let dir = try TemporaryTree.directory(named: "budget-adopt")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let restored = BudgetLeaseInfo(
            backfill: true, checkout: "/tmp/p", kind: "test", label: "retried", leaseId: "restored-1",
            memoryMb: 4_000, pid: Int(holder.pid), startedAt: Self.fixedNow, workers: 3)
        let row = PersistedBudgetLease(holder: holder.identity, lease: restored)
        try seed([row], in: dir)
        let coordinator = directCoordinator(in: dir, probes: fixedProbes().makeProbes())
        await coordinator.restore()

        let connection = UUID()
        let adopted = try await admit(
            coordinator,
            acquireParams(checkout: dir, holderPid: holder.pid, label: "retried", memoryMb: 4_000, pid: holder.pid),
            connectionId: connection)
        let status = await coordinator.status()
        #expect(
            adopted
                == BudgetAcquireResult(
                    backfill: true, budgetMb: status.budgetMb, leaseId: "restored-1", memoryMb: 4_000, workers: 3))
        #expect(status.leases == [restored])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [row]))

        await coordinator.connectionClosed(connection)
        #expect(await coordinator.status().leases.isEmpty)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: []))

        await coordinator.stop()
        try await holders.end(holder.pid)
    }

    @Test func restoreKeepsOnlyRowsWhoseHolderIsTheSameLiveProcess() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restore")
        let holders = Holders()
        defer { holders.killRemaining() }
        let live = try holders.spawn()
        let dead = try await TestProcess.run("/usr/bin/true", [])
        let me = try #require(ProcessTree.identity(of: getpid()))
        let id = live.identity

        func row(_ leaseId: String, _ holder: ProcessIdentity?) -> PersistedBudgetLease {
            PersistedBudgetLease(
                holder: holder,
                lease: BudgetLeaseInfo(
                    backfill: false, checkout: "/tmp/p", kind: "test", label: leaseId, leaseId: leaseId,
                    memoryMb: 1_000, pid: Int(live.pid), startedAt: Self.fixedNow))
        }
        let kept = row("live", id)
        try seed(
            [
                kept,
                row("dead", ProcessIdentity(pid: dead.pid, startMicroseconds: 0, startSeconds: 1, uniqueID: nil)),
                row(
                    "seconds",
                    ProcessIdentity(
                        pid: id.pid, startMicroseconds: id.startMicroseconds, startSeconds: id.startSeconds - 10,
                        uniqueID: id.uniqueID)),
                row(
                    "microseconds",
                    ProcessIdentity(
                        pid: id.pid, startMicroseconds: (id.startMicroseconds + 1) % 1_000_000,
                        startSeconds: id.startSeconds, uniqueID: id.uniqueID)),
                row(
                    "unique-id",
                    ProcessIdentity(
                        pid: id.pid, startMicroseconds: id.startMicroseconds, startSeconds: id.startSeconds,
                        uniqueID: (id.uniqueID ?? 0) &+ 1)),
                row(
                    "no-unique-id",
                    ProcessIdentity(
                        pid: id.pid, startMicroseconds: id.startMicroseconds, startSeconds: id.startSeconds,
                        uniqueID: nil)),
                row("no-holder", nil),
                row("zero", ProcessIdentity(pid: 0, startMicroseconds: 0, startSeconds: 1, uniqueID: nil)),
                row("negative", ProcessIdentity(pid: -5, startMicroseconds: 0, startSeconds: 1, uniqueID: nil)),
                row("launchd", ProcessTree.identity(of: 1)),
                row("daemon", me),
            ], in: dir)

        let coordinator = directCoordinator(in: dir, probes: fixedProbes().makeProbes())
        await coordinator.restore()
        #expect(await coordinator.status().leases == [kept.lease])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [kept]))

        await coordinator.restore()
        #expect(await coordinator.status().leases == [kept.lease])

        await coordinator.stop()
        try await holders.end(live.pid)
    }

    @Test func restoreTellsAMissingACorruptAndAnUnreadableFileApart() async throws {
        let probes = fixedProbes()

        let missing = try TemporaryTree.directory(named: "budget-missing")
        let missingCoordinator = directCoordinator(in: missing, probes: probes.makeProbes())
        await missingCoordinator.restore()
        #expect(await missingCoordinator.status().leases.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: leasesFile(in: missing).path))
        await missingCoordinator.stop()

        let lease =
            #"{"backfill":false,"checkout":"/tmp/p","kind":"test","label":"x","leaseId":"x","memoryMb":1000,"pid":4242,"startedAt":"2025-07-18T19:46:40.000Z"}"#
        let corruptBodies = [
            "not json",
            #"{"leases":[{"holder":{"pid":4294967296,"startMicroseconds":0,"startSeconds":1},"lease":\#(lease)}]}"#,
        ]
        for (index, body) in corruptBodies.enumerated() {
            let corrupt = try TemporaryTree.directory(named: "budget-corrupt-\(index)")
            try Data(body.utf8).write(to: leasesFile(in: corrupt))
            let corruptCoordinator = directCoordinator(in: corrupt, probes: probes.makeProbes())
            await corruptCoordinator.restore()
            #expect(await corruptCoordinator.status().leases.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: leasesFile(in: corrupt).path))
            let quarantined = try FileManager.default.contentsOfDirectory(atPath: corrupt.path)
                .filter { $0.hasPrefix("budget-leases.json.corrupt-") }
            #expect(quarantined.count == 1)
            await corruptCoordinator.stop()
        }

        let unreadable = try TemporaryTree.directory(named: "budget-unreadable")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        try seed(
            [
                PersistedBudgetLease(
                    holder: holder.identity,
                    lease: BudgetLeaseInfo(
                        backfill: false, checkout: "/tmp/p", kind: "test", label: "x", leaseId: "x",
                        memoryMb: 1_000, pid: Int(holder.pid), startedAt: Self.fixedNow))
            ], in: unreadable)
        let file = leasesFile(in: unreadable)
        let written = try Data(contentsOf: file)
        #expect(chmod(file.path, 0o000) == 0)
        let unreadableCoordinator = directCoordinator(in: unreadable, probes: probes.makeProbes())
        await unreadableCoordinator.restore()
        #expect(await unreadableCoordinator.status().leases.isEmpty)
        await unreadableCoordinator.stop()
        #expect(chmod(file.path, 0o644) == 0)
        #expect(try Data(contentsOf: file) == written)

        try await holders.end(holder.pid)
    }

    @Test func restoreWritesTheFileOnlyWhenItDropsARow() async throws {
        let holders = Holders()
        defer { holders.killRemaining() }
        let live = try holders.spawn()
        let dead = try await TestProcess.run("/usr/bin/true", [])
        let keptRow = PersistedBudgetLease(
            holder: live.identity,
            lease: BudgetLeaseInfo(
                backfill: false, checkout: "/tmp/p", kind: "test", label: "live", leaseId: "live",
                memoryMb: 1_000, pid: Int(live.pid), startedAt: Self.fixedNow))
        let probes = fixedProbes()

        let untouched = try TemporaryTree.directory(named: "budget-untouched")
        try seed([keptRow], in: untouched)
        let seededBytes = try Data(contentsOf: leasesFile(in: untouched))
        let keeping = directCoordinator(in: untouched, probes: probes.makeProbes())
        await keeping.restore()
        #expect(await keeping.status().leases == [keptRow.lease])
        #expect(try Data(contentsOf: leasesFile(in: untouched)) == seededBytes)
        await keeping.stop()

        let dropping = try TemporaryTree.directory(named: "budget-dropping")
        try seed(
            [
                keptRow,
                PersistedBudgetLease(
                    holder: ProcessIdentity(pid: dead.pid, startMicroseconds: 0, startSeconds: 1, uniqueID: nil),
                    lease: BudgetLeaseInfo(
                        backfill: false, checkout: "/tmp/p", kind: "test", label: "dead", leaseId: "dead",
                        memoryMb: 1_000, pid: Int(dead.pid), startedAt: Self.fixedNow)),
            ], in: dropping)
        let rewriting = directCoordinator(in: dropping, probes: probes.makeProbes())
        await rewriting.restore()
        #expect(try onDisk(dropping) == BudgetLeasesFile(leases: [keptRow]))
        await rewriting.stop()

        let racing = try TemporaryTree.directory(named: "budget-post-arm")
        try seed([keptRow], in: racing)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let liveIdentity = live.identity
        let exitsAfterFirstRead = probes.makeProbes(processIdentity: { pid in
            guard pid == liveIdentity.pid else { return ProcessTree.identity(of: pid) }
            return reads.withLock { count in
                count += 1
                return count == 1 ? liveIdentity : nil
            }
        })
        let racingCoordinator = directCoordinator(in: racing, probes: exitsAfterFirstRead)
        await racingCoordinator.restore()
        #expect(reads.withLock { $0 } == 2)
        #expect(await racingCoordinator.status().leases.isEmpty)
        #expect(try onDisk(racing) == BudgetLeasesFile(leases: []))
        await racingCoordinator.stop()

        try await holders.end(live.pid)
    }

    @Test func leasesSurviveTwoRestoresAndAreReclaimedWhenTheirHolderExits() async throws {
        let dir = try TemporaryTree.directory(named: "budget-generations")
        let holders = Holders()
        defer { holders.killRemaining() }
        let bigHolder = try holders.spawn()
        let backfillOwner = try holders.spawn()
        let backfillHolder = try holders.spawn()
        let probes = fixedProbes()

        let first = directCoordinator(in: dir, probes: probes.makeProbes())
        let bigParams = acquireParams(
            checkout: dir, holderPid: bigHolder.pid, label: "big", memoryMb: 7_000, pid: bigHolder.pid)
        let big = try await admit(first, bigParams, connectionId: UUID())
        let headTask = Task {
            try await first.acquire(
                params: acquireParams(
                    checkout: dir, holderPid: bigHolder.pid, label: "head", memoryMb: 8_000, pid: bigHolder.pid),
                connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
        }
        let headQueued = try await eventually(within: .seconds(3)) {
            await first.status().queue.map(\.label) == ["head"]
        }
        #expect(headQueued)
        let backfillParams = acquireParams(
            checkout: dir, holderPid: backfillHolder.pid, label: "backfill", memoryMb: 2_500,
            pid: backfillOwner.pid, scale: BudgetWorkerScale(extraMb: 500, maxWorkers: 6, minWorkers: 2))
        let backfill = try await admit(first, backfillParams, connectionId: UUID())
        #expect(backfill.backfill)
        #expect(backfill.workers == 2)
        let backfillLease = expectedLease(backfillParams, backfill)
        #expect(await first.status().leases == [expectedLease(bigParams, big), backfillLease])
        await first.stop()
        #expect(try await headTask.value == .disconnected)

        try await holders.end(backfillOwner.pid, bigHolder.pid)

        let second = directCoordinator(in: dir, probes: probes.makeProbes())
        await second.restore()
        #expect(await second.status().leases == [backfillLease])
        let backfillRow = PersistedBudgetLease(holder: backfillHolder.identity, lease: backfillLease)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [backfillRow]))
        await second.stop()

        let third = directCoordinator(in: dir, probes: probes.makeProbes())
        await third.restore()
        #expect(await third.status().leases == [backfillLease])

        let waiterParams = acquireParams(
            checkout: dir, holderPid: nil, label: "after-exit", memoryMb: 9_000, pid: getpid())
        let waiterTask = Task {
            try await third.acquire(
                params: waiterParams, connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
        }
        let waiterQueued = try await eventually(within: .seconds(3)) {
            await third.status().queue.map(\.label) == ["after-exit"]
        }
        #expect(waiterQueued)

        try await holders.end(backfillHolder.pid)
        guard case .admitted(let admitted) = try await waiterTask.value else {
            Issue.record("expected the waiter to be admitted once the restored holder exited")
            await third.stop()
            return
        }
        #expect(await third.status().leases == [expectedLease(waiterParams, admitted)])
        #expect(
            try onDisk(dir)
                == BudgetLeasesFile(leases: [PersistedBudgetLease(holder: nil, lease: expectedLease(waiterParams, admitted))]))
        await third.stop()
    }

    @Test func releaseOfARestoredLeaseFromAnotherConnectionKeepsIt() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restored-release")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let row = PersistedBudgetLease(
            holder: holder.identity,
            lease: BudgetLeaseInfo(
                backfill: false, checkout: "/tmp/p", kind: "test", label: "restored", leaseId: "restored",
                memoryMb: 4_000, pid: Int(holder.pid), startedAt: Self.fixedNow))
        try seed([row], in: dir)
        let coordinator = directCoordinator(in: dir, probes: fixedProbes().makeProbes())
        await coordinator.restore()

        try await coordinator.release(leaseId: "restored", connectionId: UUID())
        #expect(await coordinator.status().leases == [row.lease])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [row]))

        await coordinator.stop()
        try await holders.end(holder.pid)
    }

    @Test func aMissingHolderPidFallsBackToThePidAndAnUnrecordableHolderIsNotPersisted() async throws {
        let dir = try TemporaryTree.directory(named: "budget-fallback-holder")
        let holders = Holders()
        defer { holders.killRemaining() }
        let owner = try holders.spawn()
        let probes = fixedProbes()
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let legacyParams = acquireParams(
            checkout: dir, holderPid: nil, label: "legacy", memoryMb: 1_000, pid: owner.pid)
        let legacy = try await admit(coordinator, legacyParams, connectionId: UUID())
        let daemonParams = acquireParams(
            checkout: dir, holderPid: getpid(), label: "daemon", memoryMb: 1_000, pid: owner.pid)
        let daemon = try await admit(coordinator, daemonParams, connectionId: UUID())
        let launchdParams = acquireParams(
            checkout: dir, holderPid: nil, label: "launchd", memoryMb: 1_000, pid: 1)
        let launchd = try await admit(coordinator, launchdParams, connectionId: UUID())
        let legacyRow = PersistedBudgetLease(holder: owner.identity, lease: expectedLease(legacyParams, legacy))
        #expect(
            try onDisk(dir)
                == BudgetLeasesFile(leases: [
                    legacyRow,
                    PersistedBudgetLease(holder: nil, lease: expectedLease(daemonParams, daemon)),
                    PersistedBudgetLease(holder: nil, lease: expectedLease(launchdParams, launchd)),
                ]))
        await coordinator.stop()

        let unreadableDir = try TemporaryTree.directory(named: "budget-unreadable-holder")
        let unreadable = directCoordinator(in: unreadableDir, probes: probes.makeProbes(processIdentity: { _ in nil }))
        let unreadableParams = acquireParams(
            checkout: unreadableDir, holderPid: owner.pid, label: "unread", memoryMb: 1_000, pid: owner.pid)
        let unread = try await admit(unreadable, unreadableParams, connectionId: UUID())
        #expect(
            try onDisk(unreadableDir)
                == BudgetLeasesFile(leases: [PersistedBudgetLease(holder: nil, lease: expectedLease(unreadableParams, unread))]))
        await unreadable.stop()

        let next = directCoordinator(in: dir, probes: probes.makeProbes())
        await next.restore()
        #expect(await next.status().leases == [legacyRow.lease])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [legacyRow]))
        await next.stop()

        try await holders.end(owner.pid)
    }

    private func readBudgetLog(in directory: URL) throws -> [BudgetLogRecord] {
        let lines = TelemetryLog.lastLines(
            in: directory, count: 100, fileName: BudgetLogRecord.fileName, keepRotated: BudgetLogRecord.keepRotated)
        let decoder = JSONCoding.decoder()
        return try lines.map { try decoder.decode(BudgetLogRecord.self, from: Data($0.utf8)) }
    }

    @Test func activityLogRecordsAdmitWaitReleaseReclaimAndAbandoned() async throws {
        let dir = try TemporaryTree.directory(named: "budget-log")
        let logDir = dir.appending(path: "logs/daemon")
        let canonicalDir = canonicalProjectPath(dir.path)
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let probes = MutableProbes {
            $0.devServerRssMb = 1_000
            $0.freeDiskMb = 64_000
            $0.levelPercent = 58
            $0.now = start
        }
        let log = TelemetryLog(
            directory: logDir,
            fileName: BudgetLogRecord.fileName,
            keepRotated: BudgetLogRecord.keepRotated,
            maxBytes: BudgetLogRecord.maxBytes)
        let coordinator = BudgetCoordinator(
            configFile: dir.appending(path: "budget.json"),
            leasesFile: dir.appending(path: "budget-leases.json"),
            log: log,
            overrideMb: 10_000,
            probes: probes.makeProbes(processIdentity: { _ in nil }))

        let firstConn = UUID()
        let firstParams = acquireParams(
            checkout: dir, holderPid: nil, label: "first", memoryMb: 8_000, pid: 101)
        let first = try await admit(coordinator, firstParams, connectionId: firstConn)

        probes.state.withLock { $0.now = start.addingTimeInterval(5) }
        let secondConn = UUID()
        let secondParams = acquireParams(
            checkout: dir, holderPid: nil, label: "second", memoryMb: 6_000, pid: 102)
        let secondTask = Task {
            try await coordinator.acquire(
                params: secondParams, connectionId: secondConn, isClosed: { false }, sendEvent: { _ in })
        }

        let thirdConn = UUID()
        let thirdParams = acquireParams(
            checkout: dir, holderPid: nil, label: "abandoned-run", memoryMb: 6_000, pid: 103)
        let thirdTask = Task {
            try await coordinator.acquire(
                params: thirdParams, connectionId: thirdConn, isClosed: { false }, sendEvent: { _ in })
        }

        let queued = try await eventually(within: .seconds(2)) {
            await coordinator.status().queue.count == 2
        }
        #expect(queued)

        probes.state.withLock { $0.now = start.addingTimeInterval(12.5) }
        await coordinator.connectionClosed(thirdConn)
        #expect(try await thirdTask.value == .disconnected)

        probes.state.withLock { $0.now = start.addingTimeInterval(20.25) }
        try await coordinator.release(leaseId: first.leaseId, connectionId: firstConn)
        let secondOutcome = try await secondTask.value
        guard case .admitted(let second) = secondOutcome else {
            Issue.record("expected second waiter to admit after first released")
            await coordinator.stop()
            return
        }

        let fourthConn = UUID()
        let fourthParams = acquireParams(
            checkout: dir, holderPid: nil, label: "stopped-waiter", memoryMb: 6_000, pid: 104)
        let fourthTask = Task {
            try await coordinator.acquire(
                params: fourthParams, connectionId: fourthConn, isClosed: { false }, sendEvent: { _ in })
        }
        let queuedFourth = try await eventually(within: .seconds(2)) {
            await coordinator.status().queue.count == 1
        }
        #expect(queuedFourth)

        probes.state.withLock { $0.now = start.addingTimeInterval(35.75) }
        await coordinator.connectionClosed(secondConn)
        await coordinator.stop()
        _ = try? await fourthTask.value

        let records = try readBudgetLog(in: logDir)
        #expect(
            records
                == [
                    BudgetLogRecord(
                        backfill: false,
                        budgetMb: 10_000,
                        checkout: canonicalDir,
                        devServerRssMb: 1_000,
                        event: .admitted,
                        freeDiskMb: 64_000,
                        kind: "test",
                        label: "first",
                        leaseId: first.leaseId,
                        leasedMb: 8_000,
                        levelPercent: 58,
                        memoryMb: 8_000,
                        pid: 101,
                        queueDepth: 0,
                        time: start,
                        waitSeconds: 0),
                    BudgetLogRecord(
                        budgetMb: 10_000,
                        checkout: canonicalDir,
                        devServerRssMb: 1_000,
                        event: .abandoned,
                        freeDiskMb: 64_000,
                        kind: "test",
                        label: "abandoned-run",
                        leasedMb: 8_000,
                        levelPercent: 58,
                        memoryMb: 6_000,
                        pid: 103,
                        queueDepth: 1,
                        reason: .disconnect,
                        time: start.addingTimeInterval(12.5),
                        waitSeconds: 7.5),
                    BudgetLogRecord(
                        backfill: false,
                        checkout: canonicalDir,
                        event: .released,
                        holdSeconds: 20.25,
                        kind: "test",
                        label: "first",
                        leaseId: first.leaseId,
                        leasedMb: 0,
                        memoryMb: 8_000,
                        pid: 101,
                        queueDepth: 1,
                        time: start.addingTimeInterval(20.25)),
                    BudgetLogRecord(
                        backfill: false,
                        budgetMb: 10_000,
                        checkout: canonicalDir,
                        devServerRssMb: 1_000,
                        event: .admitted,
                        freeDiskMb: 64_000,
                        kind: "test",
                        label: "second",
                        leaseId: second.leaseId,
                        leasedMb: 6_000,
                        levelPercent: 58,
                        memoryMb: 6_000,
                        pid: 102,
                        queueDepth: 0,
                        time: start.addingTimeInterval(20.25),
                        waitSeconds: 15.25),
                    BudgetLogRecord(
                        backfill: false,
                        checkout: canonicalDir,
                        event: .reclaimed,
                        holdSeconds: 15.5,
                        kind: "test",
                        label: "second",
                        leaseId: second.leaseId,
                        leasedMb: 0,
                        memoryMb: 6_000,
                        pid: 102,
                        queueDepth: 1,
                        reason: .disconnect,
                        time: start.addingTimeInterval(35.75)),
                    BudgetLogRecord(
                        backfill: false,
                        budgetMb: 10_000,
                        checkout: canonicalDir,
                        devServerRssMb: 1_000,
                        event: .admitted,
                        freeDiskMb: 64_000,
                        kind: "test",
                        label: "stopped-waiter",
                        leaseId: records[5].leaseId,
                        leasedMb: 6_000,
                        levelPercent: 58,
                        memoryMb: 6_000,
                        pid: 104,
                        queueDepth: 0,
                        time: start.addingTimeInterval(35.75),
                        waitSeconds: 15.5),
                ])
    }

    @Test func activityLogRecordsDaemonStopAbandonAndRestorePrune() async throws {
        let dir = try TemporaryTree.directory(named: "budget-log-stop-prune")
        let logDir = dir.appending(path: "logs/daemon")
        let start = Date(timeIntervalSince1970: 1_760_002_000)
        let probes = MutableProbes { $0.now = start }
        let log = TelemetryLog(
            directory: logDir,
            fileName: BudgetLogRecord.fileName,
            keepRotated: BudgetLogRecord.keepRotated,
            maxBytes: BudgetLogRecord.maxBytes)
        let coordinator = BudgetCoordinator(
            configFile: dir.appending(path: "budget.json"),
            leasesFile: dir.appending(path: "budget-leases.json"),
            log: log,
            overrideMb: 10_000,
            probes: probes.makeProbes(processIdentity: { _ in nil }))

        let firstConn = UUID()
        _ = try await admit(
            coordinator,
            acquireParams(checkout: dir, holderPid: nil, label: "holder", memoryMb: 8_000, pid: 201),
            connectionId: firstConn)

        let waiterTask = Task {
            try await coordinator.acquire(
                params: acquireParams(checkout: dir, holderPid: nil, label: "queued", memoryMb: 6_000, pid: 202),
                connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
        }
        let queued = try await eventually(within: .seconds(2)) {
            await coordinator.status().queue.count == 1
        }
        #expect(queued)

        probes.state.withLock { $0.now = start.addingTimeInterval(8) }
        await coordinator.stop()
        #expect(try await waiterTask.value == .disconnected)

        let nextLog = TelemetryLog(
            directory: logDir,
            fileName: BudgetLogRecord.fileName,
            keepRotated: BudgetLogRecord.keepRotated,
            maxBytes: BudgetLogRecord.maxBytes)
        let next = BudgetCoordinator(
            configFile: dir.appending(path: "budget.json"),
            leasesFile: dir.appending(path: "budget-leases.json"),
            log: nextLog,
            overrideMb: 10_000,
            probes: probes.makeProbes(processIdentity: { _ in nil }))
        await next.restore()
        await next.stop()

        let records = try readBudgetLog(in: logDir)
        try #require(records.count == 3)
        #expect(records.map(\.event) == [.admitted, .abandoned, .reclaimed])
        #expect(records[1].reason == .daemonStop)
        #expect(records[1].waitSeconds == 8)
        #expect(records[2].reason == .restorePrune)
        #expect(records[2].holdSeconds == nil)
    }

    @Test func activityLogRecordsJoinedAncestorAdoptedAndHolderExit() async throws {
        let dir = try TemporaryTree.directory(named: "budget-log-lifecycle")
        let logDir = dir.appending(path: "logs/daemon")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let start = Date(timeIntervalSince1970: 1_760_001_000)
        let probes = MutableProbes {
            $0.ancestorPids[9_999] = [holder.pid]
            $0.now = start
        }
        let log = TelemetryLog(
            directory: logDir,
            fileName: BudgetLogRecord.fileName,
            keepRotated: BudgetLogRecord.keepRotated,
            maxBytes: BudgetLogRecord.maxBytes)

        let first = BudgetCoordinator(
            configFile: dir.appending(path: "budget.json"),
            leasesFile: dir.appending(path: "budget-leases.json"),
            log: log,
            probes: probes.makeProbes())
        let parentParams = acquireParams(
            checkout: dir, holderPid: holder.pid, label: "parent", memoryMb: 2_000, pid: holder.pid)
        let parent = try await admit(first, parentParams, connectionId: UUID())

        let childParams = acquireParams(
            checkout: dir, holderPid: nil, label: "child", memoryMb: 2_000, pid: 9_999)
        let joined = try await admit(first, childParams, connectionId: UUID())
        #expect(joined.joinedAncestorPid == Int(holder.pid))
        await first.stop()

        let secondLog = TelemetryLog(
            directory: logDir,
            fileName: BudgetLogRecord.fileName,
            keepRotated: BudgetLogRecord.keepRotated,
            maxBytes: BudgetLogRecord.maxBytes)
        let second = BudgetCoordinator(
            configFile: dir.appending(path: "budget.json"),
            leasesFile: dir.appending(path: "budget-leases.json"),
            log: secondLog,
            probes: probes.makeProbes())
        await second.restore()
        let adopted = try await admit(second, parentParams, connectionId: UUID())
        #expect(adopted.leaseId == parent.leaseId)
        await second.stop()

        let thirdLog = TelemetryLog(
            directory: logDir,
            fileName: BudgetLogRecord.fileName,
            keepRotated: BudgetLogRecord.keepRotated,
            maxBytes: BudgetLogRecord.maxBytes)
        let third = BudgetCoordinator(
            configFile: dir.appending(path: "budget.json"),
            leasesFile: dir.appending(path: "budget-leases.json"),
            log: thirdLog,
            probes: probes.makeProbes())
        await third.restore()
        probes.state.withLock { $0.now = start.addingTimeInterval(42) }
        try await holders.end(holder.pid)
        let reclaimed = try await eventually(within: .seconds(5)) {
            await third.status().leases.isEmpty
        }
        #expect(reclaimed)
        await third.stop()

        let records = try readBudgetLog(in: logDir)
        #expect(records.map(\.event) == [.admitted, .joinedAncestor, .adopted, .reclaimed])
        #expect(records[1].joinedAncestorPid == Int(holder.pid))
        #expect(records[1].requestMb == 2_000)
        #expect(records[1].memoryMb == 0)
        #expect(records[2].leaseId == parent.leaseId)
        #expect(records[3].reason == .holderExit)
        #expect(records[3].holdSeconds == 42)
    }
}
