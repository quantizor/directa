import Darwin
import DirectaKit
import DirectaTestSupport
import Foundation
import os
import Testing

@testable import DirectaDaemonCore

@Suite(.serialized, .temporaryTree) struct BudgetCoordinatorTests {
    /** A wall-clock instant with whole milliseconds, so a lease's `startedAt`
        survives the file's millisecond timestamps unchanged. */
    private static let fixedNow = Date(timeIntervalSince1970: 1_752_868_000)

    /** Timers that never fire inside a test: every sample comes from a
        `status()` call, each of which takes a new one. */
    private static let manualCadence = BudgetCadence(
        statusReuse: .zero, steady: .seconds(3_600), warming: .seconds(3_600))

    private static let liveCadence = BudgetCadence(
        statusReuse: .zero, steady: .milliseconds(100), warming: .milliseconds(25))

    private static func fakeIdentity(_ pid: pid_t) -> ProcessIdentity {
        ProcessIdentity(pid: pid, startMicroseconds: 1, startSeconds: 1, uniqueID: UInt64(pid))
    }

    private final class MutableProbes: Sendable {
        struct State {
            var ancestorPids: [pid_t: [pid_t]] = [:]
            var cpuTicks: BudgetCpuTicks?
            var daemonPid: pid_t = 4_000_000
            var devServerRoots: [pid_t] = []
            var footprintReads = 0
            var footprintsUnreadable = false
            var freeDiskMb: Int? = 80_000
            var machineReads = 0
            var megabytes: [pid_t: Int] = [:]
            var now = BudgetCoordinatorTests.fixedNow
            var occupiedMb: Int? = 10_000
            var physicalMb = 32_768
            var pressureLevel: Int? = 1
            var registeredProjects: Set<String> = []
            var running: [pid_t: ProcessIdentity] = [:]
            var swapTrafficBytes: UInt64?
        }

        let state: OSAllocatedUnfairLock<State>

        init(_ configure: (inout State) -> Void = { _ in }) {
            var initial = State()
            configure(&initial)
            self.state = OSAllocatedUnfairLock(initialState: initial)
        }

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
            useLiveStoppedCheck: Bool = false
        ) -> BudgetProbes {
            let box = self
            return BudgetProbes(
                ancestorPids: { pid in box.state.withLock { $0.ancestorPids[pid] ?? [] } },
                cadence: cadence,
                daemonPid: state.withLock { $0.daemonPid },
                devServerRootPids: { box.state.withLock { $0.devServerRoots } },
                footprints: { roots in
                    box.state.withLock { state in
                        state.footprintReads += 1
                        var identities: [pid_t: ProcessIdentity] = [:]
                        var megabytes: [pid_t: Int] = [:]
                        for root in roots {
                            if let identity = state.running[root] { identities[root] = identity }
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
                    box.state.withLock { $0.registeredProjects.contains(path) }
                },
                machineSample: {
                    box.state.withLock { state in
                        state.machineReads += 1
                        return BudgetMachineSample(
                            at: state.now,
                            cpuTicks: state.cpuTicks,
                            freeDiskMb: state.freeDiskMb,
                            occupiedMb: state.occupiedMb,
                            physicalMb: state.physicalMb,
                            pressureLevel: state.pressureLevel,
                            swapTrafficBytes: state.swapTrafficBytes)
                    }
                },
                now: { box.state.withLock { $0.now } },
                processIdentity: processIdentity ?? { pid in
                    box.state.withLock { $0.running[pid] } ?? ProcessTree.identity(of: pid)
                },
                waitLineInterval: 0.05)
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

    private func directCoordinator(
        in dir: URL, probes: BudgetProbes, log: TelemetryLog? = nil
    ) -> BudgetCoordinator {
        BudgetCoordinator(
            configFile: dir.appending(path: "budget.json"),
            leasesFile: leasesFile(in: dir),
            log: log,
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
        checkout: URL, holderPid: pid_t? = nil, label: String, lane: BudgetLane = .default, pid: pid_t
    ) -> BudgetAcquireParams {
        BudgetAcquireParams(
            checkout: checkout.path, holderPid: holderPid.map(Int.init), kind: "test", label: label,
            lane: lane, pid: Int(pid))
    }

    private func admit(
        _ coordinator: BudgetCoordinator, _ params: BudgetAcquireParams, connectionId: UUID = UUID()
    ) async throws -> BudgetAcquireResult {
        let outcome = try await coordinator.acquire(
            params: params, connectionId: connectionId, isClosed: { false }, sendEvent: { _ in })
        guard case .admitted(let result) = outcome else {
            Issue.record("expected \(params.label) to be admitted, got \(outcome)")
            throw WireError(code: .internalError, message: "not admitted")
        }
        return result
    }

    private func details(
        _ params: BudgetAcquireParams, _ result: BudgetAcquireResult, pid: pid_t
    ) -> PersistedLeaseDetails {
        PersistedLeaseDetails(
            checkout: canonicalProjectPath(params.checkout), kind: params.kind, label: params.label,
            leaseId: result.leaseId, pid: Int(pid), startedAt: Self.fixedNow)
    }

    private func queuedLabels(_ coordinator: BudgetCoordinator) async -> [String] {
        await coordinator.status().queue.map(\.label)
    }

    private func leaseLabels(_ coordinator: BudgetCoordinator) async -> [String] {
        await coordinator.status().leases.map(\.label)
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

    @Test func aFastRunTakesTheRoomADefaultRunNeedsAndAFullRoomAdmitsOneAheadOfTheNext() async throws {
        let dir = try TemporaryTree.directory(named: "budget-lanes")
        let probes = MutableProbes { $0.occupiedMb = 24_444 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        defer { Task { await coordinator.stop() } }
        let events = WaitingEvents()

        let firstConnection = UUID()
        let first = try await admit(
            coordinator, acquireParams(checkout: dir, label: "l1", lane: .fast, pid: 70_001),
            connectionId: firstConnection)
        #expect(first.lane == .fast)
        _ = await coordinator.status()

        let defaultTask = Task {
            try await coordinator.acquire(
                params: acquireParams(checkout: dir, label: "default-waiter", pid: 70_002),
                connectionId: UUID(), isClosed: { false }, sendEvent: events.sink)
        }
        let sawRoom = try await eventually(within: .seconds(3)) {
            events.sawReason(BudgetWaitReason(reason: .room, roomMb: 3_000))
        }
        #expect(sawRoom)

        let fastConnection = UUID()
        let fast = try await admit(
            coordinator, acquireParams(checkout: dir, label: "fast-waiter", lane: .fast, pid: 70_003),
            connectionId: fastConnection)
        #expect(fast.lane == .fast)
        #expect(await queuedLabels(coordinator) == ["default-waiter"])

        let secondDefaultTask = Task {
            try await coordinator.acquire(
                params: acquireParams(checkout: dir, label: "second-default", pid: 70_004),
                connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
        }
        let bothQueued = try await eventually(within: .seconds(3)) {
            await queuedLabels(coordinator) == ["default-waiter", "second-default"]
        }
        #expect(bothQueued)

        probes.state.withLock { $0.occupiedMb = 24_000 }
        try await coordinator.release(leaseId: first.leaseId, connectionId: firstConnection)
        try await coordinator.release(leaseId: fast.leaseId, connectionId: fastConnection)
        let oneFits = try await eventually(within: .seconds(3)) {
            let status = await coordinator.status()
            return status.leases.map(\.label) == ["default-waiter"] && status.queue.map(\.label) == ["second-default"]
        }
        #expect(oneFits)

        await coordinator.stop()
        _ = try? await defaultTask.value
        #expect(try await secondDefaultTask.value == .disconnected)
    }

    @Test func theIdleLaneWaitsForSpareCpuAndStartsOnceItHasStayedIdle() async throws {
        let dir = try TemporaryTree.directory(named: "budget-cpu")
        let start = Self.fixedNow
        let probes = MutableProbes {
            $0.cpuTicks = BudgetCpuTicks(idle: 100, nice: 0, system: 100, user: 800)
            $0.now = start
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        defer { Task { await coordinator.stop() } }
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

        let idleTask = Task {
            try await coordinator.acquire(
                params: acquireParams(checkout: dir, label: "background", lane: .idle, pid: 70_002),
                connectionId: UUID(), isClosed: { false }, sendEvent: events.sink)
        }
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
            $0.now = start.addingTimeInterval(33)
        }
        #expect(await coordinator.status().cpuSpare)
        guard case .admitted(let admitted) = try await idleTask.value else {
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
        defer { Task { await coordinator.stop() } }
        let events = WaitingEvents()

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "running", pid: 70_001))
        let first = await coordinator.status()
        #expect(first.swapMbPerSecond == nil)
        #expect(!first.swapping)

        probes.state.withLock {
            $0.swapTrafficBytes = 30 * 1_048_576
            $0.now = start.addingTimeInterval(1)
        }
        let swapping = await coordinator.status()
        #expect(swapping.swapMbPerSecond == 30.0)
        #expect(swapping.swapping)

        let defaultTask = Task {
            try await coordinator.acquire(
                params: acquireParams(checkout: dir, label: "waits", pid: 70_002),
                connectionId: UUID(), isClosed: { false }, sendEvent: events.sink)
        }
        let sawSwapping = try await eventually(within: .seconds(3)) {
            events.sawReason(BudgetWaitReason(reason: .swapping, swapMbPerSecond: 30.0))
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

        probes.state.withLock { $0.now = start.addingTimeInterval(100) }
        #expect(await !coordinator.status().swapping)
        guard case .admitted(let admitted) = try await defaultTask.value else {
            Issue.record("expected the default run to start once swap traffic stayed quiet")
            return
        }
        #expect(admitted.lane == .default)
    }

    @Test func criticalPressureHoldsEvenALoneRunAndTheFirstAcquireAfterIdleSamplesBeforeDeciding() async throws {
        let dir = try TemporaryTree.directory(named: "budget-critical")
        let probes = MutableProbes { $0.pressureLevel = 4 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        defer { Task { await coordinator.stop() } }
        let events = WaitingEvents()
        #expect(probes.machineReads == 0)

        let task = Task {
            try await coordinator.acquire(
                params: acquireParams(checkout: dir, label: "gated", pid: 70_001),
                connectionId: UUID(), isClosed: { false }, sendEvent: events.sink)
        }
        let sawCritical = try await eventually(within: .seconds(3)) {
            events.sawReason(BudgetWaitReason(pressureLevel: 4, reason: .critical))
        }
        #expect(sawCritical)
        #expect(probes.machineReads >= 1)

        probes.state.withLock { $0.pressureLevel = 1 }
        let status = await coordinator.status()
        #expect(!status.critical)
        guard case .admitted = try await task.value else {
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
        defer { Task { await coordinator.stop() } }

        let root: pid_t = 70_100
        probes.startRoot(root, mb: 0)
        let connection = UUID()
        let params = acquireParams(checkout: dir, label: "suite", pid: root)
        let lease = try await admit(
            coordinator, params, connectionId: connection)
        probes.startRoot(root, mb: 2_500)

        probes.advance(to: start.addingTimeInterval(1))
        let opened = try #require(await coordinator.status().leases.first)
        #expect(opened.warming)
        #expect(opened.peakMb == 2_500)
        #expect(opened.chargeMb == 4_096)

        probes.state.withLock {
            $0.megabytes[root] = 2_000
            $0.now = start.addingTimeInterval(11.5)
        }
        #expect(try #require(await coordinator.status().leases.first).warming)

        probes.advance(to: start.addingTimeInterval(12))
        let warmed = try #require(await coordinator.status().leases.first)
        #expect(!warmed.warming)
        #expect(warmed.peakMb == 2_500)
        #expect(warmed.chargeMb == 2_500)

        try await coordinator.release(leaseId: lease.leaseId, connectionId: connection)
        let record = try #require(try readBudgetLog(in: logDir).last)
        #expect(record.event == .released)
        #expect(record.warmupEnd == .stable)
        #expect(record.warmupSeconds == 12)
        #expect(record.peakMb == 2_500)
        #expect(record.holdSeconds == 12)
    }

    @Test func aWarmupEndsCappedWhenReadingsKeepSwinging() async throws {
        let dir = try TemporaryTree.directory(named: "budget-capped")
        let logDir = dir.appending(path: "logs/daemon")
        let start = Self.fixedNow
        let probes = MutableProbes { $0.now = start }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))
        defer { Task { await coordinator.stop() } }

        let root: pid_t = 70_101
        probes.startRoot(root, mb: 0)
        let connection = UUID()
        let lease = try await admit(
            coordinator, acquireParams(checkout: dir, label: "swinging", lane: .fast, pid: root),
            connectionId: connection)

        let readings: [(seconds: Double, mb: Int)] = [(1, 3_000), (2.5, 1_000), (4, 3_000), (6, 1_000)]
        for reading in readings {
            probes.startRoot(root, mb: reading.mb)
            probes.advance(to: start.addingTimeInterval(reading.seconds))
            #expect(try #require(await coordinator.status().leases.first).warming)
        }
        probes.startRoot(root, mb: 3_000)
        probes.advance(to: start.addingTimeInterval(10))
        let capped = try #require(await coordinator.status().leases.first)
        #expect(!capped.warming)
        #expect(capped.chargeMb == 3_000)

        try await coordinator.release(leaseId: lease.leaseId, connectionId: connection)
        let record = try #require(try readBudgetLog(in: logDir).last)
        #expect(record.warmupEnd == .capped)
        #expect(record.warmupSeconds == 10)
    }

    @Test func aLeaseThatEndsWhileWarmingRecordsEndedAndAWarmedPeakNeverDecreases() async throws {
        let dir = try TemporaryTree.directory(named: "budget-ended")
        let logDir = dir.appending(path: "logs/daemon")
        let start = Self.fixedNow
        let probes = MutableProbes { $0.now = start }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(), log: makeLog(in: logDir))
        defer { Task { await coordinator.stop() } }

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
        defer { Task { await coordinator.stop() } }

        let root: pid_t = 70_104
        probes.startRoot(root, mb: 0)
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "tree", pid: root))
        probes.startRoot(root, mb: 2_000)
        let measured = await coordinator.status()
        #expect(measured.devServerMb == 1_500)
        #expect(measured.governedMb == 4_096 + 1_500)
        #expect(measured.pendingMb == 4_096 - 2_000)

        probes.state.withLock {
            $0.footprintsUnreadable = true
            $0.megabytes[9_001] = 0
            $0.megabytes[root] = 0
        }
        let unreadable = await coordinator.status()
        #expect(unreadable.devServerMb == 1_500)
        #expect(unreadable.pendingMb == 4_096 - 2_000)

        probes.state.withLock {
            $0.footprintsUnreadable = false
            $0.running[root] = ProcessIdentity(pid: root, startMicroseconds: 9, startSeconds: 9, uniqueID: 9)
            $0.megabytes[root] = 7_000
        }
        let recycled = await coordinator.status()
        #expect(recycled.leases.first?.peakMb == 2_000)
        #expect(recycled.pendingMb == 4_096)
    }

    @Test func pendingMemoryShrinksAsReadingsArriveAndHeadroomFollowsIt() async throws {
        let dir = try TemporaryTree.directory(named: "budget-pending")
        let probes = MutableProbes()
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        defer { Task { await coordinator.stop() } }

        let root: pid_t = 70_105
        probes.startRoot(root, mb: 0)
        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "growing", pid: root))
        probes.startRoot(root, mb: 1_000)
        let early = await coordinator.status()
        #expect(early.pendingMb == 3_096)
        #expect(early.headroomMb == 32_768 - 10_000 - 3_096 - 3_276)
        #expect(early.occupiedMb == 10_000)
        #expect(early.thresholdMb == 24_576)
        #expect(early.roomMb == min(24_576 - 4_096, 32_768 - 10_000 - 3_096 - 3_276))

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
        defer { Task { await coordinator.stop() } }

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
        defer { Task { await coordinator.stop() } }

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
        defer { Task { await coordinator.stop() } }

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
        defer { Task { await coordinator.stop() } }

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

        try await coordinator.release(leaseId: first.leaseId, connectionId: connection)
        try await Task.sleep(for: .milliseconds(150))
        let afterRelease = probes.machineReads
        let tickedAfterRelease = try await eventually(within: .milliseconds(300)) {
            probes.machineReads != afterRelease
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
        try seed(
            [
                PersistedBudgetLease(
                    holder: holder.identity,
                    lease: PersistedLeaseDetails(
                        checkout: "/tmp/p", kind: "test", label: "restored", leaseId: "restored",
                        pid: Int(holder.pid), startedAt: Self.fixedNow))
            ], in: dir)
        let probes = MutableProbes()
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(cadence: Self.liveCadence))
        defer { Task { await coordinator.stop() } }
        await coordinator.restore()
        #expect(try await eventually(within: .seconds(3)) { probes.machineReads >= 2 })

        try await holders.end(holder.pid)
        let reclaimed = try await eventually(within: .seconds(5)) { await coordinator.status().leases.isEmpty }
        #expect(reclaimed)
        try await Task.sleep(for: .milliseconds(250))
        let stoppedAt = probes.machineReads
        #expect(!(try await eventually(within: .milliseconds(400)) { probes.machineReads != stoppedAt }))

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
        try seed(
            [
                PersistedBudgetLease(
                    holder: holder.identity,
                    lease: PersistedLeaseDetails(
                        checkout: "/tmp/p", kind: "test", label: "restored", leaseId: "restored",
                        pid: Int(holder.pid), startedAt: Self.fixedNow))
            ], in: dir)
        let probes = MutableProbes()
        let cadence = BudgetCadence(statusReuse: .zero, steady: .milliseconds(400), warming: .milliseconds(20))
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes(cadence: cadence))
        defer { Task { await coordinator.stop() } }
        await coordinator.restore()

        let firstSample = try await eventually(within: .seconds(3)) { probes.machineReads >= 1 }
        #expect(firstSample)
        let steadyFrom = probes.machineReads
        try await Task.sleep(for: .milliseconds(300))
        #expect(probes.machineReads - steadyFrom <= 1)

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
        #expect(try await waiter.value == .disconnected)
        try await holders.end(holder.pid)
    }

    @Test func aHoldRootsAtTheHolderWhenItsPidIsLaunchdTheDaemonOrADaemonAncestor() async throws {
        let dir = try TemporaryTree.directory(named: "budget-root")
        let probes = MutableProbes {
            $0.ancestorPids[4_242] = [500, 600]
            $0.daemonPid = 4_242
        }
        let coordinator = directCoordinator(
            in: dir, probes: probes.makeProbes(processIdentity: { Self.fakeIdentity($0) }))
        defer { Task { await coordinator.stop() } }

        let cases: [(label: String, pid: pid_t, holder: pid_t?, root: pid_t, measured: Bool)] = [
            ("normal", 700, 70_002, 700, true),
            ("launchd", 1, 70_003, 70_003, true),
            ("daemon", 4_242, 70_004, 70_004, true),
            ("ancestor", 600, 70_005, 70_005, true),
            ("both-barred", 500, 4_242, 500, false),
        ]
        var results: [String: BudgetAcquireResult] = [:]
        for item in cases {
            results[item.label] = try await admit(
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

    @Test func aRowAnOlderDaemonWroteDecodesAndRestoresWarmedAtTheDefaultLaneRootedAtItsHolder() async throws {
        let dir = try TemporaryTree.directory(named: "budget-old-rows")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let identity = holder.identity
        let oldRow =
            #"{"leases":[{"holder":{"pid":\#(identity.pid),"startMicroseconds":\#(identity.startMicroseconds),"startSeconds":\#(identity.startSeconds),"uniqueID":\#(identity.uniqueID ?? 0)},"lease":{"backfill":true,"checkout":"/tmp/p","kind":"test","label":"old","leaseId":"old-1","memoryMb":4000,"pid":4242,"startedAt":"2025-07-18T19:46:40.000Z","workers":3}}]}"#
        try Data(oldRow.utf8).write(to: leasesFile(in: dir))

        let decoded = try #require(try onDisk(dir))
        #expect(decoded.leases.count == 1)
        #expect(decoded.leases[0].lane == nil)
        #expect(decoded.leases[0].root == nil)
        #expect(decoded.leases[0].lease.leaseId == "old-1")
        #expect(decoded.leases[0].lease.pid == 4_242)

        let probes = MutableProbes()
        probes.state.withLock {
            $0.running[holder.pid] = identity
            $0.megabytes[holder.pid] = 2_500
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        defer { Task { await coordinator.stop() } }
        await coordinator.restore()

        let before = try #require(await coordinator.status().leases.first)
        #expect(before.lane == .default)
        #expect(!before.warming)
        #expect(before.peakMb == 2_500)
        #expect(before.chargeMb == 2_500)
        #expect(before.pid == 4_242)

        probes.state.withLock { $0.megabytes[holder.pid] = 1_200 }
        let later = try #require(await coordinator.status().leases.first)
        #expect(later.peakMb == 2_500)
        #expect(later.chargeMb == 2_500)

        try await holders.end(holder.pid)
    }

    @Test func aRestoredLeaseStartsWarmedAndItsPeakStartsAtItsFirstReading() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restore-warmed")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let root = try holders.spawn()
        let row = PersistedBudgetLease(
            holder: holder.identity, lane: .fast,
            lease: PersistedLeaseDetails(
                checkout: "/tmp/p", kind: "test", label: "restored", leaseId: "restored-1",
                pid: Int(root.pid), startedAt: Self.fixedNow),
            root: root.identity)
        try seed([row], in: dir)
        let probes = MutableProbes()
        probes.state.withLock {
            $0.running[root.pid] = root.identity
            $0.megabytes[root.pid] = 800
        }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        defer { Task { await coordinator.stop() } }
        await coordinator.restore()

        let status = await coordinator.status()
        let lease = try #require(status.leases.first)
        #expect(lease.lane == .fast)
        #expect(!lease.warming)
        #expect(lease.peakMb == 800)
        #expect(lease.chargeMb == 800)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [row]))

        try await holders.end(holder.pid, root.pid)
    }

    @Test func fifoOverRealSocketsAdmitsLanesInPriorityOrderWhenAGateOpens() async throws {
        let logDir = try TemporaryTree.directory(named: "budget-socket-log")
        let probes = MutableProbes {
            $0.pressureLevel = 4
        }
        let env = try await startBudgetServer(
            probes: probes.makeProbes(cadence: Self.liveCadence), log: makeLog(in: logDir))
        defer { Task { await env.cleanup() } }

        let labels: [(String, BudgetLane)] = [("idle-run", .idle), ("default-run", .default), ("fast-run", .fast)]
        var clients: [DaemonClient] = []
        var tasks: [Task<BudgetAcquireResult, Error>] = []
        for (label, lane) in labels {
            let client = DaemonClient(socketPath: env.socketPath)
            clients.append(client)
            tasks.append(
                Task {
                    try await client.requestWithEvents(
                        .budgetAcquire,
                        params: BudgetAcquireParams(
                            checkout: "/tmp/p", kind: "test", label: label, lane: lane, pid: Int(getpid())),
                        expecting: BudgetAcquireResult.self,
                        readTimeoutSeconds: 10,
                        onEvent: { _, _ in })
                })
            let queued = try await eventually(within: .seconds(3)) {
                await env.coordinator.status().queue.count == tasks.count
            }
            #expect(queued)
        }

        probes.state.withLock { $0.pressureLevel = 1 }
        var granted: [BudgetAcquireResult] = []
        for task in tasks { granted.append(try await task.value) }
        #expect(granted.map(\.lane) == [.idle, .default, .fast])

        let admitted = try readBudgetLog(in: logDir).filter { $0.event == .admitted }
        #expect(admitted.map(\.label) == ["fast-run", "default-run", "idle-run"])
        for client in clients { await client.close() }
    }

    @Test func sigkillOfLeasedProcessImmediatelyReclaimsLeaseAndAdmitsWaiter() async throws {
        let probes = MutableProbes { $0.occupiedMb = 24_000 }
        let env = try await startBudgetServer(probes: probes.makeProbes(cadence: Self.liveCadence))
        defer { Task { await env.cleanup() } }

        let script = """
        import json, os, socket, sys, time
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(sys.argv[1])
        f = s.makefile('rwb', buffering=0)
        f.readline()
        req = {"id":"1","method":"budget.acquire","params":{"checkout":"/tmp/p","kind":"test","label":"victim","pid":os.getpid()}}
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

        let waiter = DaemonClient(socketPath: env.socketPath)
        defer { Task { await waiter.close() } }
        let waiterTask = Task {
            try await waiter.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "test", label: "after-kill", pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { _, _ in })
        }
        let queued = try await eventually(within: .seconds(3)) {
            await queuedLabels(env.coordinator) == ["after-kill"]
        }
        #expect(queued)

        kill(victimPid, SIGKILL)
        let waiterResult = try await waiterTask.value
        #expect(waiterResult.lane == .default)

        let status = await env.coordinator.status()
        #expect(status.leases.map(\.label) == ["after-kill"])
        #expect(status.queue.isEmpty)
        await waiter.close()
    }

    @Test func sigkillOfQueuedHeadWaiterRemovesItAndLeavesTheNextWaiterQueued() async throws {
        let probes = MutableProbes { $0.occupiedMb = 24_000 }
        let env = try await startBudgetServer(probes: probes.makeProbes(cadence: Self.liveCadence))
        defer { Task { await env.cleanup() } }

        let holder = DaemonClient(socketPath: env.socketPath)
        defer { Task { await holder.close() } }
        let held = try await holder.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p", kind: "test", label: "holder", pid: Int(getpid())),
            expecting: BudgetAcquireResult.self)

        let script = """
        import json, os, socket, sys, time
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(sys.argv[1])
        f = s.makefile('rwb', buffering=0)
        f.readline()
        req = {"id":"1","method":"budget.acquire","params":{"checkout":"/tmp/p","kind":"browser","label":"queued-victim","pid":os.getpid()}}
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
            await queuedLabels(env.coordinator) == ["queued-victim"]
        }
        #expect(victimQueued)

        let waiter2 = DaemonClient(socketPath: env.socketPath)
        defer { Task { await waiter2.close() } }
        let waiter2Task = Task {
            try await waiter2.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "test", label: "second", pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { _, _ in })
        }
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
        let admitted = try await waiter2Task.value
        #expect(admitted.lane == .default)

        await waiter2.close()
        await holder.close()
    }

    @Test func criticalPressureGatesALoneRunAndConfigureWakesAWaiterThePercentHeld() async throws {
        let probes = MutableProbes { $0.pressureLevel = 4 }
        let env = try await startBudgetServer(probes: probes.makeProbes(cadence: Self.liveCadence))
        defer { Task { await env.cleanup() } }

        let events = WaitingEvents()
        let client = DaemonClient(socketPath: env.socketPath)
        defer { Task { await client.close() } }
        let acquireTask = Task {
            try await client.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "test", label: "gated", pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { name, frame in
                    guard name == BudgetWireEvent.waiting else { return }
                    events.sink(frame)
                })
        }
        let sawCritical = try await eventually(within: .seconds(3)) {
            events.sawReason(BudgetWaitReason(pressureLevel: 4, reason: .critical))
        }
        #expect(sawCritical)

        probes.state.withLock { $0.pressureLevel = 1 }
        let admitted = try await acquireTask.value
        #expect(admitted.lane == .default)

        let cfg10 = try await client.request(
            .budgetConfigure, params: BudgetConfigureParams(sharePercent: 10),
            expecting: BudgetStatusResult.self)
        #expect(cfg10.sharePercent == 10)
        #expect(cfg10.thresholdMb == 3_276)
        #expect(try AtomicFile.load(BudgetConfigFile.self, from: env.configFile)?.sharePercent == 10)

        let bigWaiter = DaemonClient(socketPath: env.socketPath)
        defer { Task { await bigWaiter.close() } }
        let bigTask = Task {
            try await bigWaiter.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "build", label: "big", pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { _, _ in })
        }
        let bigQueued = try await eventually(within: .seconds(3)) {
            await queuedLabels(env.coordinator) == ["big"]
        }
        #expect(bigQueued)

        let cfg75 = try await client.request(
            .budgetConfigure, params: BudgetConfigureParams(sharePercent: 75),
            expecting: BudgetStatusResult.self)
        #expect(cfg75.sharePercent == 75)
        _ = try await bigTask.value

        await #expect(throws: WireError.self) {
            _ = try await client.request(
                .budgetConfigure, params: BudgetConfigureParams(sharePercent: 5),
                expecting: BudgetStatusResult.self)
        }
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
        defer { Task { await coordinator.stop() } }
        #expect(await coordinator.status().sharePercent == 55)
    }

    @Test func detectsStoppedHeadWaiterAndEnforcesReleaseOwnershipAndAncestorJoin() async throws {
        let probes = MutableProbes {
            $0.ancestorPids[99_999] = [55_555]
            $0.occupiedMb = 24_000
        }
        let env = try await startBudgetServer(
            probes: probes.makeProbes(cadence: Self.liveCadence, useLiveStoppedCheck: true))
        defer { Task { await env.cleanup() } }

        let holder = DaemonClient(socketPath: env.socketPath)
        defer { Task { await holder.close() } }
        let lease = try await holder.request(
            .budgetAcquire,
            params: BudgetAcquireParams(checkout: "/tmp/p", kind: "test", label: "parent", pid: 55_555),
            expecting: BudgetAcquireResult.self)

        let intruder = DaemonClient(socketPath: env.socketPath)
        defer { Task { await intruder.close() } }
        await #expect(throws: WireError.self) {
            _ = try await intruder.request(
                .budgetRelease,
                params: BudgetReleaseParams(leaseId: lease.leaseId),
                expecting: WireEmpty.self)
        }

        let child = DaemonClient(socketPath: env.socketPath)
        defer { Task { await child.close() } }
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

        let stoppedWaiter = DaemonClient(socketPath: env.socketPath)
        defer { Task { await stoppedWaiter.close() } }
        let waitTask = Task {
            try? await stoppedWaiter.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: "/tmp/p", kind: "browser", label: "stopped-head", pid: Int(sleeperPid)),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { _, _ in })
        }
        let sawStopped = try await eventually(within: .seconds(3)) {
            let status = await env.coordinator.status()
            return status.queue.first?.label == "stopped-head" && status.queue.first?.stopped == true
        }
        #expect(sawStopped)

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
        let env = try await startBudgetServer(probes: probes.makeProbes(cadence: Self.liveCadence))
        defer { Task { await env.cleanup() } }

        let holder = DaemonClient(socketPath: env.socketPath)
        defer { Task { await holder.close() } }
        let first = try await holder.request(
            .budgetAcquire,
            params: BudgetAcquireParams(checkout: projectPath, kind: "test", label: "first", pid: Int(getpid())),
            expecting: BudgetAcquireResult.self)

        let events = WaitingEvents()
        let waiter = DaemonClient(socketPath: env.socketPath)
        defer { Task { await waiter.close() } }
        let waitTask = Task {
            try await waiter.requestWithEvents(
                .budgetAcquire,
                params: BudgetAcquireParams(
                    checkout: projectPath, kind: "guardrails", label: "second", pid: Int(getpid())),
                expecting: BudgetAcquireResult.self,
                readTimeoutSeconds: 10,
                onEvent: { name, frame in
                    guard name == BudgetWireEvent.waiting else { return }
                    events.sink(frame)
                })
        }

        let gotDiskHint = try await eventually(within: .seconds(3)) {
            events.all.contains { $0.why.reason == .diskLow && $0.registeredCheckout == true }
        }
        #expect(gotDiskHint)

        _ = try await holder.request(
            .budgetRelease, params: BudgetReleaseParams(leaseId: first.leaseId), expecting: WireEmpty.self)
        _ = try await waitTask.value
        await waiter.close()
        await holder.close()
    }

    @Test func liveProbesReadTheMachineAndTheProcessTree() throws {
        let selfPid = getpid()
        let ancestors = ProcessTree.ancestorPids(of: selfPid)
        #expect(ancestors.first == getppid())
        #expect(ProcessTree.ancestorPids(of: 1).isEmpty)
        #expect(ProcessTree.ancestorPids(of: selfPid, maxDepth: 1).count <= 1)
        #expect(BudgetProbes.readFreeDiskMb(at: "/tmp") != nil)
        #expect(BudgetProbes.readFreeDiskMb(at: "/nonexistent-directa-path-check") == nil)

        let sample = BudgetProbes.readMachineSample(at: Self.fixedNow, diskPath: "/tmp")
        let physicalMb = BudgetPolicy.physicalMemoryMb(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
        #expect(sample.at == Self.fixedNow)
        #expect(sample.physicalMb == physicalMb)
        let occupied = try #require(sample.occupiedMb)
        #expect(occupied > 0 && occupied <= physicalMb)
        #expect(try #require(sample.cpuTicks).total > 0)
        #expect(sample.freeDiskMb != nil)
        #expect(sample.swapTrafficBytes != nil)
        let level = try #require(sample.pressureLevel)
        #expect([1, 2, 4].contains(level))

        let footprints = BudgetProbes.readFootprints(roots: [selfPid, 0, -3])
        #expect(footprints.identities.keys.sorted() == [selfPid])
        #expect(try #require(footprints.megabytes[selfPid]) > 0)
        #expect(footprints.megabytes[0] == nil)
    }

    @Test func virtualMemoryCountersBecomeOccupiedMemoryAndSwapTraffic() {
        let memory = BudgetVirtualMemory(
            compressorPages: 300, internalPages: 500, pageBytes: 16_384, purgeablePages: 100,
            swapins: 7, swapouts: 9, wiredPages: 200)
        #expect(memory.occupiedMb == (200 + 500 - 100 + 300) * 16_384 / 1_048_576)
        #expect(memory.swapTrafficBytes == 16 * 16_384)

        let mostlyPurgeable = BudgetVirtualMemory(
            compressorPages: 1, internalPages: 1, pageBytes: 16_384, purgeablePages: 10_000,
            swapins: 0, swapouts: 0, wiredPages: 1)
        #expect(mostlyPurgeable.occupiedMb == 0)
    }

    @Test func aDistinctHolderIsPersistedWhileStatusAndAncestorJoinsUseTheOwner() async throws {
        let dir = try TemporaryTree.directory(named: "budget-holder")
        let holders = Holders()
        defer { holders.killRemaining() }
        let owner = try holders.spawn()
        let holder = try holders.spawn()
        let probes = MutableProbes()
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())
        defer { Task { await coordinator.stop() } }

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

        let unrelated = try await admit(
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
        let coordinator = directCoordinator(in: dir, probes: MutableProbes().makeProbes())
        defer { Task { await coordinator.stop() } }

        let releasedConnection = UUID()
        let closedConnection = UUID()
        let releasedParams = acquireParams(checkout: dir, holderPid: holder.pid, label: "released", pid: holder.pid)
        let released = try await admit(coordinator, releasedParams, connectionId: releasedConnection)
        let closedParams = acquireParams(checkout: dir, holderPid: holder.pid, label: "closed", pid: holder.pid)
        let closed = try await admit(coordinator, closedParams, connectionId: closedConnection)
        func row(_ params: BudgetAcquireParams, _ result: BudgetAcquireResult) -> PersistedBudgetLease {
            PersistedBudgetLease(
                holder: holder.identity, lane: .default, lease: details(params, result, pid: holder.pid),
                root: holder.identity)
        }
        #expect(
            try onDisk(dir)
                == BudgetLeasesFile(leases: [row(releasedParams, released), row(closedParams, closed)]))

        try await coordinator.release(leaseId: released.leaseId, connectionId: releasedConnection)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [row(closedParams, closed)]))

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
        let probes = MutableProbes { $0.occupiedMb = 24_000 }
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let holderConnection = UUID()
        let holderParams = acquireParams(checkout: dir, holderPid: holder.pid, label: "holder", pid: holder.pid)
        let held = try await admit(coordinator, holderParams, connectionId: holderConnection)
        let sealed = BudgetLeasesFile(leases: [
            PersistedBudgetLease(
                holder: holder.identity, lane: .default, lease: details(holderParams, held, pid: holder.pid),
                root: holder.identity)
        ])

        let waiterTask = Task {
            try await coordinator.acquire(
                params: acquireParams(checkout: dir, holderPid: holder.pid, label: "waiter", pid: holder.pid),
                connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
        }
        let queued = try await eventually(within: .seconds(3)) {
            await queuedLabels(coordinator) == ["waiter"]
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
        let env = try await startBudgetServer(probes: MutableProbes().makeProbes())
        defer { Task { await env.cleanup() } }

        let client = DaemonClient(socketPath: env.socketPath)
        let lease = try await client.request(
            .budgetAcquire,
            params: BudgetAcquireParams(
                checkout: "/tmp/p", holderPid: Int(holder.pid), kind: "test", label: "socket-seal",
                pid: Int(holder.pid)),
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
        let coordinator = directCoordinator(in: dir, probes: MutableProbes().makeProbes())

        let connection = UUID()
        let params = acquireParams(checkout: dir, holderPid: holder.pid, label: "sealed", pid: holder.pid)
        let held = try await admit(coordinator, params, connectionId: connection)
        let sealed = BudgetLeasesFile(leases: [
            PersistedBudgetLease(
                holder: holder.identity, lane: .default, lease: details(params, held, pid: holder.pid),
                root: holder.identity)
        ])

        await coordinator.stop()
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

        try await holders.end(holder.pid)
    }

    @Test func aRetriedAcquireFromARestoredHolderAdoptsItsLease() async throws {
        let dir = try TemporaryTree.directory(named: "budget-adopt")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let row = PersistedBudgetLease(
            holder: holder.identity, lane: .fast,
            lease: PersistedLeaseDetails(
                checkout: "/tmp/p", kind: "test", label: "retried", leaseId: "restored-1",
                pid: Int(holder.pid), startedAt: Self.fixedNow),
            root: holder.identity)
        try seed([row], in: dir)
        let coordinator = directCoordinator(in: dir, probes: MutableProbes().makeProbes())
        defer { Task { await coordinator.stop() } }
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
            PersistedBudgetLease(
                holder: holder,
                lease: PersistedLeaseDetails(
                    checkout: "/tmp/p", kind: "test", label: leaseId, leaseId: leaseId, pid: Int(live.pid),
                    startedAt: Self.fixedNow))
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

        let coordinator = directCoordinator(in: dir, probes: MutableProbes().makeProbes())
        defer { Task { await coordinator.stop() } }
        await coordinator.restore()
        #expect(await leaseLabels(coordinator) == ["live"])
        let upgraded = PersistedBudgetLease(holder: id, lane: .default, lease: kept.lease, root: id)
        #expect(try onDisk(dir) == BudgetLeasesFile(leases: [upgraded]))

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
        try seed(
            [
                PersistedBudgetLease(
                    holder: holder.identity,
                    lease: PersistedLeaseDetails(
                        checkout: "/tmp/p", kind: "test", label: "x", leaseId: "x", pid: Int(holder.pid),
                        startedAt: Self.fixedNow))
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
        func lease(_ id: String, pid: pid_t) -> PersistedLeaseDetails {
            PersistedLeaseDetails(
                checkout: "/tmp/p", kind: "test", label: id, leaseId: id, pid: Int(pid), startedAt: Self.fixedNow)
        }
        let keptRow = PersistedBudgetLease(
            holder: live.identity, lane: .default, lease: lease("live", pid: live.pid), root: live.identity)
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
                PersistedBudgetLease(
                    holder: ProcessIdentity(pid: dead.pid, startMicroseconds: 0, startSeconds: 1, uniqueID: nil),
                    lease: lease("dead", pid: dead.pid)),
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
        let probes = MutableProbes { $0.occupiedMb = 20_000 }

        let first = directCoordinator(in: dir, probes: probes.makeProbes())
        let bigParams = acquireParams(checkout: dir, holderPid: bigHolder.pid, label: "big", pid: bigHolder.pid)
        _ = try await admit(first, bigParams)
        let keptParams = acquireParams(
            checkout: dir, holderPid: keptHolder.pid, label: "kept", lane: .fast, pid: keptOwner.pid)
        let kept = try await admit(first, keptParams)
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

        let third = directCoordinator(in: dir, probes: probes.makeProbes(cadence: Self.liveCadence))
        await third.restore()
        #expect(await leaseLabels(third) == ["kept"])

        probes.state.withLock { $0.pressureLevel = 4 }
        #expect(try await eventually(within: .seconds(3)) { await third.status().critical })
        let waiterParams = acquireParams(checkout: dir, label: "after-exit", pid: getpid())
        let waiterTask = Task {
            try await third.acquire(
                params: waiterParams, connectionId: UUID(), isClosed: { false }, sendEvent: { _ in })
        }
        let waiterQueued = try await eventually(within: .seconds(3)) {
            await queuedLabels(third) == ["after-exit"]
        }
        #expect(waiterQueued)

        probes.state.withLock { $0.pressureLevel = 1 }
        try await holders.end(keptHolder.pid)
        guard case .admitted(let admitted) = try await waiterTask.value else {
            Issue.record("expected the waiter to be admitted once the restored holder exited")
            await third.stop()
            return
        }
        #expect(await leaseLabels(third) == ["after-exit"])
        let adoptedHolder = try #require(try onDisk(dir)?.leases.first)
        #expect(adoptedHolder.lease.leaseId == admitted.leaseId)
        #expect(adoptedHolder.holder == ProcessTree.identity(of: getpid()) ? false : true)
        await third.stop()
    }

    @Test func releaseOfARestoredLeaseFromAnotherConnectionKeepsIt() async throws {
        let dir = try TemporaryTree.directory(named: "budget-restored-release")
        let holders = Holders()
        defer { holders.killRemaining() }
        let holder = try holders.spawn()
        let row = PersistedBudgetLease(
            holder: holder.identity, lane: .default,
            lease: PersistedLeaseDetails(
                checkout: "/tmp/p", kind: "test", label: "restored", leaseId: "restored",
                pid: Int(holder.pid), startedAt: Self.fixedNow),
            root: holder.identity)
        try seed([row], in: dir)
        let coordinator = directCoordinator(in: dir, probes: MutableProbes().makeProbes())
        defer { Task { await coordinator.stop() } }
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
        let probes = MutableProbes()
        let coordinator = directCoordinator(in: dir, probes: probes.makeProbes())

        let legacyParams = acquireParams(checkout: dir, label: "legacy", lane: .fast, pid: owner.pid)
        let legacy = try await admit(coordinator, legacyParams)
        let daemonParams = acquireParams(
            checkout: dir, holderPid: getpid(), label: "daemon", lane: .fast, pid: owner.pid)
        let daemon = try await admit(coordinator, daemonParams)
        let launchdParams = acquireParams(checkout: dir, label: "launchd", lane: .fast, pid: 1)
        let launchd = try await admit(coordinator, launchdParams)
        let legacyRow = PersistedBudgetLease(
            holder: owner.identity, lane: .fast, lease: details(legacyParams, legacy, pid: owner.pid),
            root: owner.identity)
        #expect(
            try onDisk(dir)
                == BudgetLeasesFile(leases: [
                    legacyRow,
                    PersistedBudgetLease(
                        holder: nil, lane: .fast, lease: details(daemonParams, daemon, pid: owner.pid),
                        root: owner.identity),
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

        try await holders.end(owner.pid)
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
        defer { Task { await coordinator.stop() } }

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

        probes.advance(to: start.addingTimeInterval(12.5))
        await coordinator.connectionClosed(thirdConnection)
        #expect(try await thirdTask.value == .disconnected)

        probes.state.withLock {
            $0.now = start.addingTimeInterval(20.25)
            $0.pressureLevel = 1
        }
        try await coordinator.release(leaseId: first.leaseId, connectionId: firstConnection)
        guard case .admitted(let second) = try await secondTask.value else {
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
                        roomMb: 19_492,
                        swapping: false,
                        time: start,
                        waitSeconds: 0),
                    BudgetLogRecord(
                        checkout: canonicalDir,
                        event: .abandoned,
                        freeDiskMb: 64_000,
                        governedMb: 4_096,
                        headroomMb: 15_396,
                        kind: "test",
                        label: "abandoned-run",
                        lane: .default,
                        occupiedMb: 10_000,
                        pid: 103,
                        pressureLevel: 4,
                        queueDepth: 1,
                        reason: .disconnect,
                        roomMb: 15_396,
                        swapping: false,
                        time: start.addingTimeInterval(12.5),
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
                        peakMb: 0,
                        pid: 101,
                        queueDepth: 1,
                        time: start.addingTimeInterval(20.25),
                        warmupEnd: .ended,
                        warmupSeconds: 20.25),
                    BudgetLogRecord(
                        checkout: canonicalDir,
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
                        roomMb: 19_492,
                        swapping: false,
                        time: start.addingTimeInterval(20.25),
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

        _ = try await admit(coordinator, acquireParams(checkout: dir, label: "holder", pid: 201))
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
        #expect(try await waiterTask.value == .disconnected)

        let next = directCoordinator(
            in: dir, probes: probes.makeProbes(processIdentity: { _ in nil }), log: makeLog(in: logDir))
        await next.restore()
        await next.stop()

        let records = try readBudgetLog(in: logDir)
        try #require(records.count == 3)
        #expect(records.map(\.event) == [.admitted, .abandoned, .reclaimed])
        #expect(records[1].reason == .daemonStop)
        #expect(records[1].waitSeconds == 8)
        #expect(records[1].lane == .default)
        #expect(records[2].reason == .restorePrune)
        #expect(records[2].holdSeconds == nil)
        #expect(records[2].lane == .default)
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
        probes.advance(to: start.addingTimeInterval(42))
        try await holders.end(holder.pid)
        let reclaimed = try await eventually(within: .seconds(5)) {
            await third.status().leases.isEmpty
        }
        #expect(reclaimed)
        await third.stop()

        let records = try readBudgetLog(in: logDir)
        #expect(records.map(\.event) == [.admitted, .joinedAncestor, .adopted, .reclaimed])
        #expect(records[1].joinedAncestorPid == Int(holder.pid))
        #expect(records[1].lane == .fast)
        #expect(records[1].leaseId == parent.leaseId)
        #expect(records[2].leaseId == parent.leaseId)
        #expect(records[3].reason == .holderExit)
        #expect(records[3].holdSeconds == 42)
        #expect(records[3].warmupEnd == nil)
        #expect(records[3].peakMb != nil)
    }
}
