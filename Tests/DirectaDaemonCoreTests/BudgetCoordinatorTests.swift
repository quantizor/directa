import Darwin
import DirectaKit
import DirectaTestSupport
import Foundation
import os
import Testing

@testable import DirectaDaemonCore

private final class Teardowns: Sendable {
    @TaskLocal static var current: Teardowns?

    private let pending = OSAllocatedUnfairLock(initialState: [@Sendable () async -> Void]())

    func add(_ work: @escaping @Sendable () async -> Void) {
        pending.withLock { $0.append(work) }
    }

    func runNewestFirst() async {
        let works = pending.withLock { state in
            defer { state = [] }
            return state
        }
        for work in works.reversed() { await work() }
    }
}

private func onTeardown(_ work: @escaping @Sendable () async -> Void) {
    guard let teardowns = Teardowns.current else {
        Issue.record("onTeardown was called outside a budget test scope; add .budgetTeardown to the suite")
        return
    }
    teardowns.add(work)
}

private struct BudgetTeardown: SuiteTrait, TestScoping, TestTrait {
    var isRecursive: Bool { true }

    func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        testCase == nil ? nil : self
    }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        try await TemporaryTree.withScope(label: test.name) { _ in
            let teardowns = Teardowns()
            do {
                try await Teardowns.$current.withValue(teardowns) { try await function() }
            } catch {
                await teardowns.runNewestFirst()
                throw error
            }
            await teardowns.runNewestFirst()
        }
    }
}

extension Trait where Self == BudgetTeardown {
    fileprivate static var budgetTeardown: Self { BudgetTeardown() }
}

@Suite(.serialized, .budgetTeardown) struct BudgetCoordinatorTests {
    private static let fixedNow = fixedStartDate

    private static let manualCadence = BudgetCadence(
        statusReuse: .zero, steady: .seconds(3_600), warming: .seconds(3_600))

    private static let liveCadence = BudgetCadence(
        statusReuse: .zero, steady: .milliseconds(100), warming: .milliseconds(25))

    private static func fakeIdentity(_ pid: pid_t) -> ProcessIdentity {
        ProcessIdentity(pid: pid, startMicroseconds: 1, startSeconds: 1, uniqueID: UInt64(pid))
    }

    private final class MutableProbes: Sendable {
        struct State {
            var ancestorGates: [pid_t: Gate] = [:]
            var ancestorPids: [pid_t: [pid_t]] = [:]
            var ancestorReads: [pid_t: Int] = [:]
            var cpuTicks: BudgetCpuTicks?
            var daemonPid: pid_t = 4_000_000
            var devServerRootReads = 0
            var devServerRoots: [pid_t] = []
            var footprintReads = 0
            var footprintsUnreadable = false
            var freeDiskMb: Int? = 80_000
            var machineGates: [Int: Gate] = [:]
            var machineReads = 0
            var machineScript: [(at: Date, swapTrafficBytes: UInt64)] = []
            var megabytes: [pid_t: Int] = [:]
            var now = BudgetCoordinatorTests.fixedNow
            var occupiedMb: Int? = 10_000
            var physicalMb = 32_768
            var pressureLevel: Int? = 1
            var registeredChecks: [String] = []
            var registeredProjects: Set<String> = []
            var running: [pid_t: ProcessIdentity] = [:]
            var sampleStepSeconds: TimeInterval = 0
            var swapTrafficBytes: UInt64?
        }

        let state: OSAllocatedUnfairLock<State>

        init(_ configure: (inout State) -> Void = { _ in }) {
            var initial = State()
            configure(&initial)
            self.state = OSAllocatedUnfairLock(initialState: initial)
        }

        var devServerRootReads: Int { state.withLock { $0.devServerRootReads } }

        var footprintReads: Int { state.withLock { $0.footprintReads } }

        var machineReads: Int { state.withLock { $0.machineReads } }

        func startRoot(_ pid: pid_t, mb: Int) {
            state.withLock {
                $0.running[pid] = BudgetCoordinatorTests.fakeIdentity(pid)
                $0.megabytes[pid] = mb
            }
        }

        func advance(to now: Date) {
            state.withLock { $0.now = now }
        }

        func makeProbes(
            cadence: BudgetCadence = BudgetCoordinatorTests.manualCadence,
            processIdentity: (@Sendable (pid_t) -> ProcessIdentity?)? = nil,
            useLiveStoppedCheck: Bool = false,
            waitLineInterval: TimeInterval = 0.05
        ) -> BudgetProbes {
            let box = self
            return BudgetProbes(
                ancestorPids: { pid in
                    let (gate, ancestors) = box.state.withLock { state -> (Gate?, [pid_t]) in
                        state.ancestorReads[pid, default: 0] += 1
                        return (state.ancestorGates[pid], state.ancestorPids[pid] ?? [])
                    }
                    await gate?.wait()
                    return ancestors
                },
                cadence: cadence,
                daemonPid: state.withLock { $0.daemonPid },
                devServerRootPids: {
                    box.state.withLock {
                        $0.devServerRootReads += 1
                        return $0.devServerRoots
                    }
                },
                footprints: { devServerRoots, leaseRoots in
                    box.state.withLock { state in
                        state.footprintReads += 1
                        var identities: [pid_t: ProcessIdentity] = [:]
                        var megabytes: [pid_t: Int] = [:]
                        for root in leaseRoots {
                            if let identity = state.running[root] { identities[root] = identity }
                        }
                        for root in devServerRoots + leaseRoots {
                            let measurable = identities[root] != nil || state.devServerRoots.contains(root)
                            if measurable, !state.footprintsUnreadable {
                                megabytes[root] = state.megabytes[root] ?? 0
                            }
                        }
                        return BudgetFootprints(identities: identities, megabytes: megabytes)
                    }
                },
                isProcessStopped: { pid in
                    useLiveStoppedCheck ? ProcessTree.isStopped(pid) : false
                },
                isRegisteredProject: { path in
                    box.state.withLock {
                        $0.registeredChecks.append(path)
                        return $0.registeredProjects.contains(path)
                    }
                },
                machineSample: {
                    let (gate, sample) = box.state.withLock { state in
                        state.machineReads += 1
                        if !state.machineScript.isEmpty {
                            let scripted = state.machineScript.removeFirst()
                            state.now = scripted.at
                            state.swapTrafficBytes = scripted.swapTrafficBytes
                        }
                        return (
                            state.machineGates[state.machineReads],
                            BudgetMachineSample(
                                at: state.now.addingTimeInterval(state.sampleStepSeconds * Double(state.machineReads - 1)),
                                cpuTicks: state.cpuTicks,
                                freeDiskMb: state.freeDiskMb,
                                occupiedMb: state.occupiedMb,
                                physicalMb: state.physicalMb,
                                pressureLevel: state.pressureLevel,
                                swapTrafficBytes: state.swapTrafficBytes))
                    }
                    await gate?.wait()
                    return sample
                },
                now: { box.state.withLock { $0.now } },
                processIdentity: processIdentity ?? { pid in
                    box.state.withLock { $0.running[pid] } ?? ProcessTree.identity(of: pid)
                },
                waitLineInterval: waitLineInterval)
        }
    }

    private final class Gate: Sendable {
        private let state = OSAllocatedUnfairLock(
            initialState: (isOpen: false, waiters: [CheckedContinuation<Void, Never>]()))

        func wait() async {
            await withCheckedContinuation { continuation in
                let passesAtOnce = state.withLock { state in
                    if !state.isOpen { state.waiters.append(continuation) }
                    return state.isOpen
                }
                if passesAtOnce { continuation.resume() }
            }
        }

        func open() {
            let waiters = state.withLock { state in
                state.isOpen = true
                defer { state.waiters = [] }
                return state.waiters
            }
            for waiter in waiters { waiter.resume() }
        }
    }

    private final class WaitingEvents: Sendable {
        private let received = OSAllocatedUnfairLock(initialState: [BudgetWaitingEvent]())

        var all: [BudgetWaitingEvent] { received.withLock { $0 } }

        var sink: @Sendable (Data) -> Void {
            { frame in
                guard
                    let decoded = try? JSONCoding.decoder().decode(
                        WireEvent<BudgetWaitingEvent>.self, from: frame)
                else { return }
                self.received.withLock { $0.append(decoded.params) }
            }
        }

        func sawReason(_ reason: BudgetWaitReason) -> Bool {
            all.contains { $0.why == reason }
        }
    }

    private func startBudgetServer(
        probes: BudgetProbes,
        log: TelemetryLog? = nil
    ) async throws -> (
        socketPath: String,
        coordinator: BudgetCoordinator,
        configFile: URL,
        leasesFile: URL
    ) {
        let base = try TemporaryTree.directory(named: "budget")
        let paths = DirectaPaths(
            dataDir: base.appending(path: "data"), logsDir: base.appending(path: "logs"))
        try FileManager.default.createDirectory(at: paths.dataDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.logsDir, withIntermediateDirectories: true)
        let coordinator = BudgetCoordinator(
            configFile: paths.budgetConfigFile,
            leasesFile: paths.budgetLeasesFile,
            log: log,
            probes: probes)
        let router = Router(
            budget: coordinator,
            launcher: SubprocessLauncher(),
            paths: paths,
            registry: Registry(paths: paths))
        let socketPath = "/tmp/directa-bgt-\(UUID().uuidString.prefix(8)).sock"
        let server = try ControlServer(router: router, socketPath: socketPath)
        try await server.startAccepting()
        onTeardown {
            let reclaimed = try? await eventually(within: .seconds(3)) {
                let status = await coordinator.status()
                return status.leases.isEmpty && status.queue.isEmpty
            }
            if reclaimed != true {
                Issue.record("the budget server still held a lease or a waiter after every client closed")
            }
            await coordinator.stop()
            _ = server
            try? FileManager.default.removeItem(atPath: socketPath)
        }
        return (socketPath, coordinator, paths.budgetConfigFile, paths.budgetLeasesFile)
    }

    private func socketClient(_ socketPath: String) -> DaemonClient {
        let client = DaemonClient(socketPath: socketPath)
        onTeardown { await client.close() }
        return client
    }

    private func directCoordinator(
        in dir: URL, probes: BudgetProbes, log: TelemetryLog? = nil
    ) -> BudgetCoordinator {
        let coordinator = BudgetCoordinator(
            configFile: dir.appending(path: "budget.json"),
            leasesFile: leasesFile(in: dir),
            log: log,
            probes: probes)
        onTeardown { await coordinator.stop() }
        return coordinator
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

    private func restoredRow(
        holder: ProcessIdentity?, label: String? = nil, lane: BudgetLane = .default, leaseId: String = "restored",
        peakMb: Int? = nil, pid: pid_t, root: ProcessIdentity? = nil
    ) -> PersistedBudgetLease {
        PersistedBudgetLease(
            holder: holder, lane: lane,
            lease: PersistedLeaseDetails(
                checkout: "/tmp/p", kind: "test", label: label ?? leaseId, leaseId: leaseId, pid: Int(pid),
                startedAt: Self.fixedNow),
            peakMb: peakMb, root: root)
    }

    private func acquireParams(
        checkout: URL, holderPid: pid_t? = nil, label: String, lane: BudgetLane = .default, pid: pid_t
    ) -> BudgetAcquireParams {
        BudgetAcquireParams(
            checkout: checkout.path, holderPid: holderPid.map(Int.init), kind: "test", label: label,
            lane: lane, pid: Int(pid))
    }

    private func acquiring(
        _ coordinator: BudgetCoordinator, _ params: BudgetAcquireParams, connectionId: UUID = UUID(),
        isClosed: @escaping @Sendable () -> Bool = { false },
        sendEvent: @escaping @Sendable (Data) -> Void = { _ in }
    ) -> Task<BudgetAcquireOutcome, Error> {
        Task {
            try await coordinator.acquire(
                params: params, connectionId: connectionId, isClosed: isClosed, sendEvent: sendEvent)
        }
    }

    private func answer<Success: Sendable>(
        of acquisition: Task<Success, Error>, within limit: Duration = .seconds(10)
    ) async throws -> Success {
        let settled = OSAllocatedUnfairLock<Result<Success, Error>?>(initialState: nil)
        Task {
            let result = await acquisition.result
            settled.withLock { $0 = result }
        }
        guard let result = try await firstAnswer(within: limit, { settled.withLock { $0 } }) else {
            throw WireError(code: .internalError, message: "no answer within \(limit)")
        }
        return try result.get()
    }

    private func admit(
        _ coordinator: BudgetCoordinator, _ params: BudgetAcquireParams, connectionId: UUID = UUID()
    ) async throws -> BudgetAcquireResult {
        let outcome = try await answer(of: acquiring(coordinator, params, connectionId: connectionId))
        guard case .admitted(let result) = outcome else {
            Issue.record("expected \(params.label) to be admitted, got \(outcome)")
            throw WireError(code: .internalError, message: "not admitted")
        }
        return result
    }

    private func admitOnRatedSample(
        _ coordinator: BudgetCoordinator, _ params: BudgetAcquireParams, connectionId: UUID = UUID()
    ) async throws -> BudgetAcquireResult {
        _ = await coordinator.status()
        return try await admit(coordinator, params, connectionId: connectionId)
    }

    private func details(
        _ params: BudgetAcquireParams, _ result: BudgetAcquireResult, pid: pid_t
    ) -> PersistedLeaseDetails {
        PersistedLeaseDetails(
            checkout: canonicalProjectPath(params.checkout), kind: params.kind, label: params.label,
            leaseId: result.leaseId, pid: Int(pid), startedAt: Self.fixedNow)
    }

    private func acquireOverSocket(
        _ client: DaemonClient, _ params: BudgetAcquireParams,
        onEvent: @escaping @Sendable (String, Data) -> Void = { _, _ in }
    ) -> Task<BudgetAcquireResult, Error> {
        Task {
            try await client.requestWithEvents(
                .budgetAcquire, params: params, expecting: BudgetAcquireResult.self, readTimeoutSeconds: 10,
                onEvent: onEvent)
        }
    }

    private func spawnAcquiringClient(
        socketPath: String, kind: String, label: String, waitsForAnswer: Bool
    ) throws -> Process {
        let script = """
            import json, os, socket, sys, time
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(sys.argv[1])
            f = s.makefile('rwb', buffering=0)
            f.readline()
            req = {"id":"1","method":"budget.acquire","params":{"checkout":"/tmp/p","kind":sys.argv[2],"label":sys.argv[3],"pid":os.getpid()}}
            f.write((json.dumps(req) + "\\n").encode())
            if sys.argv[4] == "wait":
                resp = json.loads(f.readline().decode())
                assert resp["ok"], resp
            time.sleep(60)
            """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", script, socketPath, kind, label, waitsForAnswer ? "wait" : "send"]
        try proc.run()
        return proc
    }

    private func queuedLabels(_ coordinator: BudgetCoordinator) async -> [String] {
        await coordinator.status().queue.map(\.label)
    }

    private func leaseLabels(_ coordinator: BudgetCoordinator) async -> [String] {
        await coordinator.status().leases.map(\.label)
    }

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

    private func readBudgetLog(in directory: URL) throws -> [BudgetLogRecord] {
        let lines = TelemetryLog.lastLines(
            in: directory, count: 100, fileName: BudgetLogRecord.fileName, keepRotated: BudgetLogRecord.keepRotated)
        let decoder = JSONCoding.decoder()
        return try lines.map { try decoder.decode(BudgetLogRecord.self, from: Data($0.utf8)) }
    }

    private func makeLog(in logDir: URL) -> TelemetryLog {
        TelemetryLog(
            directory: logDir,
            fileName: BudgetLogRecord.fileName,
            keepRotated: BudgetLogRecord.keepRotated,
            maxBytes: BudgetLogRecord.maxBytes)
    }

    @Test func aFastWaiterGoesAheadOfAnEarlierDefaultWaiterAndAFullRoomAdmitsOneAheadOfTheNext() async throws {
        let dir = try TemporaryTree.directory(named: "budget-lanes")
        let probes = MutableProbes { $0.physicalMb = 5_000 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        let events = WaitingEvents()

        let firstConnection = UUID()
        let first = try await admit(
            coordinator, acquireParams(checkout: dir, label: "l1", lane: .fast, pid: 70_001),
            connectionId: firstConnection)
        #expect(first.lane == .fast)
        _ = await coordinator.status()

        let defaultTask = acquiring(
            coordinator, acquireParams(checkout: dir, label: "default-waiter", pid: 70_002),
            sendEvent: events.sink)
        let sawRoom = try await eventually(within: .seconds(3)) {
            events.sawReason(BudgetWaitReason(reason: .room, roomMb: 1_702))
        }
        #expect(sawRoom)

        let fastConnection = UUID()
        let fastTask = acquiring(
            coordinator, acquireParams(checkout: dir, label: "fast-waiter", lane: .fast, pid: 70_003),
            connectionId: fastConnection)
        let fastQueued = try await eventually(within: .seconds(3)) {
            await queuedLabels(coordinator) == ["default-waiter", "fast-waiter"]
        }
        #expect(fastQueued)
        let secondDefaultTask = acquiring(
            coordinator, acquireParams(checkout: dir, label: "second-default", pid: 70_004))
        let allQueued = try await eventually(within: .seconds(3)) {
            await queuedLabels(coordinator) == ["default-waiter", "fast-waiter", "second-default"]
        }
        #expect(allQueued)

        try await coordinator.release(leaseId: first.leaseId, connectionId: firstConnection)
        let fastGoesFirst = try await eventually(within: .seconds(3)) {
            let status = await coordinator.status()
            return status.leases.map(\.label) == ["fast-waiter"]
                && status.queue.map(\.label) == ["default-waiter", "second-default"]
        }
        #expect(fastGoesFirst)

        guard case .admitted(let fast) = try await answer(of: fastTask) else {
            Issue.record("expected fast-waiter to be admitted")
            return
        }
        #expect(fast.lane == .fast)

        try await coordinator.release(leaseId: fast.leaseId, connectionId: fastConnection)
        let oneFits = try await eventually(within: .seconds(3)) {
            let status = await coordinator.status()
            return status.leases.map(\.label) == ["default-waiter"] && status.queue.map(\.label) == ["second-default"]
        }
        #expect(oneFits)

        await coordinator.stop()
        _ = try await answer(of: defaultTask)
        #expect(try await answer(of: secondDefaultTask) == .disconnected)
    }

    @Test func theIdleLaneWaitsForSpareCpuAndStartsOnceItHasStayedIdle() async throws {
        let dir = try TemporaryTree.directory(named: "budget-cpu")
        let start = Self.fixedNow
        let probes = MutableProbes {
            $0.cpuTicks = BudgetCpuTicks(idle: 100, nice: 0, system: 100, user: 800)
            $0.now = start
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        let events = WaitingEvents()

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "running", pid: 70_001))
        let first = await coordinator.status()
        #expect(first.cpuIdlePercent == nil)
        #expect(first.cpuSpare)

        probes.state.withLock {
            $0.cpuTicks = BudgetCpuTicks(idle: 110, nice: 0, system: 100, user: 890)
            $0.now = start.addingTimeInterval(1)
        }
        let busy = await coordinator.status()
        #expect(busy.cpuIdlePercent == 10.0)
        #expect(!busy.cpuSpare)

        let idleTask = acquiring(
            coordinator, acquireParams(checkout: dir, label: "background", lane: .idle, pid: 70_002),
            sendEvent: events.sink)
        let sawBusy = try await eventually(within: .seconds(3)) {
            events.sawReason(BudgetWaitReason(cpuIdlePercent: 10.0, reason: .cpuBusy))
        }
        #expect(sawBusy)

        probes.state.withLock {
            $0.cpuTicks = BudgetCpuTicks(idle: 209, nice: 0, system: 100, user: 891)
            $0.now = start.addingTimeInterval(2)
        }
        let quiet = await coordinator.status()
        #expect(quiet.cpuIdlePercent == 99.0)
        #expect(!quiet.cpuSpare)
        #expect(quiet.queue.map(\.label) == ["background"])

        probes.state.withLock {
            $0.cpuTicks = BudgetCpuTicks(idle: 308, nice: 0, system: 100, user: 892)
            $0.now = start.addingTimeInterval(12)
        }
        #expect(!(await coordinator.status().cpuSpare))
        probes.state.withLock {
            $0.cpuTicks = BudgetCpuTicks(idle: 407, nice: 0, system: 100, user: 893)
            $0.now = start.addingTimeInterval(22)
        }
        let almost = await coordinator.status()
        #expect(!almost.cpuSpare)
        #expect(almost.queue.map(\.label) == ["background"])

        probes.state.withLock {
            $0.cpuTicks = BudgetCpuTicks(idle: 506, nice: 0, system: 100, user: 894)
            $0.now = start.addingTimeInterval(32)
        }
        #expect(await coordinator.status().cpuSpare)
        guard case .admitted(let admitted) = try await answer(of: idleTask) else {
            Issue.record("expected the idle run to start once CPU stayed spare")
            return
        }
        #expect(admitted.lane == .idle)
    }

    @Test func swappingHoldsTheDefaultLaneUntilSwapTrafficStaysQuietAndNeverHoldsFast() async throws {
        let dir = try TemporaryTree.directory(named: "budget-swap")
        let start = Self.fixedNow
        let probes = MutableProbes {
            $0.now = start
            $0.swapTrafficBytes = 0
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        let events = WaitingEvents()

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "running", pid: 70_001))
        let first = await coordinator.status()
        #expect(first.swapMbPerSecond == nil)
        #expect(!first.swapping)

        probes.state.withLock {
            $0.swapTrafficBytes = 80 * 1_048_576
            $0.now = start.addingTimeInterval(1)
        }
        let swapping = await coordinator.status()
        #expect(swapping.swapMbPerSecond == 80.0)
        #expect(swapping.swapping)

        let defaultTask = acquiring(
            coordinator, acquireParams(checkout: dir, label: "waits", pid: 70_002), sendEvent: events.sink)
        let sawSwapping = try await eventually(within: .seconds(3)) {
            events.sawReason(BudgetWaitReason(reason: .swapping, swapMbPerSecond: 80.0))
        }
        #expect(sawSwapping)
        let fast = try await admit(
            coordinator, acquireParams(checkout: dir, label: "fast", lane: .fast, pid: 70_003))
        #expect(fast.lane == .fast)

        probes.state.withLock { $0.now = start.addingTimeInterval(2) }
        let stillOn = await coordinator.status()
        #expect(stillOn.swapMbPerSecond == 0.0)
        #expect(stillOn.swapping)
        #expect(await queuedLabels(coordinator) == ["waits"])

        probes.state.withLock { $0.now = start.addingTimeInterval(40) }
        #expect(await !coordinator.status().swapping)
        #expect(await queuedLabels(coordinator) == ["waits"])

        probes.state.withLock { $0.now = start.addingTimeInterval(41) }
        #expect(await !coordinator.status().swapping)
        guard case .admitted(let admitted) = try await answer(of: defaultTask) else {
            Issue.record("expected the default run to start once swap traffic stayed quiet")
            return
        }
        #expect(admitted.lane == .default)
    }

    @Test func criticalPressureHoldsEvenALoneRunAndTheFirstAcquireAfterIdleSamplesBeforeDeciding() async throws {
        let dir = try TemporaryTree.directory(named: "budget-critical")
        let probes = MutableProbes { $0.pressureLevel = 4 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        let events = WaitingEvents()
        #expect(probes.machineReads == 0)

        let start = Self.fixedNow

        let task = acquiring(
            coordinator, acquireParams(checkout: dir, label: "gated", pid: 70_001), sendEvent: events.sink)
        let sawCritical = try await eventually(within: .seconds(3)) {
            events.sawReason(BudgetWaitReason(pressureLevel: 4, reason: .critical))
        }
        #expect(sawCritical)
        #expect(probes.machineReads == 1)

        probes.state.withLock {
            $0.now = start.addingTimeInterval(9)
            $0.pressureLevel = 1
        }
        let held = await coordinator.status()
        #expect(held.critical)
        #expect(held.queue.map(\.label) == ["gated"])

        probes.advance(to: start.addingTimeInterval(10))
        let status = await coordinator.status()
        #expect(!status.critical)
        guard case .admitted = try await answer(of: task) else {
            Issue.record("expected the lone run to start once pressure cleared")
            return
        }
    }

    @Test func aWarmupEndsStableOnceTheTrailingWindowHoldsEvenWhenTheOpeningReadingIsOlderThanTheWindow() async throws {
        let dir = try TemporaryTree.directory(named: "budget-stable")
        let logDir = dir.appending(path: "logs/daemon")
        let start = Self.fixedNow
        let probes = MutableProbes { $0.now = start }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))

        let root: pid_t = 70_100
        probes.startRoot(root, mb: 0)
        let connection = UUID()
        let params = acquireParams(checkout: dir, label: "suite", pid: root)
        let lease = try await admit(
            coordinator, params, connectionId: connection)
        probes.startRoot(root, mb: 1_500)

        probes.advance(to: start.addingTimeInterval(1))
        let opened = try #require(await coordinator.status().leases.first)
        #expect(opened.warming)
        #expect(opened.peakMb == 1_500)
        #expect(opened.chargeMb == 2_048)

        probes.state.withLock {
            $0.megabytes[root] = 1_200
            $0.now = start.addingTimeInterval(11.5)
        }
        #expect(try #require(await coordinator.status().leases.first).warming)

        probes.advance(to: start.addingTimeInterval(12))
        let warmed = try #require(await coordinator.status().leases.first)
        #expect(!warmed.warming)
        #expect(warmed.peakMb == 1_500)
        #expect(warmed.chargeMb == 1_500)

        try await coordinator.release(leaseId: lease.leaseId, connectionId: connection)
        let record = try #require(try readBudgetLog(in: logDir).last)
        #expect(record.event == .released)
        #expect(record.warmupEnd == .stable)
        #expect(record.warmupSeconds == 12)
        #expect(record.peakMb == 1_500)
        #expect(record.holdSeconds == 12)
    }

    @Test func aWarmupEndsCappedWhenReadingsKeepSwinging() async throws {
        let dir = try TemporaryTree.directory(named: "budget-capped")
        let logDir = dir.appending(path: "logs/daemon")
        let start = Self.fixedNow
        let probes = MutableProbes { $0.now = start }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))

        let root: pid_t = 70_101
        probes.startRoot(root, mb: 0)
        let connection = UUID()
        let lease = try await admit(
            coordinator, acquireParams(checkout: dir, label: "swinging", lane: .fast, pid: root),
            connectionId: connection)

        let readings: [(seconds: Double, mb: Int)] = [(1, 3_000), (2.5, 1_000), (4, 3_000), (6, 1_000), (29, 1_000)]
        for reading in readings {
            probes.startRoot(root, mb: reading.mb)
            probes.advance(to: start.addingTimeInterval(reading.seconds))
            #expect(try #require(await coordinator.status().leases.first).warming)
        }
        probes.startRoot(root, mb: 3_000)
        probes.advance(to: start.addingTimeInterval(30))
        let capped = try #require(await coordinator.status().leases.first)
        #expect(!capped.warming)
        #expect(capped.chargeMb == 3_000)

        try await coordinator.release(leaseId: lease.leaseId, connectionId: connection)
        let record = try #require(try readBudgetLog(in: logDir).last)
        #expect(record.warmupEnd == .capped)
        #expect(record.warmupSeconds == 30)
    }

    @Test func aLeaseThatEndsWhileWarmingRecordsEndedAndAWarmedPeakNeverDecreases() async throws {
        let dir = try TemporaryTree.directory(named: "budget-ended")
        let logDir = dir.appending(path: "logs/daemon")
        let start = Self.fixedNow
        let probes = MutableProbes { $0.now = start }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))

        let warmingRoot: pid_t = 70_102
        probes.startRoot(warmingRoot, mb: 0)
        let warmingConnection = UUID()
        let warming = try await admit(
            coordinator, acquireParams(checkout: dir, label: "short", pid: warmingRoot),
            connectionId: warmingConnection)
        probes.startRoot(warmingRoot, mb: 2_500)
        probes.advance(to: start.addingTimeInterval(1))
        _ = await coordinator.status()
        probes.advance(to: start.addingTimeInterval(3))
        try await coordinator.release(leaseId: warming.leaseId, connectionId: warmingConnection)
        let ended = try #require(try readBudgetLog(in: logDir).last)
        #expect(ended.warmupEnd == .ended)
        #expect(ended.warmupSeconds == 3)
        #expect(ended.peakMb == 2_500)

        let steadyRoot: pid_t = 70_103
        probes.startRoot(steadyRoot, mb: 0)
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "long", pid: steadyRoot))
        probes.startRoot(steadyRoot, mb: 3_000)
        probes.advance(to: start.addingTimeInterval(4))
        _ = await coordinator.status()
        probes.advance(to: start.addingTimeInterval(9))
        _ = await coordinator.status()
        probes.advance(to: start.addingTimeInterval(14))
        let warmed = try #require(await coordinator.status().leases.first)
        #expect(!warmed.warming)
        #expect(warmed.peakMb == 3_000)

        probes.state.withLock {
            $0.megabytes[steadyRoot] = 1_000
            $0.now = start.addingTimeInterval(21)
        }
        let lower = await coordinator.status()
        #expect(lower.leases.first?.peakMb == 3_000)
        #expect(lower.leases.first?.chargeMb == 3_000)

        probes.state.withLock {
            $0.running[steadyRoot] = nil
            $0.now = start.addingTimeInterval(22)
        }
        let exited = await coordinator.status()
        #expect(exited.leases.first?.peakMb == 3_000)
        #expect(exited.leases.first?.chargeMb == 3_000)
        #expect(exited.pendingMb == 3_000)
    }

    @Test func aRecycledRootPidReadsZeroAndAnUnreadableTableKeepsTheLastReading() async throws {
        let dir = try TemporaryTree.directory(named: "budget-identity")
        let probes = MutableProbes {
            $0.devServerRoots = [9_001]
            $0.megabytes[9_001] = 1_500
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let root: pid_t = 70_104
        probes.startRoot(root, mb: 0)
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "tree", pid: root))
        probes.startRoot(root, mb: 1_000)
        let measured = await coordinator.status()
        #expect(measured.devServerMb == 1_500)
        #expect(measured.governedMb == 2_048 + 1_500)
        #expect(measured.pendingMb == 2_048 - 1_000)

        probes.state.withLock {
            $0.footprintsUnreadable = true
            $0.megabytes[9_001] = 0
            $0.megabytes[root] = 0
        }
        let unreadable = await coordinator.status()
        #expect(unreadable.devServerMb == 1_500)
        #expect(unreadable.pendingMb == 2_048 - 1_000)

        probes.state.withLock {
            $0.footprintsUnreadable = false
            $0.running[root] = ProcessIdentity(pid: root, startMicroseconds: 9, startSeconds: 9, uniqueID: 9)
            $0.megabytes[root] = 7_000
        }
        let recycled = await coordinator.status()
        #expect(recycled.leases.first?.peakMb == 1_000)
        #expect(recycled.pendingMb == 2_048)
    }

    @Test func pendingMemoryShrinksAsReadingsArriveAndHeadroomFollowsIt() async throws {
        let dir = try TemporaryTree.directory(named: "budget-pending")
        let probes = MutableProbes()
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let root: pid_t = 70_105
        probes.startRoot(root, mb: 0)
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "growing", pid: root))
        probes.startRoot(root, mb: 1_000)
        let early = await coordinator.status()
        #expect(early.pendingMb == 1_048)
        #expect(early.headroomMb == 32_768 - 10_000 - 1_048 - 3_276)
        #expect(early.occupiedMb == 10_000)
        #expect(early.thresholdMb == 24_576)
        #expect(early.roomMb == 24_576 - 2_048)

        probes.state.withLock { $0.megabytes[root] = 5_000 }
        let grown = await coordinator.status()
        #expect(grown.pendingMb == 0)
        #expect(grown.leases.first?.chargeMb == 5_000)
        #expect(grown.headroomMb == 32_768 - 10_000 - 3_276)
        #expect(grown.governedMb == 5_000)
    }

    @Test func aMemoryReadThatFailedLeavesOccupiedAndHeadroomAbsent() async throws {
        let dir = try TemporaryTree.directory(named: "budget-unread-memory")
        let probes = MutableProbes {
            $0.freeDiskMb = nil
            $0.occupiedMb = nil
            $0.pressureLevel = nil
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let status = await coordinator.status()
        #expect(status.occupiedMb == nil)
        #expect(status.headroomMb == nil)
        #expect(status.freeDiskMb == nil)
        #expect(status.pressureLevel == nil)
        #expect(status.roomMb == status.thresholdMb)
        #expect(!status.critical)
        #expect(status.cpuSpare)
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "unmeasured", pid: 70_001))
    }

    @Test func statusReusesASampleUnderTheReuseWindowAndADevServerChangeMakesItStale() async throws {
        let dir = try TemporaryTree.directory(named: "budget-reuse")
        let probes = MutableProbes {
            $0.devServerRoots = [9_001]
            $0.megabytes[9_001] = 1_500
        }
        let cadence = BudgetCadence(statusReuse: .seconds(3_600), steady: .seconds(3_600), warming: .seconds(3_600))
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(cadence: cadence))

        #expect(await coordinator.status().devServerMb == 1_500)
        probes.state.withLock {
            $0.devServerRoots = []
        }
        #expect(await coordinator.status().devServerMb == 1_500)
        #expect(probes.machineReads == 1)

        await coordinator.devServersChanged()
        #expect(probes.machineReads == 1)
        #expect(await coordinator.status().devServerMb == 0)
        #expect(probes.machineReads == 2)
    }

    @Test func aDevServerChangeWithALeaseLiveResamplesWithoutAnyoneAsking() async throws {
        let dir = try TemporaryTree.directory(named: "budget-dev-change")
        let probes = MutableProbes()
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "live", pid: 70_001))
        let before = probes.machineReads
        await coordinator.devServersChanged()
        let resampled = try await eventually(within: .seconds(3)) { probes.machineReads > before }
        #expect(resampled)
    }

    @Test func noTimerRunsWithoutALeaseOrAWaiterAndTheTimerRestartsWhenALeaseWarmsAgain() async throws {
        let dir = try TemporaryTree.directory(named: "budget-cadence")
        let probes = MutableProbes()
        let coordinator = directCoordinator(
            in: dir, probes: probes.makeProbes(cadence: Self.liveCadence))

        _ = await coordinator.status()
        let idleReads = probes.machineReads
        let ticked = try await eventually(within: .milliseconds(300)) { probes.machineReads != idleReads }
        #expect(!ticked)

        let connection = UUID()
        let first = try await admit(
            coordinator, acquireParams(checkout: dir, label: "first", pid: 70_001), connectionId: connection)
        let afterFirst = probes.machineReads
        let warmingTicks = try await eventually(within: .seconds(3)) { probes.machineReads >= afterFirst + 4 }
        #expect(warmingTicks)

        let beforeRelease = probes.machineReads
        try await coordinator.release(leaseId: first.leaseId, connectionId: connection)
        let tickedAfterRelease = try await eventually(within: .milliseconds(400)) {
            probes.machineReads >= beforeRelease + 3
        }
        #expect(!tickedAfterRelease)

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "second", pid: 70_002))
        let resumedFrom = probes.machineReads
        let resumed = try await eventually(within: .seconds(3)) { probes.machineReads >= resumedFrom + 4 }
        #expect(resumed)
    }

    @Test func aTimerThatStoppedBecauseTheLastHolderExitedStartsAgainForTheNextLease() async throws {
        let dir = try TemporaryTree.directory(named: "budget-timer-restart")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        try seed([restoredRow(holder: holder.identity, pid: holder.pid, root: holder.identity)], in: dir)
        let probes = MutableProbes()
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(cadence: Self.liveCadence))
        await coordinator.restore()
        #expect(try await eventually(within: .seconds(3)) { probes.machineReads >= 2 })

        try await holders.end(holder.pid)
        let reclaimed = try await eventually(within: .seconds(5)) { await coordinator.status().leases.isEmpty }
        #expect(reclaimed)
        let stoppedAt = probes.machineReads
        #expect(!(try await eventually(within: .milliseconds(400)) { probes.machineReads >= stoppedAt + 3 }))

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "next", pid: 70_001))
        let resumedFrom = probes.machineReads
        let resumed = try await eventually(within: .seconds(3)) { probes.machineReads >= resumedFrom + 4 }
        #expect(resumed)
    }

    @Test func warmedLeasesSampleSlowlyAndAQueuedWaiterBringsBackTheFastCadence() async throws {
        let dir = try TemporaryTree.directory(named: "budget-steady")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        try seed([restoredRow(holder: holder.identity, lane: .default, pid: holder.pid)], in: dir)
        let probes = MutableProbes()
        let cadence = BudgetCadence(statusReuse: .zero, steady: .milliseconds(400), warming: .milliseconds(20))
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(cadence: cadence))
        await coordinator.restore()

        let firstSample = try await eventually(within: .seconds(3)) { probes.machineReads >= 1 }
        #expect(firstSample)
        let steadyFrom = probes.machineReads
        let tickedFast = try await eventually(within: .milliseconds(300)) {
            probes.machineReads - steadyFrom >= 3
        }
        #expect(!tickedFast)

        probes.state.withLock { $0.pressureLevel = 4 }
        let sawCritical = try await eventually(within: .seconds(3)) { await coordinator.status().critical }
        #expect(sawCritical)
        let queuedFrom = probes.machineReads
        let waiter = Task {
            try await coordinator.acquire(
                params: acquireParams(checkout: dir, label: "blocked", pid: 70_001),
                connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
        }
        let fast = try await eventually(within: .seconds(3)) { probes.machineReads >= queuedFrom + 6 }
        #expect(fast)

        await coordinator.stop()
        #expect(try await answer(of: waiter) == .disconnected)
        try await holders.end(holder.pid)
    }

    @Test func aHoldRootsAtTheHolderWhenItsPidIsLaunchdTheDaemonADaemonAncestorOrADevServerRootOrUnderOne()
        async throws
    {
        let dir = try TemporaryTree.directory(named: "budget-root")
        let probes = MutableProbes {
            $0.ancestorPids[4_242] = [500, 600]
            $0.ancestorPids[9_050] = [9_001]
            $0.daemonPid = 4_242
            $0.devServerRoots = [9_001]
            $0.sampleStepSeconds = 1
        }
        let coordinator = directCoordinator(
            in: dir, probes: probes.makeProbes(processIdentity: { Self.fakeIdentity($0) }))

        let cases: [(label: String, pid: pid_t, holder: pid_t?, root: pid_t, measured: Bool)] = [
            ("normal", 700, 70_002, 700, true),
            ("launchd", 1, 70_003, 70_003, true),
            ("daemon", 4_242, 70_004, 70_004, true),
            ("ancestor", 600, 70_005, 70_005, true),
            ("both-barred", 500, 4_242, 500, false),
            ("dev-root", 9_001, 70_010, 70_010, true),
            ("under-dev-root", 9_050, 70_011, 70_011, true),
        ]
        var results: [String: BudgetAcquireResult] = [:]
        for item in cases {
            results[item.label] = try await admitOnRatedSample(
                coordinator,
                acquireParams(
                    checkout: dir, holderPid: item.holder, label: item.label, lane: .fast, pid: item.pid))
        }

        let status = await coordinator.status()
        #expect(status.leases.map(\.pid) == cases.map { Int($0.root) })
        let rows = try #require(try onDisk(dir)).leases
        #expect(rows.map(\.root) == cases.map { $0.measured ? Self.fakeIdentity($0.root) : nil })
        #expect(rows.map(\.lane) == cases.map { _ in BudgetLane.fast })
        #expect(rows.map(\.lease.leaseId) == cases.compactMap { results[$0.label]?.leaseId })
    }

    @Test func aRestoredLeaseWithNoPeakStartsWarmingAndItsPeakStartsAtItsFirstReading() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restore-warming")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let root = try holders.spawn()
        let row = restoredRow(
            holder: holder.identity, label: "restored", lane: .fast, leaseId: "restored-1", pid: root.pid,
            root: root.identity)
        try seed([row], in: dir)
        let probes = MutableProbes()
        probes.state.withLock {
            $0.running[root.pid] = root.identity
            $0.megabytes[root.pid] = 800
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        await coordinator.restore()

        let status = await coordinator.status()
        let lease = try #require(status.leases.first)
        #expect(lease.lane == .fast)
        #expect(lease.warming)
        #expect(lease.peakMb == 800)
        #expect(lease.chargeMb == BudgetPolicy.tuning(for: .fast).placeholderMb)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [row]))

        try await holders.end(holder.pid, root.pid)
    }

    @Test func aRestoredLeaseResumesItsPeakAndWarmsUpFromTheMomentOfRestore() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restore-peak")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let root = try holders.spawn()
        let start = Self.fixedNow
        let row = restoredRow(
            holder: holder.identity, label: "restored", lane: .fast, leaseId: "restored-1", peakMb: 900,
            pid: root.pid, root: root.identity)
        try seed([row], in: dir)
        let probes = MutableProbes { $0.now = start }
        probes.state.withLock {
            $0.running[root.pid] = root.identity
            $0.megabytes[root.pid] = 700
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        await coordinator.restore()

        probes.advance(to: start.addingTimeInterval(1))
        let warming = try #require(await coordinator.status().leases.first)
        #expect(warming.warming)
        #expect(warming.peakMb == 900)
        #expect(warming.chargeMb == BudgetPolicy.tuning(for: .fast).placeholderMb)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [row]))

        probes.advance(to: start.addingTimeInterval(3))
        let warmed = try #require(await coordinator.status().leases.first)
        #expect(!warmed.warming)
        #expect(warmed.peakMb == 900)
        #expect(warmed.chargeMb == 900)
        #expect(try onDisk(dir)?.leases.map(\.peakMb) == [900])

        try await holders.end(holder.pid, root.pid)
    }

    @Test func aRestoredLeaseChargesItsPersistedPeakWhenThatPassesThePlaceholder() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restore-big-peak")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let root = try holders.spawn()
        try seed(
            [
                restoredRow(
                    holder: holder.identity, lane: .default, leaseId: "big", peakMb: 3_000, pid: root.pid,
                    root: root.identity)
            ], in: dir)
        let probes = MutableProbes()
        probes.state.withLock {
            $0.running[root.pid] = root.identity
            $0.megabytes[root.pid] = 100
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        await coordinator.restore()

        let lease = try #require(await coordinator.status().leases.first)
        #expect(lease.warming)
        #expect(lease.peakMb == 3_000)
        #expect(lease.chargeMb == 3_000)

        try await holders.end(holder.pid, root.pid)
    }

    @Test func aLeaseWhoseWarmupEndedAtAPeakRestoresChargedAtThatPeak() async throws {
        let dir = try TemporaryTree.directory(named: "budget-peak-round-trip")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let root = try holders.spawn()
        let start = Self.fixedNow
        let probes = MutableProbes { $0.now = start }
        probes.state.withLock {
            $0.running[root.pid] = root.identity
            $0.megabytes[root.pid] = 3_000
        }

        let first = directCoordinator(in: dir, probes: probes.makeProbes())
        _ = try await admit(
            first, acquireParams(checkout: dir, holderPid: holder.pid, label: "built", lane: .fast, pid: root.pid))
        #expect(try onDisk(dir)?.leases.map(\.peakMb) == [nil])

        probes.advance(to: start.addingTimeInterval(1))
        #expect(try #require(await first.status().leases.first).warming)
        probes.advance(to: start.addingTimeInterval(3))
        let warmed = try #require(await first.status().leases.first)
        #expect(!warmed.warming)
        #expect(try onDisk(dir)?.leases.map(\.peakMb) == [3_000])
        await first.stop()

        probes.state.withLock { $0.megabytes[root.pid] = 100 }
        let second = directCoordinator(in: dir, probes: probes.makeProbes())
        await second.restore()
        let restored = try #require(await second.status().leases.first)
        #expect(restored.warming)
        #expect(restored.peakMb == 3_000)
        #expect(restored.chargeMb == 3_000)

        try await holders.end(holder.pid, root.pid)
    }

    @Test func aRestoredLeaseWithALaneAndNoRootStaysUnmeasuredAndJoinsNothing() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restore-unmeasured")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let other = try holders.spawn()
        try seed(
            [restoredRow(holder: holder.identity, lane: .fast, leaseId: "unmeasured", pid: 1)], in: dir)
        let probes = MutableProbes { $0.sampleStepSeconds = 1 }
        probes.state.withLock {
            $0.running[holder.pid] = holder.identity
            $0.megabytes[holder.pid] = 800
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        await coordinator.restore()

        let restored = try #require(await coordinator.status().leases.first)
        #expect(restored.leaseId == "unmeasured")
        #expect(restored.pid == 1)
        #expect(restored.peakMb == nil)
        #expect(restored.chargeMb == BudgetPolicy.tuning(for: .fast).placeholderMb)

        let fromHoldersTree = try await admitOnRatedSample(
            coordinator, acquireParams(checkout: dir, holderPid: other.pid, label: "fresh", pid: holder.pid))
        #expect(fromHoldersTree.joinedAncestorPid == nil)
        #expect(await leaseLabels(coordinator) == ["unmeasured", "fresh"])

        try await holders.end(holder.pid, other.pid)
    }

    @Test func aRestoredLeaseWithNeitherALaneNorARootRootsAtItsHolder() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restore-older-row")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let other = try holders.spawn()
        let identity = holder.identity
        let olderRow =
            #"{"leases":[{"holder":{"pid":\#(identity.pid),"startMicroseconds":\#(identity.startMicroseconds),"startSeconds":\#(identity.startSeconds),"uniqueID":\#(identity.uniqueID ?? 0)},"lease":{"backfill":true,"checkout":"/tmp/p","kind":"test","label":"older","leaseId":"older-1","memoryMb":4000,"pid":4242,"startedAt":"2025-07-18T19:46:40.000Z","workers":3}}]}"#
        try Data(olderRow.utf8).write(to: leasesFile(in: dir))
        let decodedRow = PersistedBudgetLease(
            holder: identity, lane: .default,
            lease: PersistedLeaseDetails(
                checkout: "/tmp/p", kind: "test", label: "older", leaseId: "older-1", pid: 4_242,
                startedAt: Self.fixedNow),
            root: identity)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [decodedRow]))

        let probes = MutableProbes()
        probes.state.withLock {
            $0.running[holder.pid] = identity
            $0.megabytes[holder.pid] = 2_500
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        await coordinator.restore()

        let restored = BudgetLeaseInfo(
            chargeMb: 2_500, checkout: "/tmp/p", kind: "test", label: "older", lane: .default,
            leaseId: "older-1", peakMb: 2_500, pid: 4_242, startedAt: Self.fixedNow, warming: true)
        #expect(await coordinator.status().leases == [restored])

        probes.state.withLock { $0.megabytes[holder.pid] = 1_200 }
        #expect(await coordinator.status().leases == [restored])

        let fromHoldersTree = try await admit(
            coordinator, acquireParams(checkout: dir, holderPid: other.pid, label: "fresh", pid: holder.pid))
        #expect(
            fromHoldersTree
                == BudgetAcquireResult(joinedAncestorPid: 4_242, lane: .default, leaseId: "older-1"))
        #expect(await leaseLabels(coordinator) == ["older"])

        try await holders.end(holder.pid, other.pid)
    }

    @Test func fifoOverRealSocketsAdmitsLanesInPriorityOrderWhenAGateOpens() async throws {
        let logDir = try TemporaryTree.directory(named: "budget-socket-log")
        let probes = MutableProbes {
            $0.pressureLevel = 4
        }
        let env = try await startBudgetServer(
            probes: probes.makeProbes(cadence: Self.liveCadence), log: makeLog(in: logDir))

        let labels: [(String, BudgetLane)] = [("idle-run", .idle), ("default-run", .default), ("fast-run", .fast)]
        var tasks: [Task<BudgetAcquireResult, Error>] = []
        for (label, lane) in labels {
            let client = socketClient(env.socketPath)
            tasks.append(
                acquireOverSocket(
                    client,
                    BudgetAcquireParams(
                        checkout: "/tmp/p", kind: "test", label: label, lane: lane, pid: Int(getpid()))))
            let queued = try await eventually(within: .seconds(3)) {
                await env.coordinator.status().queue.count == tasks.count
            }
            #expect(queued)
        }

        probes.state.withLock {
            $0.now = Self.fixedNow.addingTimeInterval(BudgetPolicy.criticalHoldSeconds)
            $0.pressureLevel = 1
        }
        var granted: [BudgetAcquireResult] = []
        for task in tasks { granted.append(try await answer(of: task)) }
        #expect(granted.map(\.lane) == [.idle, .default, .fast])

        let admitted = try readBudgetLog(in: logDir).filter { $0.event == .admitted }
        #expect(admitted.map(\.label) == ["fast-run", "default-run", "idle-run"])
        #expect(admitted.map(\.queueDepth) == [0, 0, 0])
    }

    @Test func aBudgetServersCleanupReclaimsEveryClosedClientsLeaseBeforeTheScopeEnds() async throws {
        let served = OSAllocatedUnfairLock<BudgetCoordinator?>(initialState: nil)
        onTeardown {
            guard let coordinator = served.withLock({ $0 }) else { return }
            #expect(await coordinator.status().leases.map(\.label) == [])
        }

        let env = try await startBudgetServer(probes: MutableProbes().makeProbes())
        served.withLock { $0 = env.coordinator }
        let client = socketClient(env.socketPath)
        let lease = acquireOverSocket(
            client, BudgetAcquireParams(checkout: "/tmp/p", kind: "test", label: "held", pid: Int(getpid())))
        _ = try await answer(of: lease)
        #expect(await leaseLabels(env.coordinator) == ["held"])
    }

    @Test func sigkillOfLeasedProcessImmediatelyReclaimsLeaseAndAdmitsWaiter() async throws {
        let probes = MutableProbes { $0.physicalMb = 4_000 }
        let env = try await startBudgetServer(probes: probes.makeProbes())

        let proc = try spawnAcquiringClient(
            socketPath: env.socketPath, kind: "test", label: "victim", waitsForAnswer: true)
        let victimPid = proc.processIdentifier
        defer {
            if proc.isRunning { kill(victimPid, SIGKILL) }
        }

        let acquired = try await eventually(within: .seconds(5)) {
            await env.coordinator.status().leases.contains { $0.label == "victim" }
        }
        #expect(acquired)

        let waiter = socketClient(env.socketPath)
        let waiterTask = acquireOverSocket(
            waiter, BudgetAcquireParams(checkout: "/tmp/p", kind: "test", label: "after-kill", pid: Int(getpid())))
        let queued = try await eventually(within: .seconds(3)) {
            await queuedLabels(env.coordinator) == ["after-kill"]
        }
        #expect(queued)

        let readsBeforeKill = probes.machineReads
        kill(victimPid, SIGKILL)
        let waiterResult = try await answer(of: waiterTask)
        #expect(waiterResult.lane == .default)
        #expect(probes.machineReads - readsBeforeKill == 0)

        let status = await env.coordinator.status()
        #expect(status.leases.map(\.label) == ["after-kill"])
        #expect(status.queue.isEmpty)
        await waiter.close()
    }

    @Test func sigkillOfQueuedHeadWaiterRemovesItAndLeavesTheNextWaiterQueued() async throws {
        let probes = MutableProbes { $0.physicalMb = 4_000 }
        let env = try await startBudgetServer(probes: probes.makeProbes(cadence: Self.liveCadence))

        let holder = socketClient(env.socketPath)
        let held = try await holder.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p", kind: "test", label: "holder", pid: 70_601),
            expecting: BudgetAcquireResult.self)

        let proc = try spawnAcquiringClient(
            socketPath: env.socketPath, kind: "browser", label: "queued-victim", waitsForAnswer: false)
        let victimPid = proc.processIdentifier
        defer {
            if proc.isRunning { kill(victimPid, SIGKILL) }
        }

        let victimQueued = try await eventually(within: .seconds(5)) {
            await queuedLabels(env.coordinator) == ["queued-victim"]
        }
        #expect(victimQueued)

        let waiter2 = socketClient(env.socketPath)
        let waiter2Task = acquireOverSocket(
            waiter2, BudgetAcquireParams(checkout: "/tmp/p", kind: "test", label: "second", pid: 70_602))
        let bothQueued = try await eventually(within: .seconds(3)) {
            await queuedLabels(env.coordinator) == ["queued-victim", "second"]
        }
        #expect(bothQueued)

        kill(victimPid, SIGKILL)
        let onlySecond = try await eventually(within: .seconds(5)) {
            await queuedLabels(env.coordinator) == ["second"]
        }
        #expect(onlySecond)
        #expect(await leaseLabels(env.coordinator) == ["holder"])

        _ = try await holder.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: held.leaseId), expecting: WireEmpty.self)
        _ = try await holder.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: held.leaseId), expecting: WireEmpty.self)
        let admitted = try await answer(of: waiter2Task)
        #expect(admitted.lane == .default)

        await waiter2.close()
        await holder.close()
    }

    @Test func configureWakesAWaiterThePercentHeldAndRefusesAPercentOutOfRange() async throws {
        let probes = MutableProbes { $0.sampleStepSeconds = 1 }
        let env = try await startBudgetServer(probes: probes.makeProbes(cadence: Self.liveCadence))

        let client = socketClient(env.socketPath)
        let admitted = try await client.request(
            .budgetAcquire,
            params: BudgetAcquireParams(checkout: "/tmp/p", kind: "test", label: "first", pid: 70_701),
            expecting: BudgetAcquireResult.self)
        #expect(admitted.lane == .default)

        let cfg10 = try await client.request(
            .budgetConfigure, params: BudgetConfigureParams(sharePercent: 10),
            expecting: BudgetStatusResult.self)
        #expect(cfg10.sharePercent == 10)
        #expect(cfg10.thresholdMb == 3_276)
        #expect(try AtomicFile.load(BudgetConfigFile.self, from: env.configFile)?.sharePercent == 10)

        let bigWaiter = socketClient(env.socketPath)
        let bigTask = acquireOverSocket(
            bigWaiter, BudgetAcquireParams(checkout: "/tmp/p", kind: "build", label: "big", pid: 70_702))
        let bigQueued = try await eventually(within: .seconds(3)) {
            await queuedLabels(env.coordinator) == ["big"]
        }
        #expect(bigQueued)

        let cfg75 = try await client.request(
            .budgetConfigure, params: BudgetConfigureParams(sharePercent: 75),
            expecting: BudgetStatusResult.self)
        #expect(cfg75.sharePercent == 75)
        _ = try await answer(of: bigTask)

        let configBeforeRefusal = try Data(contentsOf: env.configFile)
        await #expect(throws: WireError.self) {
            _ = try await client.request(
                .budgetConfigure, params: BudgetConfigureParams(sharePercent: 5),
                expecting: BudgetStatusResult.self)
        }
        #expect(try Data(contentsOf: env.configFile) == configBeforeRefusal)
        #expect(await env.coordinator.status().sharePercent == 75)
        _ = try await client.request(
            .budgetConfigure, params: BudgetConfigureParams(sharePercent: 55),
            expecting: BudgetStatusResult.self)
        let reloaded = BudgetCoordinator(
            configFile: env.configFile, leasesFile: env.leasesFile, probes: probes.makeProbes())
        #expect(await reloaded.status().sharePercent == 55)
        await reloaded.stop()
        let reset = try await client.request(
            .budgetConfigure, params: BudgetConfigureParams(sharePercent: nil),
            expecting: BudgetStatusResult.self)
        #expect(reset.sharePercent == 75)

        await bigWaiter.close()
        await client.close()
    }

    @Test func aConfigFileAnOlderDaemonWroteReadsItsUsablePercentAsTheShare() async throws {
        let dir = try TemporaryTree.directory(named: "budget-old-config")
        try Data(#"{"usablePercent":55}"#.utf8).write(to: dir.appending(path: "budget.json"))
        let coordinator = directCoordinator(in: dir, probes: MutableProbes().makeProbes())
        #expect(await coordinator.status().sharePercent == 55)
    }

    @Test func detectsStoppedHeadWaiterAndEnforcesReleaseOwnershipAndAncestorJoin() async throws {
        let probes = MutableProbes {
            $0.ancestorPids[99_999] = [55_555]
            $0.physicalMb = 4_000
        }
        probes.startRoot(55_555, mb: 0)
        let env = try await startBudgetServer(
            probes: probes.makeProbes(cadence: Self.liveCadence, useLiveStoppedCheck: true))

        let holder = socketClient(env.socketPath)
        let lease = try await holder.request(
            .budgetAcquire,
            params: BudgetAcquireParams(checkout: "/tmp/p", kind: "test", label: "parent", pid: 55_555),
            expecting: BudgetAcquireResult.self)

        let intruder = socketClient(env.socketPath)
        await #expect(throws: WireError.self) {
            _ = try await intruder.request(
                .budgetRelease,
                params: BudgetReleaseParams(leaseId: lease.leaseId),
                expecting: WireEmpty.self)
        }

        let child = socketClient(env.socketPath)
        let joined = try await child.request(
            .budgetAcquire,
            params: BudgetAcquireParams(checkout: "/tmp/p", kind: "test", label: "child", pid: 99_999),
            expecting: BudgetAcquireResult.self)
        #expect(joined == BudgetAcquireResult(joinedAncestorPid: 55_555, lane: .default, leaseId: lease.leaseId))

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

        let stoppedWaiter = socketClient(env.socketPath)
        let waitTask = acquireOverSocket(
            stoppedWaiter,
            BudgetAcquireParams(checkout: "/tmp/p", kind: "browser", label: "stopped-head", pid: Int(sleeperPid)))
        let sawStopped = try await eventually(within: .seconds(3)) {
            let status = await env.coordinator.status()
            return status.queue.first?.label == "stopped-head" && status.queue.first?.stopped == true
        }
        #expect(sawStopped)

        _ = try await holder.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: lease.leaseId), expecting: WireEmpty.self)
        #expect(await queuedLabels(env.coordinator) == ["stopped-head"])
        await child.close()
        _ = try await answer(of: waitTask)
        await stoppedWaiter.close()
        await intruder.close()
        await holder.close()
    }

    @Test func diskLowWaitingEventFlagsRegisteredProjectForCleanupHint() async throws {
        let projectPath = canonicalProjectPath("/tmp")
        let probes = MutableProbes { state in
            state.freeDiskMb = 9_000
            state.registeredProjects = [projectPath]
        }
        let env = try await startBudgetServer(probes: probes.makeProbes(cadence: Self.liveCadence))

        let holder = socketClient(env.socketPath)
        let first = try await holder.request(
            .budgetAcquire,
            params: BudgetAcquireParams(checkout: projectPath, kind: "test", label: "first", pid: Int(getpid())),
            expecting: BudgetAcquireResult.self)

        let events = WaitingEvents()
        let waiter = socketClient(env.socketPath)
        let waitTask = acquireOverSocket(
            waiter, BudgetAcquireParams(checkout: projectPath, kind: "guardrails", label: "second", pid: 70_801)
        ) { name, frame in
            guard name == BudgetWireEvent.waiting else { return }
            events.sink(frame)
        }

        let gotDiskHint = try await eventually(within: .seconds(3)) {
            events.all.contains { $0.why.reason == .diskLow && $0.registeredCheckout == true }
        }
        #expect(gotDiskHint)

        _ = try await holder.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: first.leaseId), expecting: WireEmpty.self)
        _ = try await answer(of: waitTask)
        await waiter.close()
        await holder.close()
    }

    @Test func aDistinctHolderIsPersistedWhileStatusAndAncestorJoinsUseTheOwner() async throws {
        let dir = try TemporaryTree.directory(named: "budget-holder")
        let holders = Holders()
        defer { holders.killRemaining() }
        let owner = try holders.spawn()
        let holder = try holders.spawn()
        let probes = MutableProbes { $0.sampleStepSeconds = 1 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let firstParams = acquireParams(checkout: dir, holderPid: holder.pid, label: "first", pid: owner.pid)
        let first = try await admit(coordinator, firstParams)
        let row = PersistedBudgetLease(
            holder: holder.identity, lane: .default, lease: details(firstParams, first, pid: owner.pid),
            root: owner.identity)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [row]))
        #expect(await coordinator.status().leases.map(\.pid) == [Int(owner.pid)])

        let ownersChild: pid_t = 70_001
        let holdersChild: pid_t = 70_002
        probes.state.withLock {
            $0.ancestorPids[ownersChild] = [owner.pid]
            $0.ancestorPids[holdersChild] = [holder.pid]
        }
        let joined = try await admit(
            coordinator, acquireParams(checkout: dir, label: "child", pid: ownersChild))
        #expect(
            joined
                == BudgetAcquireResult(
                    joinedAncestorPid: Int(owner.pid), lane: .default, leaseId: first.leaseId))

        let unrelated = try await admitOnRatedSample(
            coordinator, acquireParams(checkout: dir, label: "holders-child", pid: holdersChild))
        #expect(unrelated.joinedAncestorPid == nil)
        #expect(await leaseLabels(coordinator) == ["first", "holders-child"])

        await coordinator.stop()
        try await holders.end(owner.pid, holder.pid)
    }

    @Test func releaseAndConnectionCloseRemoveTheirRowsFromTheFile() async throws {
        let dir = try TemporaryTree.directory(named: "budget-release")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let otherRoot = try holders.spawn()
        let probes = MutableProbes { $0.sampleStepSeconds = 1 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let releasedConnection = UUID()
        let closedConnection = UUID()
        let releasedParams = acquireParams(checkout: dir, holderPid: holder.pid, label: "released", pid: holder.pid)
        let released = try await admit(coordinator, releasedParams, connectionId: releasedConnection)
        let closedParams = acquireParams(checkout: dir, holderPid: holder.pid, label: "closed", pid: otherRoot.pid)
        let closed = try await admitOnRatedSample(coordinator, closedParams, connectionId: closedConnection)
        func row(
            _ params: BudgetAcquireParams, _ result: BudgetAcquireResult, peakMb: Int? = nil,
            root: (pid: pid_t, identity: ProcessIdentity)
        ) -> PersistedBudgetLease {
            PersistedBudgetLease(
                holder: holder.identity, lane: .default, lease: details(params, result, pid: root.pid),
                peakMb: peakMb, root: root.identity)
        }
        let releasedRow = row(releasedParams, released, peakMb: 0, root: holder)
        let closedRow = row(closedParams, closed, root: otherRoot)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [releasedRow, closedRow]))

        try await coordinator.release(leaseId: released.leaseId, connectionId: releasedConnection)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [closedRow]))

        await coordinator.connectionClosed(closedConnection)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: []))

        await coordinator.stop()
        try await holders.end(holder.pid, otherRoot.pid)
    }

    @Test func stopReleasesAQueuedWaiterAndEveryLaterMutationLeavesTheFileAndConfigAlone() async throws {
        let dir = try TemporaryTree.directory(named: "budget-sealed-mutations")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let probes = MutableProbes { $0.physicalMb = 4_000 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let connection = UUID()
        let params = acquireParams(checkout: dir, holderPid: holder.pid, label: "sealed", pid: holder.pid)
        let held = try await admit(coordinator, params, connectionId: connection)
        let sealed = BudgetLeasesFile(leases: [
            PersistedBudgetLease(
                holder: holder.identity, lane: .default, lease: details(params, held, pid: holder.pid),
                root: holder.identity)
        ])
        let waiterTask = acquiring(
            coordinator, acquireParams(checkout: dir, holderPid: holder.pid, label: "waiter", pid: 70_901))
        let queued = try await eventually(within: .seconds(3)) {
            await queuedLabels(coordinator) == ["waiter"]
        }
        #expect(queued)

        await coordinator.stop()
        #expect(try await answer(of: waiterTask) == .disconnected)
        try await coordinator.release(leaseId: held.leaseId, connectionId: connection)
        await coordinator.devServersChanged()
        await coordinator.restore()
        let lateAcquire = try await coordinator.acquire(
            params: params, connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
        #expect(lateAcquire == .disconnected)
        let refusal = try await #require(throws: WireError.self) {
            _ = try await coordinator.configure(sharePercent: 55)
        }
        #expect(
            refusal
                == WireError(
                    code: .daemonStarting, hint: "run: directa budget set --percent 55",
                    message: "the daemon is shutting down, so the machine budget was not changed"))
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "budget.json").path))
        #expect(try onDisk(dir) == sealed)

        await coordinator.connectionClosed(connection)
        let rewritten = try await eventually(within: .milliseconds(300)) { try onDisk(dir) != sealed }
        #expect(!rewritten)

        try await holders.end(holder.pid)
    }

    @Test func aRetriedAcquireFromARestoredHolderAdoptsItsLease() async throws {
        let dir = try TemporaryTree.directory(named: "budget-adopt")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let row = restoredRow(
            holder: holder.identity, label: "retried", lane: .fast, leaseId: "restored-1", pid: holder.pid,
            root: holder.identity)
        try seed([row], in: dir)
        let coordinator = directCoordinator(in: dir, probes: MutableProbes().makeProbes())
        await coordinator.restore()

        let connection = UUID()
        let adopted = try await admit(
            coordinator,
            acquireParams(checkout: dir, holderPid: holder.pid, label: "retried", lane: .default, pid: holder.pid),
            connectionId: connection)
        #expect(adopted == BudgetAcquireResult(lane: .fast, leaseId: "restored-1"))
        #expect(await leaseLabels(coordinator) == ["retried"])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [row]))

        await coordinator.connectionClosed(connection)
        #expect(await coordinator.status().leases.isEmpty)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: []))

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
            restoredRow(holder: holder, leaseId: leaseId, pid: live.pid, root: id)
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

        let probes = MutableProbes { $0.daemonPid = getpid() }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        await coordinator.restore()
        #expect(await leaseLabels(coordinator) == ["live"])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [kept]))

        await coordinator.restore()
        #expect(await leaseLabels(coordinator) == ["live"])

        await coordinator.stop()
        try await holders.end(live.pid)
    }

    @Test func restoreTellsAMissingACorruptAndAnUnreadableFileApart() async throws {
        let probes = MutableProbes()

        let missing = try TemporaryTree.directory(named: "budget-missing")
        let missingCoordinator = directCoordinator(in: missing, probes: probes.makeProbes())
        await missingCoordinator.restore()
        #expect(await missingCoordinator.status().leases.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: leasesFile(in: missing).path))
        await missingCoordinator.stop()

        let lease =
            #"{"checkout":"/tmp/p","kind":"test","label":"x","leaseId":"x","pid":4242,"startedAt":"2025-07-18T19:46:40.000Z"}"#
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
        try seed([restoredRow(holder: holder.identity, leaseId: "x", pid: holder.pid)], in: unreadable)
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
        let keptRow = restoredRow(
            holder: live.identity, lane: .default, leaseId: "live", pid: live.pid, root: live.identity)
        let probes = MutableProbes()

        let untouched = try TemporaryTree.directory(named: "budget-untouched")
        try seed([keptRow], in: untouched)
        let seededBytes = try Data(contentsOf: leasesFile(in: untouched))
        let keeping = directCoordinator(in: untouched, probes: probes.makeProbes())
        await keeping.restore()
        #expect(await leaseLabels(keeping) == ["live"])
        #expect(try Data(contentsOf: leasesFile(in: untouched)) == seededBytes)
        await keeping.stop()

        let dropping = try TemporaryTree.directory(named: "budget-dropping")
        try seed(
            [
                keptRow,
                restoredRow(
                    holder: ProcessIdentity(pid: dead.pid, startMicroseconds: 0, startSeconds: 1, uniqueID: nil),
                    leaseId: "dead", pid: dead.pid),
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
        let keptOwner = try holders.spawn()
        let keptHolder = try holders.spawn()
        let probes = MutableProbes {
            $0.daemonPid = getpid()
            $0.sampleStepSeconds = 1
        }

        let first = directCoordinator(in: dir, probes: probes.makeProbes())
        let bigParams = acquireParams(checkout: dir, holderPid: bigHolder.pid, label: "big", pid: bigHolder.pid)
        _ = try await admit(first, bigParams)
        let keptParams = acquireParams(
            checkout: dir, holderPid: keptHolder.pid, label: "kept", lane: .fast, pid: keptOwner.pid)
        let kept = try await admitOnRatedSample(first, keptParams)
        #expect(await leaseLabels(first) == ["big", "kept"])
        await first.stop()

        try await holders.end(keptOwner.pid, bigHolder.pid)

        let keptRow = PersistedBudgetLease(
            holder: keptHolder.identity, lane: .fast, lease: details(keptParams, kept, pid: keptOwner.pid),
            root: keptOwner.identity)
        let second = directCoordinator(in: dir, probes: probes.makeProbes())
        await second.restore()
        #expect(await leaseLabels(second) == ["kept"])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [keptRow]))
        await second.stop()

        let third = directCoordinator(in: dir, probes: probes.makeProbes())
        await third.restore()
        #expect(await leaseLabels(third) == ["kept"])

        probes.state.withLock { $0.pressureLevel = 4 }
        #expect(await third.status().critical)
        let waiterTask = acquiring(third, acquireParams(checkout: dir, label: "after-exit", pid: getpid()))
        let waiterQueued = try await eventually(within: .seconds(3)) {
            await queuedLabels(third) == ["after-exit"]
        }
        #expect(waiterQueued)

        probes.state.withLock {
            $0.now = Self.fixedNow.addingTimeInterval(BudgetPolicy.criticalHoldSeconds)
            $0.pressureLevel = 1
        }
        try await holders.end(keptHolder.pid)
        guard case .admitted(let admitted) = try await answer(of: waiterTask) else {
            Issue.record("expected the waiter to be admitted once the restored holder exited")
            await third.stop()
            return
        }
        #expect(await leaseLabels(third) == ["after-exit"])
        let waiterRow = try #require(try onDisk(dir)?.leases.first)
        #expect(waiterRow.lease.leaseId == admitted.leaseId)
        #expect(waiterRow.holder == nil)
        await third.stop()
    }

    @Test func releaseOfARestoredLeaseFromAnotherConnectionKeepsIt() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restored-release")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let row = restoredRow(holder: holder.identity, lane: .default, pid: holder.pid, root: holder.identity)
        try seed([row], in: dir)
        let coordinator = directCoordinator(in: dir, probes: MutableProbes().makeProbes())
        await coordinator.restore()

        try await coordinator.release(leaseId: "restored", connectionId: UUID())
        #expect(await leaseLabels(coordinator) == ["restored"])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [row]))

        await coordinator.stop()
        try await holders.end(holder.pid)
    }

    @Test func aMissingHolderPidFallsBackToThePidAndAnUnrecordableHolderIsNotPersisted() async throws {
        let dir = try TemporaryTree.directory(named: "budget-fallback-holder")
        let holders = Holders()
        defer { holders.killRemaining() }
        let owner = try holders.spawn()
        let daemonOwner = try holders.spawn()
        let probes = MutableProbes {
            $0.daemonPid = getpid()
            $0.sampleStepSeconds = 1
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let legacyParams = acquireParams(checkout: dir, label: "legacy", lane: .fast, pid: owner.pid)
        let legacy = try await admit(coordinator, legacyParams)
        let daemonParams = acquireParams(
            checkout: dir, holderPid: getpid(), label: "daemon", lane: .fast, pid: daemonOwner.pid)
        let daemon = try await admitOnRatedSample(coordinator, daemonParams)
        let launchdParams = acquireParams(checkout: dir, label: "launchd", lane: .fast, pid: 1)
        let launchd = try await admitOnRatedSample(coordinator, launchdParams)
        let legacyRow = PersistedBudgetLease(
            holder: owner.identity, lane: .fast, lease: details(legacyParams, legacy, pid: owner.pid),
            peakMb: 0, root: owner.identity)
        #expect(
            try onDisk(dir)
                == BudgetLeasesFile(leases: [
                    legacyRow,
                    PersistedBudgetLease(
                        holder: nil, lane: .fast, lease: details(daemonParams, daemon, pid: daemonOwner.pid),
                        peakMb: 0, root: daemonOwner.identity),
                    PersistedBudgetLease(
                        holder: nil, lane: .fast, lease: details(launchdParams, launchd, pid: 1), root: nil),
                ]))
        await coordinator.stop()

        let unreadableDir = try TemporaryTree.directory(named: "budget-unreadable-holder")
        let unreadable = directCoordinator(
            in: unreadableDir, probes: probes.makeProbes(processIdentity: { _ in nil }))
        let unreadableParams = acquireParams(
            checkout: unreadableDir, holderPid: owner.pid, label: "unread", lane: .fast, pid: owner.pid)
        let unread = try await admit(unreadable, unreadableParams)
        #expect(
            try onDisk(unreadableDir)
                == BudgetLeasesFile(leases: [
                    PersistedBudgetLease(
                        holder: nil, lane: .fast, lease: details(unreadableParams, unread, pid: owner.pid),
                        root: nil)
                ]))
        await unreadable.stop()

        let next = directCoordinator(in: dir, probes: probes.makeProbes())
        await next.restore()
        #expect(await leaseLabels(next) == ["legacy"])
        #expect(
            try onDisk(dir)
                == BudgetLeasesFile(leases: [legacyRow]))
        await next.stop()

        try await holders.end(owner.pid, daemonOwner.pid)
    }

    @Test func activityLogRecordsAdmitWaitReleaseReclaimAndAbandoned() async throws {
        let dir = try TemporaryTree.directory(named: "budget-log")
        let logDir = dir.appending(path: "logs/daemon")
        let canonicalDir = canonicalProjectPath(dir.path)
        let start = Date(timeIntervalSince1970: 1_760_000_000)
        let probes = MutableProbes {
            $0.freeDiskMb = 64_000
            $0.now = start
        }
        let coordinator = directCoordinator(
            in: dir, probes: probes.makeProbes(processIdentity: { _ in nil }), log: makeLog(in: logDir))

        let firstConnection = UUID()
        let first = try await admit(
            coordinator, acquireParams(checkout: dir, label: "first", pid: 101), connectionId: firstConnection)

        probes.state.withLock {
            $0.now = start.addingTimeInterval(5)
            $0.pressureLevel = 4
        }
        _ = await coordinator.status()
        let secondConnection = UUID()
        let secondTask = Task {
            try await coordinator.acquire(
                params: acquireParams(checkout: dir, label: "second", pid: 102),
                connectionId: secondConnection, isClosed: { false }, sendEvent: { _ in })
        }
        let thirdConnection = UUID()
        let thirdTask = Task {
            try await coordinator.acquire(
                params: acquireParams(checkout: dir, label: "abandoned-run", pid: 103),
                connectionId: thirdConnection, isClosed: { false }, sendEvent: { _ in })
        }
        let queued = try await eventually(within: .seconds(2)) {
            await coordinator.status().queue.count == 2
        }
        #expect(queued)

        probes.state.withLock {
            $0.now = start.addingTimeInterval(12.5)
            $0.pressureLevel = 1
        }
        await coordinator.connectionClosed(thirdConnection)
        #expect(try await answer(of: thirdTask) == .disconnected)

        probes.state.withLock {
            $0.now = start.addingTimeInterval(20.25)
            $0.pressureLevel = 1
        }
        try await coordinator.release(leaseId: first.leaseId, connectionId: firstConnection)
        guard case .admitted(let second) = try await answer(of: secondTask) else {
            Issue.record("expected second waiter to admit after first released")
            return
        }

        probes.advance(to: start.addingTimeInterval(35.75))
        await coordinator.connectionClosed(secondConnection)
        await coordinator.stop()

        let records = try readBudgetLog(in: logDir)
        #expect(
            records
                == [
                    BudgetLogRecord(
                        checkout: canonicalDir,
                        critical: false,
                        event: .admitted,
                        freeDiskMb: 64_000,
                        governedMb: 0,
                        headroomMb: 19_492,
                        kind: "test",
                        label: "first",
                        lane: .default,
                        leaseId: first.leaseId,
                        occupiedMb: 10_000,
                        pid: 101,
                        pressureLevel: 1,
                        queueDepth: 0,
                        roomMb: 24_576,
                        swapping: false,
                        time: start,
                        waitSeconds: 0),
                    BudgetLogRecord(
                        checkout: canonicalDir,
                        critical: true,
                        event: .abandoned,
                        freeDiskMb: 64_000,
                        governedMb: 2_048,
                        headroomMb: 17_444,
                        kind: "test",
                        label: "abandoned-run",
                        lane: .default,
                        occupiedMb: 10_000,
                        pid: 103,
                        pressureLevel: 4,
                        queueDepth: 1,
                        reason: .disconnect,
                        roomMb: 22_528,
                        swapping: false,
                        time: start.addingTimeInterval(12.5),
                        waitReason: BudgetWaitReason(pressureLevel: 4, reason: .critical),
                        waitSeconds: 7.5),
                    BudgetLogRecord(
                        checkout: canonicalDir,
                        event: .released,
                        governedMb: 0,
                        holdSeconds: 20.25,
                        kind: "test",
                        label: "first",
                        lane: .default,
                        leaseId: first.leaseId,
                        pid: 101,
                        queueDepth: 1,
                        time: start.addingTimeInterval(20.25),
                        warmupEnd: .ended,
                        warmupSeconds: 20.25),
                    BudgetLogRecord(
                        checkout: canonicalDir,
                        critical: false,
                        event: .admitted,
                        freeDiskMb: 64_000,
                        governedMb: 0,
                        headroomMb: 19_492,
                        kind: "test",
                        label: "second",
                        lane: .default,
                        leaseId: second.leaseId,
                        occupiedMb: 10_000,
                        pid: 102,
                        pressureLevel: 1,
                        queueDepth: 0,
                        roomMb: 24_576,
                        swapping: false,
                        time: start.addingTimeInterval(20.25),
                        waitReason: BudgetWaitReason(pressureLevel: 4, reason: .critical),
                        waitSeconds: 15.25),
                    BudgetLogRecord(
                        checkout: canonicalDir,
                        event: .reclaimed,
                        governedMb: 0,
                        holdSeconds: 15.5,
                        kind: "test",
                        label: "second",
                        lane: .default,
                        leaseId: second.leaseId,
                        pid: 102,
                        queueDepth: 0,
                        reason: .disconnect,
                        time: start.addingTimeInterval(35.75),
                        warmupEnd: .ended,
                        warmupSeconds: 15.5),
                ])
    }

    @Test func activityLogRecordsDaemonStopAbandonAndRestorePrune() async throws {
        let dir = try TemporaryTree.directory(named: "budget-log-stop-prune")
        let logDir = dir.appending(path: "logs/daemon")
        let start = Date(timeIntervalSince1970: 1_760_002_000)
        let probes = MutableProbes { $0.now = start }
        let coordinator = directCoordinator(
            in: dir, probes: probes.makeProbes(processIdentity: { _ in nil }), log: makeLog(in: logDir))

        let held = try await admit(coordinator, acquireParams(checkout: dir, label: "holder", pid: 201))
        probes.state.withLock { $0.pressureLevel = 4 }
        _ = await coordinator.status()

        let waiterTask = Task {
            try await coordinator.acquire(
                params: acquireParams(checkout: dir, label: "queued", pid: 202),
                connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
        }
        let queued = try await eventually(within: .seconds(2)) {
            await coordinator.status().queue.count == 1
        }
        #expect(queued)

        probes.advance(to: start.addingTimeInterval(8))
        await coordinator.stop()
        #expect(try await answer(of: waiterTask) == .disconnected)

        let next = directCoordinator(
            in: dir, probes: probes.makeProbes(processIdentity: { _ in nil }), log: makeLog(in: logDir))
        await next.restore()
        await next.stop()

        let checkout = canonicalProjectPath(dir.path)
        let readings = BudgetLogRecord(
            checkout: checkout, critical: false, event: .admitted, freeDiskMb: 80_000, governedMb: 0,
            headroomMb: 19_492, kind: "test", label: "holder", lane: .default, leaseId: held.leaseId,
            occupiedMb: 10_000, pid: 201, pressureLevel: 1, queueDepth: 0, roomMb: 24_576, swapping: false,
            time: start, waitSeconds: 0)
        let abandoned = BudgetLogRecord(
            checkout: checkout, critical: true, event: .abandoned, freeDiskMb: 80_000, governedMb: 2_048,
            headroomMb: 17_444, kind: "test", label: "queued", lane: .default, occupiedMb: 10_000, pid: 202,
            pressureLevel: 4, queueDepth: 0, reason: .daemonStop, roomMb: 22_528, swapping: false,
            time: start.addingTimeInterval(8), waitReason: BudgetWaitReason(pressureLevel: 4, reason: .critical),
            waitSeconds: 8)
        let pruned = BudgetLogRecord(
            checkout: checkout, event: .reclaimed, governedMb: 0, kind: "test", label: "holder", lane: .default,
            leaseId: held.leaseId, pid: 201, queueDepth: 0, reason: .restorePrune,
            time: start.addingTimeInterval(8))
        #expect(try readBudgetLog(in: logDir) == [readings, abandoned, pruned])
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

        let first = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))
        let parentParams = acquireParams(
            checkout: dir, holderPid: holder.pid, label: "parent", lane: .fast, pid: holder.pid)
        let parent = try await admit(first, parentParams)

        let joined = try await admit(first, acquireParams(checkout: dir, label: "child", pid: 9_999))
        #expect(joined.joinedAncestorPid == Int(holder.pid))
        await first.stop()

        let second = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))
        await second.restore()
        let adopted = try await admit(second, parentParams)
        #expect(adopted.leaseId == parent.leaseId)
        await second.stop()

        let third = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))
        await third.restore()
        _ = await third.status()
        probes.advance(to: start.addingTimeInterval(42))
        try await holders.end(holder.pid)
        let reclaimed = try await eventually(within: .seconds(5)) {
            await third.status().leases.isEmpty
        }
        #expect(reclaimed)
        await third.stop()

        let checkout = canonicalProjectPath(dir.path)
        let admitted = BudgetLogRecord(
            checkout: checkout, critical: false, event: .admitted, freeDiskMb: 80_000, governedMb: 0,
            headroomMb: 19_492, kind: "test", label: "parent", lane: .fast, leaseId: parent.leaseId,
            occupiedMb: 10_000, pid: Int(holder.pid), pressureLevel: 1, queueDepth: 0, roomMb: 24_576,
            swapping: false, time: start, waitSeconds: 0)
        let joinedRecord = BudgetLogRecord(
            checkout: checkout, event: .joinedAncestor, joinedAncestorPid: Int(holder.pid), kind: "test",
            label: "child", lane: .fast, leaseId: parent.leaseId, pid: 9_999, queueDepth: 0, time: start)
        let adoptedRecord = BudgetLogRecord(
            checkout: checkout, event: .adopted, kind: "test", label: "parent", lane: .fast,
            leaseId: parent.leaseId, pid: Int(holder.pid), queueDepth: 0, time: start)
        let reclaimedRecord = BudgetLogRecord(
            checkout: checkout, event: .reclaimed, governedMb: 0, holdSeconds: 42, kind: "test", label: "parent",
            lane: .fast, leaseId: parent.leaseId, peakMb: 0, pid: Int(holder.pid), queueDepth: 0,
            reason: .holderExit, time: start.addingTimeInterval(42), warmupEnd: .capped, warmupSeconds: 42)
        #expect(try readBudgetLog(in: logDir) == [admitted, joinedRecord, adoptedRecord, reclaimedRecord])
    }

    @Test func twoHoldsStartedFromOneParentShareOneLease() async throws {
        let dir = try TemporaryTree.directory(named: "budget-same-root")
        let probes = MutableProbes()
        probes.startRoot(70_010, mb: 1_000)
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let first = try await admit(
            coordinator, acquireParams(checkout: dir, holderPid: 70_011, label: "first", pid: 70_010))
        let second = try await admit(
            coordinator, acquireParams(checkout: dir, holderPid: 70_012, label: "second", pid: 70_010))

        #expect(second == BudgetAcquireResult(joinedAncestorPid: 70_010, lane: .default, leaseId: first.leaseId))
        let status = await coordinator.status()
        #expect(status.leases.map(\.label) == ["first"])
        #expect(status.governedMb == 2_048)
    }

    @Test func aRootOrAncestorPidThatNowNamesAnotherProcessIsNeverJoined() async throws {
        let dir = try TemporaryTree.directory(named: "budget-reused-pid")
        let probes = MutableProbes { $0.sampleStepSeconds = 1 }
        for pid: pid_t in [70_020, 70_021, 70_022, 70_040, 70_041, 70_042] { probes.startRoot(pid, mb: 100) }
        probes.state.withLock { $0.ancestorPids[70_030] = [70_020] }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        let reused = ProcessIdentity(pid: 70_020, startMicroseconds: 9, startSeconds: 9, uniqueID: 9)

        _ = try await admit(
            coordinator, acquireParams(checkout: dir, holderPid: 70_021, label: "parent", pid: 70_020))
        probes.state.withLock { $0.running[70_020] = reused }
        let child = try await admitOnRatedSample(
            coordinator, acquireParams(checkout: dir, holderPid: 70_022, label: "child", pid: 70_030))
        #expect(child.joinedAncestorPid == nil)

        _ = try await admitOnRatedSample(
            coordinator, acquireParams(checkout: dir, holderPid: 70_041, label: "root", pid: 70_040))
        probes.state.withLock { $0.running[70_040] = reused }
        let again = try await admitOnRatedSample(
            coordinator, acquireParams(checkout: dir, holderPid: 70_042, label: "again", pid: 70_040))
        #expect(again.joinedAncestorPid == nil)
        #expect(await leaseLabels(coordinator) == ["parent", "child", "root", "again"])
    }

    @Test func aSampleWithNoRatesAndALeaseLiveTakesASecondSampleBeforeAdmittingAnyone() async throws {
        let dir = try TemporaryTree.directory(named: "budget-second-sample")
        let start = Self.fixedNow
        let probes = MutableProbes {
            $0.now = start
            $0.swapTrafficBytes = 0
        }
        let cadence = BudgetCadence(statusReuse: .milliseconds(20), steady: .seconds(3_600), warming: .seconds(3_600))
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(cadence: cadence))

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "lone", pid: 70_001))
        #expect(probes.machineReads == 1)

        probes.state.withLock { $0.machineScript = [(start.addingTimeInterval(1), 80 * 1_048_576)] }
        let events = WaitingEvents()
        let waiter = acquiring(
            coordinator, acquireParams(checkout: dir, label: "second", pid: 70_002), sendEvent: events.sink)
        let sawSwapping = try await eventually(within: .seconds(5)) {
            events.sawReason(BudgetWaitReason(reason: .swapping, swapMbPerSecond: 80.0))
        }
        #expect(sawSwapping)
        #expect(probes.machineReads == 2)

        await coordinator.stop()
        #expect(try await answer(of: waiter) == .disconnected)
    }

    @Test func aSampleStartedBeforeADevServerChangeIsNotSharedWithAStatusReadAfterIt() async throws {
        let dir = try TemporaryTree.directory(named: "budget-stale-pass")
        let gate = Gate()
        let probes = MutableProbes {
            $0.devServerRoots = [9_001]
            $0.machineGates = [1: gate]
            $0.megabytes[9_001] = 1_500
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        defer { gate.open() }

        let stale = Task { await coordinator.status() }
        #expect(try await eventually(within: .seconds(3)) { probes.machineReads == 1 })
        probes.state.withLock { $0.devServerRoots = [] }
        await coordinator.devServersChanged()
        let fresh = Task { await coordinator.status() }
        let startedItsOwnPass = try await eventually(within: .seconds(3)) { probes.machineReads == 2 }
        #expect(startedItsOwnPass)

        gate.open()
        #expect(await fresh.value.devServerMb == 0)
        _ = await stale.value
    }

    @Test func aRootThatCannotBeReadFallsBackToTheHolderAndAnUnreadableHolderKeepsThePlaceholderCharge() async throws {
        let dir = try TemporaryTree.directory(named: "budget-fallback-root")
        let start = Self.fixedNow
        let probes = MutableProbes {
            $0.now = start
            $0.sampleStepSeconds = 1
        }
        probes.startRoot(70_051, mb: 900)
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        _ = try await admit(
            coordinator, acquireParams(checkout: dir, holderPid: 70_051, label: "fallback", pid: 70_050))
        _ = try await admitOnRatedSample(coordinator, acquireParams(checkout: dir, label: "unmeasured", pid: 70_060))
        probes.advance(to: start.addingTimeInterval(120))
        let status = await coordinator.status()

        let fallback = try #require(status.leases.first { $0.label == "fallback" })
        #expect(fallback.pid == 70_051)
        #expect(fallback.peakMb == 900)
        #expect(try #require(try onDisk(dir)).leases.map(\.root) == [Self.fakeIdentity(70_051), nil])

        let unmeasured = try #require(status.leases.first { $0.label == "unmeasured" })
        #expect(!unmeasured.warming)
        #expect(unmeasured.peakMb == nil)
        #expect(unmeasured.chargeMb == 2_048)
    }

    @Test func theDaemonsAncestorsAreReadOnceAndTheDaemonIsTheProcessTheProbesName() async throws {
        let dir = try TemporaryTree.directory(named: "budget-daemon-source")
        let probes = MutableProbes {
            $0.ancestorPids[4_242] = [500]
            $0.daemonPid = 4_242
            $0.sampleStepSeconds = 1
        }
        for pid: pid_t in [4_242, 70_070, 70_071, 70_072, 70_073] { probes.startRoot(pid, mb: 100) }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        for pid: pid_t in [70_070, 70_071, 70_072] {
            _ = try await admitOnRatedSample(coordinator, acquireParams(checkout: dir, label: "run-\(pid)", pid: pid))
        }
        #expect(probes.state.withLock { $0.ancestorReads[4_242] } == 1)

        _ = try await admitOnRatedSample(
            coordinator, acquireParams(checkout: dir, holderPid: 4_242, label: "daemon-held", pid: 70_073))
        let rows = try #require(try onDisk(dir)).leases
        #expect(rows.last?.holder == nil)
        #expect(rows.last?.root == Self.fakeIdentity(70_073))
    }

    @Test func firstInLineIsTheWaiterTheSchedulerAdmitsNextNotTheEarliestArrival() async throws {
        let dir = try TemporaryTree.directory(named: "budget-next-in-line")
        let probes = MutableProbes { $0.pressureLevel = 4 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(cadence: Self.liveCadence))
        let idleEvents = WaitingEvents()

        let idle = acquiring(
            coordinator, acquireParams(checkout: dir, label: "idle-run", lane: .idle, pid: 70_101),
            sendEvent: idleEvents.sink)
        #expect(try await eventually(within: .seconds(3)) { await queuedLabels(coordinator).count == 1 })
        let defaults = acquiring(coordinator, acquireParams(checkout: dir, label: "default-run", pid: 70_102))
        #expect(try await eventually(within: .seconds(3)) { await queuedLabels(coordinator).count == 2 })
        let fast = acquiring(
            coordinator, acquireParams(checkout: dir, label: "fast-run", lane: .fast, pid: 70_103))
        #expect(try await eventually(within: .seconds(3)) { await queuedLabels(coordinator).count == 3 })

        let status = await coordinator.status()
        #expect(status.queue.map(\.label) == ["idle-run", "default-run", "fast-run"])
        #expect(status.queue.map(\.stopped) == [nil, nil, false])
        probes.state.withLock { $0.now = $0.now.addingTimeInterval(1) }
        let namedFast = try await eventually(within: .seconds(3)) {
            idleEvents.all.contains { $0.head?.label == "fast-run" }
        }
        #expect(namedFast)

        await coordinator.stop()
        for waiter in [idle, defaults, fast] { #expect(try await answer(of: waiter) == .disconnected) }
    }

    @Test func aRefusedAcquireThrowsItsErrorAndTouchesNoFileQueueOrProcess() async throws {
        let dir = try TemporaryTree.directory(named: "budget-refused-acquire")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let probes = MutableProbes { $0.ancestorPids[holder.pid] = [500] }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "kept", pid: holder.pid))
        let leasesBefore = try Data(contentsOf: leasesFile(in: dir))
        let readsBefore = probes.state.withLock { $0.ancestorReads }

        let valid = acquireParams(checkout: dir, label: "refused", pid: 70_501)
        let refused: [(BudgetAcquireParams, String)] = [
            (BudgetAcquireParams(checkout: valid.checkout, kind: "test", label: "refused", pid: 0), "pid must be between 1 and 2147483647, got 0"),
            (
                BudgetAcquireParams(checkout: valid.checkout, holderPid: 1, kind: "test", label: "refused", pid: 70_501),
                "holderPid must be between 2 and 2147483647 (pid 1 is launchd, which never exits), got 1"
            ),
        ]
        for (params, message) in refused {
            let error = try await #require(throws: WireError.self) {
                _ = try await coordinator.acquire(
                    params: params, connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
            }
            #expect(error == WireError(code: .usage, message: message))
        }

        #expect(try Data(contentsOf: leasesFile(in: dir)) == leasesBefore)
        #expect(await queuedLabels(coordinator) == [])
        #expect(probes.state.withLock { $0.ancestorReads } == readsBefore)
    }

    @Test func aConnectionCloseThatRemovesNothingTakesNoSample() async throws {
        let dir = try TemporaryTree.directory(named: "budget-idle-close")
        let probes = MutableProbes { $0.physicalMb = 5_000 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "live", pid: 70_001))
        let waiter = acquiring(coordinator, acquireParams(checkout: dir, label: "blocked", pid: 70_002))
        #expect(try await eventually(within: .seconds(3)) { await queuedLabels(coordinator) == ["blocked"] })

        let readsBefore = probes.machineReads
        await coordinator.connectionClosed(UUID())
        let sampled = try await eventually(within: .milliseconds(300)) { probes.machineReads != readsBefore }
        #expect(!sampled)

        await coordinator.stop()
        #expect(try await answer(of: waiter) == .disconnected)
    }

    @Test func aReleaseSchedulesOnTheCurrentSampleAndNeverForcesANewOne() async throws {
        let dir = try TemporaryTree.directory(named: "budget-release-reuse")
        let probes = MutableProbes { $0.physicalMb = 5_000 }
        let cadence = BudgetCadence(statusReuse: .seconds(3_600), steady: .seconds(3_600), warming: .seconds(3_600))
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(cadence: cadence))

        let connection = UUID()
        let held = try await admit(
            coordinator, acquireParams(checkout: dir, label: "held", pid: 70_001), connectionId: connection)
        let first = acquiring(coordinator, acquireParams(checkout: dir, label: "first-waiter", pid: 70_002))
        let second = acquiring(coordinator, acquireParams(checkout: dir, label: "second-waiter", pid: 70_003))
        let queued = try await eventually(within: .seconds(3)) {
            await queuedLabels(coordinator).count == 2
        }
        #expect(queued)

        let readsBefore = probes.machineReads
        try await coordinator.release(leaseId: held.leaseId, connectionId: connection)
        let promoted = try await eventually(within: .seconds(3)) {
            await leaseLabels(coordinator) == ["first-waiter"]
        }
        #expect(promoted)
        #expect(await queuedLabels(coordinator) == ["second-waiter"])
        let sampled = try await eventually(within: .milliseconds(300)) { probes.machineReads != readsBefore }
        #expect(!sampled)

        await coordinator.stop()
        #expect(try await answer(of: second) == .disconnected)
        _ = try await answer(of: first)
    }

    @Test func aSampleUnderTheMinimumGapAfterTheRateBaseCarriesTheEarlierRatesForward() async throws {
        let dir = try TemporaryTree.directory(named: "budget-rate-base")
        let start = Self.fixedNow
        let megabyte = 1_048_576 as UInt64
        let probes = MutableProbes {
            $0.now = start
            $0.swapTrafficBytes = 0
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        _ = await coordinator.status()
        probes.state.withLock {
            $0.now = start.addingTimeInterval(1)
            $0.swapTrafficBytes = 10 * megabyte
        }
        let measured = await coordinator.status()
        #expect(measured.swapMbPerSecond == 10.0)
        #expect(!measured.swapping)

        probes.state.withLock {
            $0.now = start.addingTimeInterval(1.05)
            $0.swapTrafficBytes = 10 * megabyte + UInt64(2.9 * Double(megabyte))
        }
        let carried = await coordinator.status()
        #expect(carried.swapMbPerSecond == 10.0)
        #expect(!carried.swapping)
        #expect(!carried.critical)

        probes.state.withLock {
            $0.now = start.addingTimeInterval(2.1)
            $0.swapTrafficBytes = 21 * megabyte
        }
        #expect(await coordinator.status().swapMbPerSecond == 10.0)
    }

    @Test func aCancelledWaitForTheSecondSampleNeverTakesItEarly() async throws {
        let dir = try TemporaryTree.directory(named: "budget-cancelled-second-sample")
        let probes = MutableProbes {
            $0.now = Self.fixedNow
            $0.physicalMb = 5_000
            $0.swapTrafficBytes = 0
        }
        let cadence = BudgetCadence(statusReuse: .seconds(5), steady: .seconds(3_600), warming: .seconds(3_600))
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(cadence: cadence))

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "lone", pid: 70_001))
        #expect(probes.machineReads == 1)

        let waiter = acquiring(coordinator, acquireParams(checkout: dir, label: "second", pid: 70_002))
        waiter.cancel()
        let queued = try await eventually(within: .seconds(3)) { await queuedLabels(coordinator) == ["second"] }
        #expect(queued)
        #expect(probes.machineReads == 1)

        await coordinator.stop()
        #expect(try await answer(of: waiter) == .disconnected)
    }

    @Test func aQueuedWaiterGetsOneWaitLineOnEnqueueAndAnotherOnlyOnceTheIntervalPassesOnWhicheverPassComesFirst()
        async throws
    {
        let dir = try TemporaryTree.directory(named: "budget-wait-line-cadence")
        let start = Self.fixedNow
        let probes = MutableProbes {
            $0.now = start
            $0.physicalMb = 5_000
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(waitLineInterval: 3_600))
        let events = WaitingEvents()

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "live", pid: 70_001))
        let blocked = acquiring(
            coordinator, acquireParams(checkout: dir, label: "blocked", pid: 70_002), sendEvent: events.sink)
        let sawFirstLine = try await eventually(within: .seconds(3)) { events.all.count == 1 }
        #expect(sawFirstLine)

        for round in 1...3 {
            let passer = UUID()
            let passing = acquiring(
                coordinator, acquireParams(checkout: dir, label: "passing-\(round)", pid: pid_t(70_010 + round)),
                connectionId: passer)
            let queuedBehind = try await eventually(within: .seconds(3)) {
                await queuedLabels(coordinator).count == 2
            }
            #expect(queuedBehind)
            await coordinator.connectionClosed(passer)
            #expect(try await answer(of: passing) == .disconnected)
            _ = await coordinator.status()
        }
        let repeated = try await eventually(within: .milliseconds(300)) { events.all.count > 1 }
        #expect(!repeated)

        probes.advance(to: start.addingTimeInterval(3_601))
        _ = await coordinator.status()
        let sawSecondLine = try await eventually(within: .seconds(3)) { events.all.count == 2 }
        #expect(sawSecondLine)

        _ = await coordinator.status()
        let sawThirdLine = try await eventually(within: .milliseconds(300)) { events.all.count > 2 }
        #expect(!sawThirdLine)

        await coordinator.stop()
        #expect(try await answer(of: blocked) == .disconnected)
    }

    @Test func aSampleWithNoRatesAdmitsOnlyTheLoneRunAndTheNextRatedSampleAdmitsTheRest() async throws {
        let dir = try TemporaryTree.directory(named: "budget-no-rates-turn")
        let start = Self.fixedNow
        let probes = MutableProbes { $0.now = start }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        let events = WaitingEvents()

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "lone", pid: 70_001))
        let second = acquiring(
            coordinator, acquireParams(checkout: dir, label: "second", pid: 70_002), sendEvent: events.sink)
        let sawTurn = try await eventually(within: .seconds(3)) {
            events.sawReason(BudgetWaitReason(reason: .turn))
        }
        #expect(sawTurn)
        #expect(await queuedLabels(coordinator) == ["second"])

        probes.advance(to: start.addingTimeInterval(1))
        let rated = await coordinator.status()
        #expect(rated.queue.isEmpty)
        #expect(rated.leases.map(\.label) == ["lone", "second"])
        _ = try await answer(of: second)
    }

    @Test func aJoinedLeaseOutlivesItsOwnersReleaseAndEndsReclaimedWhenItsLastBoundConnectionCloses() async throws {
        let dir = try TemporaryTree.directory(named: "budget-joined-close")
        let logDir = dir.appending(path: "logs/daemon")
        let probes = MutableProbes()
        probes.startRoot(70_001, mb: 100)
        probes.state.withLock { $0.ancestorPids[70_002] = [70_001] }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))

        let ownerConnection = UUID()
        let joinerConnection = UUID()
        let owned = try await admit(
            coordinator, acquireParams(checkout: dir, label: "owner", pid: 70_001), connectionId: ownerConnection)
        let joined = try await admit(
            coordinator, acquireParams(checkout: dir, label: "joiner", pid: 70_002), connectionId: joinerConnection)
        #expect(joined == BudgetAcquireResult(joinedAncestorPid: 70_001, lane: .default, leaseId: owned.leaseId))

        await #expect(throws: WireError.self) {
            try await coordinator.release(leaseId: owned.leaseId, connectionId: UUID())
        }
        try await coordinator.release(leaseId: owned.leaseId, connectionId: ownerConnection)
        #expect(await leaseLabels(coordinator) == ["owner"])
        #expect(try onDisk(dir)?.leases.map(\.lease.leaseId) == [owned.leaseId])

        await coordinator.connectionClosed(joinerConnection)
        #expect(await leaseLabels(coordinator) == [])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: []))
        let records = try readBudgetLog(in: logDir)
        #expect(records.map(\.event) == [.admitted, .joinedAncestor, .reclaimed])
        #expect(records.last?.reason == .disconnect)
    }

    @Test func aJoinedLeaseOutlivesItsOwnersCloseAndEndsReleasedWhenItsLastBoundConnectionReleases() async throws {
        let dir = try TemporaryTree.directory(named: "budget-joined-release")
        let logDir = dir.appending(path: "logs/daemon")
        let probes = MutableProbes()
        probes.startRoot(70_001, mb: 100)
        probes.state.withLock { $0.ancestorPids[70_002] = [70_001] }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))

        let ownerConnection = UUID()
        let joinerConnection = UUID()
        let owned = try await admit(
            coordinator, acquireParams(checkout: dir, label: "owner", pid: 70_001), connectionId: ownerConnection)
        _ = try await admit(
            coordinator, acquireParams(checkout: dir, label: "joiner", pid: 70_002), connectionId: joinerConnection)

        await coordinator.connectionClosed(ownerConnection)
        #expect(await leaseLabels(coordinator) == ["owner"])
        #expect(try onDisk(dir)?.leases.map(\.lease.leaseId) == [owned.leaseId])

        try await coordinator.release(leaseId: owned.leaseId, connectionId: joinerConnection)
        #expect(await leaseLabels(coordinator) == [])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: []))
        let records = try readBudgetLog(in: logDir)
        #expect(records.map(\.event) == [.admitted, .joinedAncestor, .released])
        #expect(records.last?.reason == nil)
    }

    @Test func aRestoredLeaseJoinedByAnotherConnectionOutlivesItsHolderAndEndsWithItsLastJoiner() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restored-joined")
        let logDir = dir.appending(path: "logs/daemon")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let root = try holders.spawn()
        let row = restoredRow(
            holder: holder.identity, lane: .fast, leaseId: "restored", pid: root.pid, root: root.identity)
        try seed([row], in: dir)
        let probes = MutableProbes()
        probes.state.withLock {
            $0.ancestorPids[70_002] = [root.pid]
            $0.running[root.pid] = root.identity
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))
        await coordinator.restore()

        let firstJoiner = UUID()
        let joined = try await admit(
            coordinator, acquireParams(checkout: dir, label: "joiner", pid: 70_002), connectionId: firstJoiner)
        #expect(joined == BudgetAcquireResult(joinedAncestorPid: Int(root.pid), lane: .fast, leaseId: "restored"))

        let fileBeforeAnyEnd = try Data(contentsOf: leasesFile(in: dir))
        await coordinator.connectionClosed(firstJoiner)
        #expect(await leaseLabels(coordinator) == ["restored"])
        #expect(try Data(contentsOf: leasesFile(in: dir)) == fileBeforeAnyEnd)

        let secondJoiner = UUID()
        _ = try await admit(
            coordinator, acquireParams(checkout: dir, label: "again", pid: 70_002), connectionId: secondJoiner)
        try await holders.end(holder.pid)
        let leftWhileJoined = try await eventually(within: .milliseconds(300)) {
            await leaseLabels(coordinator) == []
        }
        #expect(!leftWhileJoined)

        await coordinator.connectionClosed(secondJoiner)
        #expect(await leaseLabels(coordinator) == [])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: []))
        let records = try readBudgetLog(in: logDir)
        #expect(records.map(\.event) == [.joinedAncestor, .joinedAncestor, .reclaimed])
        #expect(records.last?.reason == .disconnect)
    }

    @Test func aJoinedRunsLeaseSurvivesADaemonRestartAndEndsOnlyWhenItsJoinedHolderExits() async throws {
        let dir = try TemporaryTree.directory(named: "budget-joined-restart")
        let holders = Holders()
        defer { holders.killRemaining() }
        let owner = try holders.spawn()
        let joiner = try holders.spawn()
        let probes = MutableProbes()
        probes.state.withLock { $0.ancestorPids[joiner.pid] = [owner.pid] }

        let first = directCoordinator(in: dir, probes: probes.makeProbes())
        let ownerConnection = UUID()
        let owned = try await admit(
            first, acquireParams(checkout: dir, label: "owner", pid: owner.pid), connectionId: ownerConnection)
        let joined = try await admit(first, acquireParams(checkout: dir, label: "joiner", pid: joiner.pid))
        #expect(
            joined == BudgetAcquireResult(joinedAncestorPid: Int(owner.pid), lane: .default, leaseId: owned.leaseId))
        #expect(try onDisk(dir)?.leases.map(\.joinedHolders) == [[joiner.identity]])

        try await first.release(leaseId: owned.leaseId, connectionId: ownerConnection)
        await first.stop()
        try await holders.end(owner.pid)

        let second = directCoordinator(in: dir, probes: probes.makeProbes())
        await second.restore()
        #expect(await leaseLabels(second) == ["owner"])
        let endedWhileJoinedHolderLives = try await eventually(within: .milliseconds(300)) {
            await leaseLabels(second) == []
        }
        #expect(!endedWhileJoinedHolderLives)

        try await holders.end(joiner.pid)
        let reclaimed = try await eventually(within: .seconds(5)) { await leaseLabels(second) == [] }
        #expect(reclaimed)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: []))
    }

    @Test func aJoinedHolderAlreadyRecordedOrEqualToTheOwnerIsNotRecordedAgain() async throws {
        let dir = try TemporaryTree.directory(named: "budget-joined-dedupe")
        let holders = Holders()
        defer { holders.killRemaining() }
        let owner = try holders.spawn()
        let joiner = try holders.spawn()
        let probes = MutableProbes()
        probes.state.withLock {
            $0.ancestorPids[joiner.pid] = [owner.pid]
            $0.ancestorPids[5_000_001] = [owner.pid]
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "owner", pid: owner.pid))
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "again", pid: owner.pid))
        #expect(try onDisk(dir)?.leases.map(\.joinedHolders) == [nil])

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "joiner", pid: joiner.pid))
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "joiner-again", pid: joiner.pid))
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "unreadable", pid: 5_000_001))
        #expect(try onDisk(dir)?.leases.map(\.joinedHolders) == [[joiner.identity]])
    }

    @Test func aRestoredLeaseJoinedFirstIsAdoptedByItsReturningHolderAndEndsWithItsLastConnection() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restored-joined-adopt")
        let logDir = dir.appending(path: "logs/daemon")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let root = try holders.spawn()
        let row = restoredRow(
            holder: holder.identity, lane: .fast, leaseId: "restored", pid: root.pid, root: root.identity)
        try seed([row], in: dir)
        let probes = MutableProbes()
        probes.state.withLock {
            $0.ancestorPids[70_002] = [root.pid]
            $0.running[root.pid] = root.identity
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))
        await coordinator.restore()

        let joinerConnection = UUID()
        _ = try await admit(
            coordinator, acquireParams(checkout: dir, label: "joiner", pid: 70_002), connectionId: joinerConnection)

        let holderConnection = UUID()
        let adopted = try await admit(
            coordinator,
            acquireParams(checkout: dir, holderPid: holder.pid, label: "retried", pid: holder.pid),
            connectionId: holderConnection)
        #expect(adopted == BudgetAcquireResult(lane: .fast, leaseId: "restored"))
        #expect(await leaseLabels(coordinator) == ["restored"])

        await coordinator.connectionClosed(joinerConnection)
        #expect(await leaseLabels(coordinator) == ["restored"])
        await coordinator.connectionClosed(holderConnection)
        #expect(await leaseLabels(coordinator) == [])
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: []))

        let records = try readBudgetLog(in: logDir)
        #expect(records.map(\.event) == [.joinedAncestor, .adopted, .reclaimed])
        #expect(records.last?.reason == .disconnect)
    }

    @Test func aReturningJoinedHolderAdoptsWithoutCancellingTheOwnersWatch() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restored-joined-holder")
        let holders = Holders()
        defer { holders.killRemaining() }
        let owner = try holders.spawn()
        let joiner = try holders.spawn()
        var row = restoredRow(
            holder: owner.identity, lane: .fast, leaseId: "restored", pid: owner.pid, root: owner.identity)
        row.joinedHolders = [joiner.identity]
        try seed([row], in: dir)
        let coordinator = directCoordinator(in: dir, probes: MutableProbes().makeProbes())
        await coordinator.restore()

        let connection = UUID()
        let adopted = try await admit(
            coordinator,
            acquireParams(checkout: dir, holderPid: joiner.pid, label: "retried", pid: joiner.pid),
            connectionId: connection)
        #expect(adopted == BudgetAcquireResult(lane: .fast, leaseId: "restored"))

        await coordinator.connectionClosed(connection)
        #expect(await leaseLabels(coordinator) == ["restored"])

        try await holders.end(owner.pid)
        let reclaimed = try await eventually(within: .seconds(5)) { await leaseLabels(coordinator) == [] }
        #expect(reclaimed)
    }

    @Test func aPassWhoseSampleIsOlderThanTheRateBaseNeitherMovesTheBaseNorReplacesTheObservation() async throws {
        let dir = try TemporaryTree.directory(named: "budget-older-sample")
        let start = Self.fixedNow
        let megabyte = 1_048_576 as UInt64
        let probes = MutableProbes {
            $0.machineScript = [
                (at: start.addingTimeInterval(10), swapTrafficBytes: 0),
                (at: start.addingTimeInterval(5), swapTrafficBytes: 500 * megabyte),
                (at: start.addingTimeInterval(11), swapTrafficBytes: 10 * megabyte),
            ]
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        #expect(await coordinator.status().sampledAt == start.addingTimeInterval(10))

        let older = await coordinator.status()
        #expect(older.sampledAt == start.addingTimeInterval(10))
        #expect(older.swapMbPerSecond == nil)

        let rated = await coordinator.status()
        #expect(rated.sampledAt == start.addingTimeInterval(11))
        #expect(rated.swapMbPerSecond == 10.0)
        #expect(probes.machineReads == 3)
    }

    @Test func aStatusChangeReadsTheDevServerRootsOnlyWhileTheSamplingTimerRuns() async throws {
        let dir = try TemporaryTree.directory(named: "budget-follow-timer")
        let probes = MutableProbes()
        let changes = StatusChangeSignal()
        let coordinator = BudgetCoordinator(
            configFile: dir.appending(path: "budget.json"), leasesFile: leasesFile(in: dir),
            probes: probes.makeProbes(), statusChanges: changes)
        onTeardown { await coordinator.stop() }
        await coordinator.restore()

        let idleReads = probes.devServerRootReads
        let readWhileIdle = try await eventually(within: .milliseconds(400)) {
            changes.bump()
            return probes.devServerRootReads > idleReads
        }
        #expect(!readWhileIdle)

        let connection = UUID()
        let held = try await admit(
            coordinator, acquireParams(checkout: dir, label: "live", pid: 70_001), connectionId: connection)
        let liveReads = probes.devServerRootReads
        let readWhileLive = try await eventually(within: .seconds(3)) {
            changes.bump()
            return probes.devServerRootReads >= liveReads + 3
        }
        #expect(readWhileLive)

        try await coordinator.release(leaseId: held.leaseId, connectionId: connection)
        let stoppedReads = probes.devServerRootReads
        let readAfterRelease = try await eventually(within: .milliseconds(400)) {
            changes.bump()
            return probes.devServerRootReads > stoppedReads
        }
        #expect(!readAfterRelease)
    }

    @Test func aRowWithoutJoinedHoldersDecodesWithNoneAndOneWithThemRoundTripsWhole() throws {
        let older =
            #"{"leases":[{"holder":{"pid":11,"startMicroseconds":1,"startSeconds":1,"uniqueID":11},"lane":"fast","lease":{"checkout":"/tmp/p","kind":"test","label":"l","leaseId":"id","pid":7,"startedAt":"2025-07-18T19:46:40.000Z"}}]}"#
        let decoded = try JSONCoding.decoder().decode(BudgetLeasesFile.self, from: Data(older.utf8))
        let details = PersistedLeaseDetails(
            checkout: "/tmp/p", kind: "test", label: "l", leaseId: "id", pid: 7, startedAt: Self.fixedNow)
        #expect(
            decoded
                == BudgetLeasesFile(leases: [
                    PersistedBudgetLease(holder: Self.fakeIdentity(11), lane: .fast, lease: details)
                ]))
        #expect(decoded.leases.first?.joinedHolders == nil)

        let withJoined = BudgetLeasesFile(leases: [
            PersistedBudgetLease(
                holder: Self.fakeIdentity(11), joinedHolders: [Self.fakeIdentity(12)], lane: .fast, lease: details)
        ])
        let encoded = try JSONCoding.encoder().encode(withJoined)
        #expect(
            String(decoding: encoded, as: UTF8.self)
                == #"{"leases":[{"holder":{"pid":11,"startMicroseconds":1,"startSeconds":1,"uniqueID":11},"joinedHolders":[{"pid":12,"startMicroseconds":1,"startSeconds":1,"uniqueID":12}],"lane":"fast","lease":{"checkout":"/tmp/p","kind":"test","label":"l","leaseId":"id","pid":7,"startedAt":"2025-07-18T19:46:40.000Z"}}]}"#
        )
        #expect(try JSONCoding.decoder().decode(BudgetLeasesFile.self, from: encoded) == withJoined)
        #expect(
            decoded.leases.first?.recordedHolders == [Self.fakeIdentity(11)]
                && withJoined.leases.first?.recordedHolders == [Self.fakeIdentity(11), Self.fakeIdentity(12)])
    }

    @Test func statusReportsTheTimeOfTheSampleItWasBuiltFrom() async throws {
        let dir = try TemporaryTree.directory(named: "budget-sampled-at")
        let probes = MutableProbes { $0.now = Self.fixedNow }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        #expect(await coordinator.status().sampledAt == Self.fixedNow)

        let later = Self.fixedNow.addingTimeInterval(7)
        probes.advance(to: later)
        #expect(await coordinator.status().sampledAt == later)
    }

    @Test func aStatusChangeThatMovesTheLiveDevServerRootsMakesTheSampleStaleAndOneThatLeavesThemAloneDoesNot()
        async throws
    {
        let dir = try TemporaryTree.directory(named: "budget-status-follow")
        let probes = MutableProbes {
            $0.devServerRoots = [9_001]
            $0.megabytes[9_001] = 1_500
        }
        let cadence = BudgetCadence(statusReuse: .seconds(3_600), steady: .seconds(3_600), warming: .seconds(3_600))
        let changes = StatusChangeSignal()
        let coordinator = BudgetCoordinator(
            configFile: dir.appending(path: "budget.json"), leasesFile: leasesFile(in: dir),
            probes: probes.makeProbes(cadence: cadence), statusChanges: changes)
        onTeardown { await coordinator.stop() }
        await coordinator.restore()
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "live", pid: 70_001))

        #expect(await coordinator.status().devServerMb == 1_500)
        #expect(try await eventually(within: .seconds(3)) { probes.devServerRootReads >= 3 })

        let readsBeforeQuietChange = probes.devServerRootReads
        changes.bump()
        #expect(try await eventually(within: .seconds(3)) { probes.devServerRootReads > readsBeforeQuietChange })
        let resampled = try await eventually(within: .milliseconds(300)) {
            _ = await coordinator.status()
            return probes.machineReads > 1
        }
        #expect(!resampled)

        probes.state.withLock { $0.devServerRoots = [] }
        changes.bump()
        let followed = try await eventually(within: .seconds(3)) { await coordinator.status().devServerMb == 0 }
        #expect(followed)
        #expect(probes.machineReads == 2)
    }

    @Test func waitersQueueInArrivalOrderEvenWhenAnEarlierAcquireFinishesReadingTheProcessTreeLast() async throws {
        let dir = try TemporaryTree.directory(named: "budget-arrival-order")
        let gate = Gate()
        let probes = MutableProbes {
            $0.ancestorGates = [70_002: gate]
            $0.physicalMb = 5_000
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        defer { gate.open() }

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "live", pid: 70_001))
        let earlier = acquiring(coordinator, acquireParams(checkout: dir, label: "earlier", pid: 70_002))
        #expect(try await eventually(within: .seconds(3)) { probes.state.withLock { $0.ancestorReads[70_002] } == 1 })
        let later = acquiring(coordinator, acquireParams(checkout: dir, label: "later", pid: 70_003))
        #expect(try await eventually(within: .seconds(3)) { await queuedLabels(coordinator) == ["later"] })

        gate.open()
        #expect(try await eventually(within: .seconds(3)) { await queuedLabels(coordinator) == ["earlier", "later"] })

        await coordinator.stop()
        #expect(try await answer(of: earlier) == .disconnected)
        #expect(try await answer(of: later) == .disconnected)
    }

    @Test func statusReadsThatOverlapOneSampleShareItsMachineReadAndItsFootprintPass() async throws {
        let dir = try TemporaryTree.directory(named: "budget-coalesce")
        let gate = Gate()
        let probes = MutableProbes {
            $0.devServerRoots = [9_001]
            $0.machineGates = [1: gate]
            $0.megabytes[9_001] = 1_500
        }
        let cadence = BudgetCadence(statusReuse: .seconds(3_600), steady: .seconds(3_600), warming: .seconds(3_600))
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(cadence: cadence))
        defer { gate.open() }

        let reads = (0..<5).map { _ in Task { await coordinator.status() } }
        #expect(try await eventually(within: .seconds(3)) { probes.machineReads == 1 })
        gate.open()
        var devServerMb: [Int] = []
        for read in reads { devServerMb.append(await read.value.devServerMb) }

        #expect(devServerMb == [1_500, 1_500, 1_500, 1_500, 1_500])
        #expect(probes.machineReads == 1)
        #expect(probes.footprintReads == 1)
    }

    @Test func aSampleWithNoDevServersAndNoLeasesReadsNoFootprints() async throws {
        let dir = try TemporaryTree.directory(named: "budget-no-footprints")
        let probes = MutableProbes()
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        _ = await coordinator.status()

        #expect(probes.machineReads == 1)
        #expect(probes.footprintReads == 0)
    }

    @Test func aSampleWithSeveralLeasesTakesOneFootprintPass() async throws {
        let dir = try TemporaryTree.directory(named: "budget-one-footprint-pass")
        let probes = MutableProbes {
            $0.devServerRoots = [9_001]
            $0.sampleStepSeconds = 1
        }
        let roots: [pid_t] = [70_001, 70_002, 70_003]
        for root in roots { probes.startRoot(root, mb: 100) }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        for root in roots {
            _ = try await admitOnRatedSample(
                coordinator, acquireParams(checkout: dir, label: "run-\(root)", pid: root))
        }
        #expect(await leaseLabels(coordinator).count == roots.count)

        let before = probes.footprintReads
        _ = await coordinator.status()
        #expect(probes.footprintReads - before == 1)
    }

    @Test func anAcquireWhileTheTimerRunsReusesItsObservationInsteadOfSampling() async throws {
        let dir = try TemporaryTree.directory(named: "budget-timer-observation")
        let probes = MutableProbes { $0.physicalMb = 5_000 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        let events = WaitingEvents()

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "live", pid: 70_001))
        let readsBefore = probes.machineReads
        let waiter = acquiring(
            coordinator, acquireParams(checkout: dir, label: "blocked", pid: 70_002), sendEvent: events.sink)
        #expect(try await eventually(within: .seconds(3)) { events.all.count == 1 })

        #expect(probes.machineReads == readsBefore)

        await coordinator.stop()
        #expect(try await answer(of: waiter) == .disconnected)
    }

    @Test func aDiskLowWaitLineForACheckoutNoProjectRegisteredDoesNotFlagIt() async throws {
        let dir = try TemporaryTree.directory(named: "budget-disk-unregistered")
        let probes = MutableProbes { $0.freeDiskMb = 9_000 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        let events = WaitingEvents()

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "first", pid: 70_001))
        let waiter = acquiring(
            coordinator, acquireParams(checkout: dir, label: "second", pid: 70_002), sendEvent: events.sink)
        #expect(try await eventually(within: .seconds(3)) { events.all.count == 1 })

        #expect(events.all.map(\.why.reason) == [.diskLow])
        #expect(events.all.map(\.registeredCheckout) == [nil])
        #expect(probes.state.withLock { $0.registeredChecks } == [canonicalProjectPath(dir.path)])

        await coordinator.stop()
        #expect(try await answer(of: waiter) == .disconnected)
    }

    @Test func aWaitLineForAReasonOtherThanDiskNeverAsksWhetherTheCheckoutIsRegistered() async throws {
        let dir = try TemporaryTree.directory(named: "budget-room-not-registry")
        let probes = MutableProbes { $0.physicalMb = 5_000 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        let events = WaitingEvents()

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "first", pid: 70_001))
        let waiter = acquiring(
            coordinator, acquireParams(checkout: dir, label: "second", pid: 70_002), sendEvent: events.sink)
        #expect(try await eventually(within: .seconds(3)) { events.all.count == 1 })

        #expect(events.all.map(\.why.reason) == [.room])
        #expect(probes.state.withLock { $0.registeredChecks } == [])

        await coordinator.stop()
        #expect(try await answer(of: waiter) == .disconnected)
    }

    @Test func aWaitLineNamesTheHeadWholeIncludingStoppedAndTheHeadsOwnLineNamesNobody() async throws {
        let dir = try TemporaryTree.directory(named: "budget-head-lines")
        let holders = Holders()
        defer { holders.killRemaining() }
        let sleeper = try holders.spawn()
        kill(sleeper.pid, SIGSTOP)
        #expect(try await eventually(within: .seconds(2)) { ProcessTree.isStopped(sleeper.pid) })
        let start = Self.fixedNow
        let probes = MutableProbes {
            $0.now = start
            $0.pressureLevel = 4
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(useLiveStoppedCheck: true))
        let followerEvents = WaitingEvents()
        let headEvents = WaitingEvents()

        let follower = acquiring(
            coordinator, acquireParams(checkout: dir, label: "follower", pid: 70_002), sendEvent: followerEvents.sink)
        #expect(try await eventually(within: .seconds(3)) { followerEvents.all.count == 1 })
        let head = acquiring(
            coordinator, acquireParams(checkout: dir, label: "head", lane: .fast, pid: sleeper.pid),
            sendEvent: headEvents.sink)
        #expect(try await eventually(within: .seconds(3)) { headEvents.all.count == 1 })

        probes.advance(to: start.addingTimeInterval(1))
        let status = await coordinator.status()
        #expect(try await eventually(within: .seconds(3)) { followerEvents.all.count == 2 && headEvents.all.count == 2 })

        let headWaiterId = try #require(status.queue.first { $0.label == "head" }).waiterId
        #expect(
            followerEvents.all.last?.head
                == BudgetWaiterInfo(
                    checkout: canonicalProjectPath(dir.path), kind: "test", label: "head", lane: .fast,
                    pid: Int(sleeper.pid), queuedAt: start, stopped: true, waiterId: headWaiterId))
        #expect(headEvents.all.last?.head == nil)

        await coordinator.stop()
        #expect(try await answer(of: follower) == .disconnected)
        #expect(try await answer(of: head) == .disconnected)
    }

    @Test func anAcquireWhoseConnectionClosesWhileItReadsTheProcessTreeIsDroppedBeforeItQueues() async throws {
        let dir = try TemporaryTree.directory(named: "budget-closed-mid-acquire")
        let logDir = dir.appending(path: "logs/daemon")
        let gate = Gate()
        let closed = OSAllocatedUnfairLock(initialState: false)
        let probes = MutableProbes { $0.ancestorGates = [70_001: gate] }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))
        defer { gate.open() }

        let acquisition = acquiring(
            coordinator, acquireParams(checkout: dir, label: "closing", pid: 70_001),
            isClosed: { closed.withLock { $0 } })
        #expect(try await eventually(within: .seconds(3)) { probes.state.withLock { $0.ancestorReads[70_001] } == 1 })
        closed.withLock { $0 = true }
        gate.open()

        #expect(try await answer(of: acquisition) == .disconnected)
        let status = await coordinator.status()
        #expect(status.queue.isEmpty)
        #expect(status.leases.isEmpty)
        #expect(try readBudgetLog(in: logDir) == [])
    }

    @Test func aQueuedWaiterWhoseConnectionClosedIsDroppedOnTheNextPassAndLogged() async throws {
        let dir = try TemporaryTree.directory(named: "budget-closed-queued")
        let logDir = dir.appending(path: "logs/daemon")
        let probes = MutableProbes { $0.physicalMb = 5_000 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))
        let closed = OSAllocatedUnfairLock(initialState: false)

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "live", pid: 70_001))
        let waiter = acquiring(
            coordinator, acquireParams(checkout: dir, label: "closing", pid: 70_002),
            isClosed: { closed.withLock { $0 } })
        #expect(try await eventually(within: .seconds(3)) { await queuedLabels(coordinator) == ["closing"] })

        closed.withLock { $0 = true }
        _ = await coordinator.status()

        #expect(try await answer(of: waiter, within: .seconds(3)) == .disconnected)
        #expect(await queuedLabels(coordinator) == [])
        let abandoned = try readBudgetLog(in: logDir).filter { $0.event == .abandoned }
        #expect(abandoned.map(\.label) == ["closing"])
        #expect(abandoned.map(\.reason) == [.disconnect])
    }

    @Test func aWarmingLeaseThatEndsItsWarmupFreesRoomAndAdmitsTheWaiterOnThatSamplePass() async throws {
        let dir = try TemporaryTree.directory(named: "budget-warmup-frees-room")
        let start = Self.fixedNow
        let probes = MutableProbes {
            $0.now = start
            $0.physicalMb = 5_000
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        let events = WaitingEvents()

        let root: pid_t = 70_100
        probes.startRoot(root, mb: 0)
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "suite", pid: root))
        probes.startRoot(root, mb: 1_500)
        probes.advance(to: start.addingTimeInterval(1))
        #expect(try #require(await coordinator.status().leases.first).warming)

        let waiter = acquiring(
            coordinator, acquireParams(checkout: dir, label: "waiter", pid: 70_101), sendEvent: events.sink)
        #expect(
            try await eventually(within: .seconds(3)) {
                events.sawReason(BudgetWaitReason(reason: .room, roomMb: 1_702))
            })

        probes.state.withLock {
            $0.megabytes[root] = 1_200
            $0.now = start.addingTimeInterval(11.5)
        }
        let stillWarming = await coordinator.status()
        #expect(stillWarming.queue.map(\.label) == ["waiter"])

        probes.advance(to: start.addingTimeInterval(12))
        let warmed = await coordinator.status()
        #expect(warmed.leases.map(\.label) == ["suite", "waiter"])
        #expect(warmed.queue.isEmpty)
        _ = try await answer(of: waiter)
    }
}
