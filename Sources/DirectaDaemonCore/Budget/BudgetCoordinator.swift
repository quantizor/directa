import DirectaKit
import Dispatch
import Foundation

/** What `budget-leases.json` keeps of a lease besides its holder, lane, and
    root. A row an older daemon wrote carries more keys here (a size, a worker
    count) than this reads; they are ignored. */
public struct PersistedLeaseDetails: Codable, Equatable, Sendable {
    public var checkout: String
    public var kind: String
    public var label: String
    public var leaseId: String
    public var pid: Int
    public var startedAt: Date

    public init(checkout: String, kind: String, label: String, leaseId: String, pid: Int, startedAt: Date) {
        self.checkout = checkout
        self.kind = kind
        self.label = label
        self.leaseId = leaseId
        self.pid = pid
        self.startedAt = startedAt
    }
}

/** One row of `budget-leases.json`: the lease as `budget status` reports it,
    plus the identity of the process whose life bounds it once no socket does.
    `holder` is nil when that identity could not be recorded at admission, and
    the next daemon drops such a row rather than guess. `root` is the process
    whose tree the lease is charged for, nil when it could not be recorded
    (the next daemon roots such a lease at its holder). `lane` is nil in a row
    an older daemon wrote, which reads as the default lane. */
public struct PersistedBudgetLease: Codable, Equatable, Sendable {
    public var holder: ProcessIdentity?
    public var lane: BudgetLane?
    public var lease: PersistedLeaseDetails
    public var peakMb: Int?
    public var root: ProcessIdentity?

    public init(
        holder: ProcessIdentity?, lane: BudgetLane? = nil, lease: PersistedLeaseDetails,
        peakMb: Int? = nil, root: ProcessIdentity? = nil
    ) {
        self.holder = holder
        self.lane = lane
        self.lease = lease
        self.peakMb = peakMb
        self.root = root
    }
}

/** The persisted lease table the next daemon restores after a restart,
    reinstall, or handoff. */
public struct BudgetLeasesFile: Codable, Equatable, Sendable {
    public var leases: [PersistedBudgetLease]

    public init(leases: [PersistedBudgetLease] = []) {
        self.leases = leases
    }
}

/** Outcome of `BudgetCoordinator.acquire`. `.disconnected` signals that the
    client socket closed while waiting so `ControlServer` skips sending a frame
    onto a cancelled connection rather than synthesizing an `internal-error`. */
public enum BudgetAcquireOutcome: Sendable, Equatable {
    case admitted(BudgetAcquireResult)
    case disconnected
}

/** Daemon-side machine budget governor. Owns all live leases, the wait queue,
    the persisted `sharePercent` (`budget.json`), the persisted lease table
    (`budget-leases.json`), and the measurements both rest on: one machine
    sample plus one footprint pass per tick, taken every second while a lease
    warms or a waiter is queued, every five seconds while only warmed leases
    live, and not at all while neither exists. Admission order and gates are
    `BudgetPolicy.schedule`; this actor feeds it measured readings. */
public actor BudgetCoordinator {
    private struct LiveLease {
        var connections: Set<UUID> = []
        let lane: BudgetLane
        var peakMb: Int?
        var readingMb: Int?
        var readings: [BudgetFootprintReading] = []
        let record: PersistedBudgetLease
        var warming: Bool
        var warmupEnd: BudgetWarmupEnd?
        var warmupSeconds: Double?
        let warmupStartedAt: Date

        var chargesPlaceholderOnly: Bool { record.root == nil }

        var persisted: PersistedBudgetLease {
            var row = record
            row.peakMb = peakMb
            return row
        }

        var meter: BudgetLeaseMeter {
            BudgetLeaseMeter(
                lane: lane, peakMb: peakMb, readingMb: readingMb, warming: warming || chargesPlaceholderOnly)
        }

        var info: BudgetLeaseInfo {
            BudgetLeaseInfo(
                chargeMb: meter.chargeMb,
                checkout: record.lease.checkout,
                kind: record.lease.kind,
                label: record.lease.label,
                lane: lane,
                leaseId: record.lease.leaseId,
                peakMb: peakMb,
                pid: record.lease.pid,
                startedAt: record.lease.startedAt,
                warming: warming)
        }
    }

    private struct QueuedWaiter {
        let checkout: String
        let connectionId: UUID
        let continuation: CheckedContinuation<BudgetAcquireOutcome, Never>
        let holderPid: Int
        let isClosed: @Sendable () -> Bool
        let kind: String
        let label: String
        let lane: BudgetLane
        var lastNotifiedAt: Date
        let queuedAt: Date
        let rootPid: Int
        let rootPids: [Int]
        let sendEvent: @Sendable (Data) -> Void
        let sequence: UInt64
        let waiterId: String
        var why: BudgetWaitReason?

        var scheduled: BudgetScheduledWaiter {
            BudgetScheduledWaiter(lane: lane, queuedAt: queuedAt, waiterId: waiterId)
        }

        func info(stopped: Bool? = nil) -> BudgetWaiterInfo {
            BudgetWaiterInfo(
                checkout: checkout,
                kind: kind,
                label: label,
                lane: lane,
                pid: rootPid,
                queuedAt: queuedAt,
                stopped: stopped,
                waiterId: waiterId)
        }
    }

    private struct Observation {
        let cpuLatch: BudgetCpuLatch
        let criticalLatch: BudgetCriticalLatch
        let devServerMb: Int
        let sample: BudgetMachineSample
        let signals: BudgetSignals
        let swapLatch: BudgetSwapLatch
    }

    private let configFile: URL
    private let leasesFile: URL
    private let log: TelemetryLog?
    private let probes: BudgetProbes
    private let watchQueue = DispatchQueue(label: "dev.quantizor.directa.budget.holder")

    private var daemonAncestors: Set<Int>?
    private var devServerGeneration: UInt64 = 0
    private var devServerReadings: [pid_t: Int] = [:]
    private var holderWatches: [String: any DispatchSourceProcess] = [:]
    private var inFlight: (generation: UInt64, id: UInt64, task: Task<Observation, Never>)?
    private var lastSampleAt: ContinuousClock.Instant?
    private var leases: [LiveLease] = []
    private var nextPassId: UInt64 = 0
    private var nextSequence: UInt64 = 0
    private var observation: Observation?
    private var queue: [QueuedWaiter] = []
    private var rateBase: BudgetMachineSample?
    private var sharePercent: Int
    private var stopped = false
    private var timerGeneration: UInt64 = 0
    private var timerInterval: Duration?
    private var timerTask: Task<Void, Never>?

    public init(
        configFile: URL,
        leasesFile: URL,
        log: TelemetryLog? = nil,
        probes: BudgetProbes
    ) {
        self.configFile = configFile
        self.leasesFile = leasesFile
        self.log = log
        self.probes = probes
        let saved = AtomicFile.loadDefensively(BudgetConfigFile.self, from: configFile)
        self.sharePercent = BudgetPolicy.clampedSharePercent(saved?.sharePercent)
    }

    /** Seals the coordinator: stops the sampling timer and the holder
        watches, and releases any pending waiters as disconnected (their
        clients requeue on the next daemon). Every mutation after this is a
        no-op, so the connection teardown that follows a drain or handoff never
        rewrites `budget-leases.json`, which keeps the table the next daemon
        restores. Called on daemon drain/shutdown/handoff and test teardown. */
    public func stop() {
        stopped = true
        cancelTimer()
        let pending = queue
        queue.removeAll()
        let now = probes.now()
        for waiter in pending {
            logAbandoned(waiter, reason: .daemonStop, at: now)
            waiter.continuation.resume(returning: .disconnected)
        }
        cancelAllHolderWatches()
        log?.close()
    }

    public func restore() {
        guard !stopped else { return }
        let loaded: BudgetLeasesFile?
        do {
            loaded = try AtomicFile.load(BudgetLeasesFile.self, from: leasesFile)
        } catch {
            DirectaLog.daemon.error(
                "budget: \(leasesFile.path) exists but could not be read (\(error)); starting with an empty lease table and leaving the file as it is"
            )
            return
        }
        guard let loaded else { return }

        var dropped: [PersistedBudgetLease] = []
        for row in loaded.leases {
            let leaseId = row.lease.leaseId
            if leases.contains(where: { $0.record.lease.leaseId == leaseId }) {
                continue
            }
            guard let holder = row.holder, isRecordableHolder(Int(holder.pid)),
                probes.processIdentity(holder.pid) == holder
            else {
                dropped.append(row)
                continue
            }
            let lane = row.lane ?? .default
            let isUnmeasuredLease = row.lane != nil && row.root == nil
            let root = isUnmeasuredLease ? nil : row.root ?? holder
            let record = PersistedBudgetLease(holder: holder, lane: lane, lease: row.lease, root: root)
            let isMeasured = root != nil
            leases.append(
                LiveLease(
                    lane: lane, peakMb: isMeasured ? row.peakMb : nil, record: record, warming: isMeasured,
                    warmupStartedAt: probes.now()))
            armHolderWatch(leaseId: leaseId, pid: holder.pid)

            let holderOutlivedTheWatchArming = probes.processIdentity(holder.pid) == holder
            if holderOutlivedTheWatchArming {
                continue
            }
            holderWatches.removeValue(forKey: leaseId)?.cancel()
            leases.removeAll { $0.record.lease.leaseId == leaseId }
            dropped.append(row)
        }

        if !dropped.isEmpty {
            persistLeases()
            let now = probes.now()
            for row in dropped {
                logLeaseEnded(
                    row, event: .reclaimed, peakMb: nil, reason: .restorePrune, warmupEnd: nil,
                    warmupSeconds: nil, at: now)
            }
        }
        ensureTimer()
    }

    /** Starts a new sample now: the dev servers the daemon supervises changed,
        so the footprint behind the last sample is stale. With a lease live or a
        waiter queued the next sample is immediate; otherwise the next status
        or acquire takes it. */
    public func devServersChanged() {
        guard !stopped else { return }
        devServerGeneration &+= 1
        lastSampleAt = nil
        if timerTask != nil {
            cancelTimer()
            ensureTimer()
        }
    }

    public func acquire(
        params: BudgetAcquireParams,
        connectionId: UUID,
        isClosed: @escaping @Sendable () -> Bool,
        sendEvent: @escaping @Sendable (Data) -> Void
    ) async throws -> BudgetAcquireOutcome {
        if let error = params.refusal() {
            throw error
        }
        guard !stopped, !isClosed() else { return .disconnected }

        nextSequence += 1
        let arrivalSequence = nextSequence
        let canonicalCheckout = canonicalProjectPath(params.checkout)
        let waiterId = UUID().uuidString.lowercased()
        let holderPid = params.holderPid ?? params.pid

        if let adopted = adoptRestoredLease(holderPid: holderPid, connectionId: connectionId) {
            return adopted
        }

        let root = await leaseRoot(requested: params.pid, holder: holderPid)
        guard !stopped, !isClosed() else { return .disconnected }

        let joinable = await joinableLease(rootPids: root.rootPids)
        guard !stopped, !isClosed() else { return .disconnected }
        if let joinable,
            let joinedIndex = leases.firstIndex(where: { $0.record.lease.leaseId == joinable.record.lease.leaseId })
        {
            leases[joinedIndex].connections.insert(connectionId)
            log?.append(
                BudgetLogRecord(
                    checkout: canonicalCheckout,
                    event: .joinedAncestor,
                    joinedAncestorPid: joinable.record.lease.pid,
                    kind: params.kind,
                    label: params.label,
                    lane: joinable.lane,
                    leaseId: joinable.record.lease.leaseId,
                    pid: params.pid,
                    queueDepth: queue.count,
                    time: probes.now()))
            return .admitted(
                BudgetAcquireResult(
                    joinedAncestorPid: joinable.record.lease.pid,
                    lane: joinable.lane,
                    leaseId: joinable.record.lease.leaseId))
        }

        _ = await observationForScheduling()
        guard !stopped, !isClosed() else { return .disconnected }

        let now = probes.now()
        return await withCheckedContinuation { continuation in
            guard !stopped, !isClosed() else {
                continuation.resume(returning: .disconnected)
                return
            }
            let waiter = QueuedWaiter(
                checkout: canonicalCheckout,
                connectionId: connectionId,
                continuation: continuation,
                holderPid: holderPid,
                isClosed: isClosed,
                kind: params.kind,
                label: params.label,
                lane: params.lane,
                lastNotifiedAt: now,
                queuedAt: now,
                rootPid: root.pid,
                rootPids: root.rootPids,
                sendEvent: sendEvent,
                sequence: arrivalSequence,
                waiterId: waiterId)

            insertWaiterInOrder(waiter)
            scheduleSynchronously()

            if queue.contains(where: { $0.waiterId == waiterId }) {
                Task { [weak self] in
                    await self?.notifyWaiter(waiterId: waiterId)
                }
            }
        }
    }

    public func release(leaseId: String, connectionId: UUID) throws {
        guard !stopped, let index = leases.firstIndex(where: { $0.record.lease.leaseId == leaseId }) else {
            return
        }
        guard !leases[index].connections.isEmpty else { return }
        guard leases[index].connections.contains(connectionId) else {
            throw WireError(
                code: .usage,
                message: "cannot release budget lease \(leaseId): owned by another connection")
        }
        leases[index].connections.remove(connectionId)
        guard hasNoHolder(leases[index]) else { return }

        let removed = leases.remove(at: index)
        persistLeases()
        logLeaseEnded(removed, event: .released, reason: nil, at: probes.now())
        rescheduleAfterReclaim()
    }

    public func connectionClosed(_ connectionId: UUID) {
        let now = probes.now()
        let removedWaiters = queue.filter { $0.connectionId == connectionId }
        queue.removeAll { $0.connectionId == connectionId }
        for waiter in removedWaiters {
            logAbandoned(waiter, reason: .disconnect, at: now)
            waiter.continuation.resume(returning: .disconnected)
        }
        guard !stopped else { return }

        var keptLeases: [LiveLease] = []
        var removedLeases: [LiveLease] = []
        for var lease in leases {
            guard lease.connections.remove(connectionId) != nil, hasNoHolder(lease) else {
                keptLeases.append(lease)
                continue
            }
            removedLeases.append(lease)
        }
        leases = keptLeases
        if !removedLeases.isEmpty {
            persistLeases()
            for lease in removedLeases {
                logLeaseEnded(lease, event: .reclaimed, reason: .disconnect, at: now)
            }
        }
        guard !removedWaiters.isEmpty || !removedLeases.isEmpty else { return }

        rescheduleAfterReclaim()
    }

    public func status() async -> BudgetStatusResult {
        let current = await freshObservation()
        return await status(using: current)
    }

    /** Persists a new `sharePercent` (or resets to the default when nil),
        immediately re-runs the scheduler, and returns the updated status. */
    public func configure(sharePercent requested: Int?) async throws -> BudgetStatusResult {
        let params = BudgetConfigureParams(sharePercent: requested)
        if let error = params.refusal() {
            throw error
        }
        guard !stopped else {
            throw WireError(
                code: .daemonStarting,
                hint: requested.map { "run: directa budget set --percent \($0)" } ?? "run: directa budget set --reset",
                message: "the daemon is shutting down, so the machine budget was not changed")
        }
        let nextPercent = BudgetPolicy.clampedSharePercent(requested)
        let fileData = try JSONCoding.fileEncoder().encode(BudgetConfigFile(sharePercent: nextPercent))
        try AtomicFile.write(fileData, to: configFile)
        sharePercent = nextPercent

        let current = await freshObservation()
        scheduleSynchronously()
        return await status(using: current)
    }

    private func adoptRestoredLease(holderPid: Int, connectionId: UUID) -> BudgetAcquireOutcome? {
        guard leases.contains(where: { $0.connections.isEmpty }),
            let identity = recordableHolderIdentity(holderPid),
            let index = leases.firstIndex(where: {
                $0.connections.isEmpty && $0.record.holder == identity
            })
        else { return nil }
        leases[index].connections.insert(connectionId)
        let adopted = leases[index]
        holderWatches.removeValue(forKey: adopted.record.lease.leaseId)?.cancel()
        persistLeases()
        log?.append(
            BudgetLogRecord(
                checkout: adopted.record.lease.checkout,
                event: .adopted,
                kind: adopted.record.lease.kind,
                label: adopted.record.lease.label,
                lane: adopted.lane,
                leaseId: adopted.record.lease.leaseId,
                pid: adopted.record.lease.pid,
                queueDepth: queue.count,
                time: probes.now()))
        return .admitted(BudgetAcquireResult(lane: adopted.lane, leaseId: adopted.record.lease.leaseId))
    }

    private func daemonAncestorSet() async -> Set<Int> {
        if let daemonAncestors { return daemonAncestors }
        let found = Set(await probes.ancestorPids(probes.daemonPid).map(Int.init))
        daemonAncestors = found
        return found
    }

    private func isBarredRoot(_ pid: Int, devServerRoots: Set<Int>, daemonAncestors: Set<Int>) async -> Bool {
        if pid < 2 || pid == Int(probes.daemonPid) || daemonAncestors.contains(pid) || devServerRoots.contains(pid) {
            return true
        }
        guard !devServerRoots.isEmpty, let narrowed = ProcessTree.narrowed(pid) else { return false }

        let ancestors = await probes.ancestorPids(narrowed)
        return ancestors.contains { devServerRoots.contains(Int($0)) }
    }

    private func leaseRoot(requested: Int, holder: Int) async -> (pid: Int, rootPids: [Int]) {
        let daemonAncestors = await daemonAncestorSet()
        let devServerRoots = Set(await probes.devServerRootPids().map(Int.init))
        let requestedBarred = await isBarredRoot(
            requested, devServerRoots: devServerRoots, daemonAncestors: daemonAncestors)
        var holderBarred = requestedBarred
        if holder != requested {
            holderBarred = await isBarredRoot(
                holder, devServerRoots: devServerRoots, daemonAncestors: daemonAncestors)
        }
        if requestedBarred {
            return holderBarred ? (requested, []) : (holder, [holder])
        }
        return (requested, holderBarred || holder == requested ? [requested] : [requested, holder])
    }

    private func firstIdentity(of pids: [Int]) -> ProcessIdentity? {
        for pid in pids {
            if let narrowed = ProcessTree.narrowed(pid), let identity = probes.processIdentity(narrowed) {
                return identity
            }
        }
        return nil
    }

    private func joinableLease(rootPids: [Int]) async -> LiveLease? {
        guard !leases.isEmpty, let rootPid = rootPids.first, let narrowed = ProcessTree.narrowed(rootPid) else {
            return nil
        }
        let ancestorPids = Set(await probes.ancestorPids(narrowed).map(Int.init))
        let ownIdentity = probes.processIdentity(narrowed)
        return leases.first { lease in
            guard let leaseRoot = lease.record.root else { return false }
            if leaseRoot == ownIdentity { return true }
            return ancestorPids.contains(Int(leaseRoot.pid)) && probes.processIdentity(leaseRoot.pid) == leaseRoot
        }
    }

    private func isRecordableHolder(_ pid: Int) -> Bool {
        pid > 1 && pid != Int(probes.daemonPid)
    }

    private func recordableHolderIdentity(_ pid: Int) -> ProcessIdentity? {
        guard isRecordableHolder(pid), let narrowPid = ProcessTree.narrowed(pid) else { return nil }
        return probes.processIdentity(narrowPid)
    }

    private func armHolderWatch(leaseId: String, pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: watchQueue)
        source.setEventHandler { [weak self] in
            Task { [weak self] in
                await self?.holderExited(leaseId: leaseId)
            }
        }
        holderWatches[leaseId] = source
        source.resume()
    }

    private func hasNoHolder(_ lease: LiveLease) -> Bool {
        lease.connections.isEmpty && holderWatches[lease.record.lease.leaseId] == nil
    }

    private func holderExited(leaseId: String) {
        holderWatches.removeValue(forKey: leaseId)?.cancel()
        guard !stopped,
            let index = leases.firstIndex(where: { $0.record.lease.leaseId == leaseId && $0.connections.isEmpty })
        else { return }
        let removed = leases.remove(at: index)
        persistLeases()
        logLeaseEnded(removed, event: .reclaimed, reason: .holderExit, at: probes.now())
        rescheduleAfterReclaim()
    }

    private func rescheduleAfterReclaim() {
        guard !queue.isEmpty else {
            ensureTimer()
            return
        }
        scheduleSynchronously()
        if !queue.isEmpty {
            Task { [weak self] in
                _ = await self?.freshObservation()
            }
        }
    }

    private func cancelAllHolderWatches() {
        for source in holderWatches.values {
            source.cancel()
        }
        holderWatches.removeAll()
    }

    /** A failed write is logged rather than thrown: the in-memory table stays
        authoritative for this daemon, and only a restart would read the stale
        file. */
    private func persistLeases() {
        guard !stopped else { return }
        do {
            let data = try JSONCoding.encoder().encode(BudgetLeasesFile(leases: leases.map(\.persisted)))
            try AtomicFile.write(data, to: leasesFile)
        } catch {
            DirectaLog.daemon.error("budget: failed to persist leases to \(leasesFile.path): \(error)")
        }
    }

    private func status(using observation: Observation) async -> BudgetStatusResult {
        let checked = await checkNextStopped()
        let nextId = nextWaiter()?.waiterId
        let nextStopped = nextId.map { $0 == checked.waiterId ? checked.stopped : false }
        return buildStatus(observation: observation, nextStopped: nextStopped, nextWaiterId: nextId)
    }

    private func nextWaiter() -> QueuedWaiter? {
        let ifEveryGateWereOpen = BudgetPolicy.schedule(
            liveLeaseCount: 1,
            now: probes.now(),
            queue: queue.map(\.scheduled),
            signals: BudgetSchedulerSignals(roomMb: Int.max / 2))
        guard let nextId = ifEveryGateWereOpen.admissions.first?.waiterId else { return nil }

        return queue.first { $0.waiterId == nextId }
    }

    private func insertWaiterInOrder(_ waiter: QueuedWaiter) {
        if let index = queue.firstIndex(where: { $0.sequence > waiter.sequence }) {
            queue.insert(waiter, at: index)
        } else {
            queue.append(waiter)
        }
    }

    private func scheduleSynchronously() {
        guard !stopped else { return }
        pruneClosedWaiters()
        guard !queue.isEmpty, let observation else {
            ensureTimer()
            return
        }

        let now = probes.now()
        var granted:
            [(
                continuation: CheckedContinuation<BudgetAcquireOutcome, Never>,
                result: BudgetAcquireResult
            )] = []
        var stagedLogs: [BudgetLogRecord] = []
        var skippedClosed = false

        while true {
            let room = currentRoom(observation)
            let result = BudgetPolicy.schedule(
                liveLeaseCount: leases.count,
                now: now,
                queue: queue.map(\.scheduled),
                signals: BudgetSchedulerSignals(
                    cpuLatch: observation.cpuLatch, criticalLatch: observation.criticalLatch, room: room,
                    sample: observation.sample, signals: observation.signals, swapLatch: observation.swapLatch))
            for index in queue.indices {
                if let reason = result.waiting[queue[index].waiterId] {
                    queue[index].why = reason
                }
            }

            skippedClosed = false
            for admission in result.admissions {
                guard let index = queue.firstIndex(where: { $0.waiterId == admission.waiterId }) else {
                    continue
                }
                let waiter = queue.remove(at: index)
                if waiter.isClosed() {
                    stagedLogs.append(abandonedRecord(waiter, reason: .disconnect, at: now))
                    waiter.continuation.resume(returning: .disconnected)
                    skippedClosed = true
                    continue
                }
                let leaseId = UUID().uuidString.lowercased()
                let rootIdentity = firstIdentity(of: waiter.rootPids)
                let leasePid = rootIdentity.map { Int($0.pid) } ?? waiter.rootPid
                leases.append(
                    LiveLease(
                        connections: [waiter.connectionId],
                        lane: waiter.lane,
                        record: PersistedBudgetLease(
                            holder: recordableHolderIdentity(waiter.holderPid),
                            lane: waiter.lane,
                            lease: PersistedLeaseDetails(
                                checkout: waiter.checkout,
                                kind: waiter.kind,
                                label: waiter.label,
                                leaseId: leaseId,
                                pid: leasePid,
                                startedAt: now),
                            root: rootIdentity),
                        warming: true,
                        warmupStartedAt: now))
                var record = BudgetLogRecord(
                    checkout: waiter.checkout,
                    event: .admitted,
                    kind: waiter.kind,
                    label: waiter.label,
                    lane: waiter.lane,
                    leaseId: leaseId,
                    pid: leasePid,
                    queueDepth: queue.count,
                    time: now,
                    waitReason: waiter.why,
                    waitSeconds: BudgetLogRecord.roundedSeconds(now.timeIntervalSince(waiter.queuedAt)))
                applyReadings(to: &record, observation: observation, room: room)
                stagedLogs.append(record)
                granted.append(
                    (waiter.continuation, BudgetAcquireResult(lane: waiter.lane, leaseId: leaseId)))
            }

            if !skippedClosed || queue.isEmpty {
                break
            }
        }

        if !granted.isEmpty {
            persistLeases()
        }
        let finalQueueDepth = queue.count
        for var record in stagedLogs {
            record.queueDepth = finalQueueDepth
            log?.append(record)
        }
        ensureTimer()
        for grant in granted {
            grant.continuation.resume(returning: .admitted(grant.result))
        }
    }

    private func pruneClosedWaiters() {
        var index = 0
        let now = probes.now()
        while index < queue.count {
            if queue[index].isClosed() {
                let dead = queue.remove(at: index)
                logAbandoned(dead, reason: .disconnect, at: now)
                dead.continuation.resume(returning: .disconnected)
            } else {
                index += 1
            }
        }
    }

    private func refreshAndSchedule() async {
        guard !stopped else { return }
        let taken = await sample()
        if !queue.isEmpty { _ = await secondSampleIfRatesAreMissing(after: taken) }
        guard !stopped else { return }
        scheduleSynchronously()
        await sendDueWaitLines()
    }

    private func sendDueWaitLines() async {
        let now = probes.now()
        var dueIds: [String] = []
        for index in queue.indices where now.timeIntervalSince(queue[index].lastNotifiedAt) >= probes.waitLineInterval {
            queue[index].lastNotifiedAt = now
            dueIds.append(queue[index].waiterId)
        }
        guard !dueIds.isEmpty else { return }

        let checkedNext = await checkNextStopped()
        for id in dueIds {
            await sendWaitingEvent(waiterId: id, checkedNext: checkedNext)
        }
    }

    private func notifyWaiter(waiterId: String) async {
        guard queue.contains(where: { $0.waiterId == waiterId }) else { return }
        let checkedNext = await checkNextStopped()
        await sendWaitingEvent(waiterId: waiterId, checkedNext: checkedNext)
    }

    private func checkNextStopped() async -> (waiterId: String?, stopped: Bool) {
        guard let next = nextWaiter(), let pid = ProcessTree.narrowed(next.rootPid) else {
            return (nil, false)
        }
        let nextId = next.waiterId
        let isStopped = await probes.isProcessStopped(pid)
        return (nextId, isStopped)
    }

    private func sendWaitingEvent(
        waiterId: String,
        checkedNext: (waiterId: String?, stopped: Bool)
    ) async {
        guard let waiter = queue.first(where: { $0.waiterId == waiterId }) else { return }
        let why = waiter.why ?? BudgetWaitReason(reason: .turn)
        let registered = why.reason == .diskLow ? await probes.isRegisteredProject(waiter.checkout) : false

        guard let index = queue.firstIndex(where: { $0.waiterId == waiterId }) else { return }
        if queue[index].isClosed() {
            let dead = queue.remove(at: index)
            logAbandoned(dead, reason: .disconnect, at: probes.now())
            dead.continuation.resume(returning: .disconnected)
            ensureTimer()
            return
        }

        var nextInfo: BudgetWaiterInfo?
        if let next = nextWaiter(), next.waiterId != waiterId {
            nextInfo = next.info(stopped: next.waiterId == checkedNext.waiterId ? checkedNext.stopped : false)
        }
        let now = probes.now()
        let event = BudgetWaitingEvent(
            head: nextInfo,
            lane: queue[index].lane,
            leases: leases.map(\.info),
            now: now,
            registeredCheckout: (why.reason == .diskLow && registered) ? true : nil,
            why: why)

        do {
            let frame = try NDJSON.encodeLine(WireEvent(event: BudgetWireEvent.waiting, params: event))
            queue[index].sendEvent(frame)
        } catch {
            DirectaLog.daemon.error(
                "budget: waiting event for waiter \(waiterId) could not be encoded and was not sent: \(error)")
        }
    }

    /** What the sampling timer should wait between samples: a second while a
        lease warms or a waiter is queued, five seconds while only warmed
        leases live, nothing (so no timer) while neither exists. */
    private func cadence() -> Duration? {
        guard !stopped else { return nil }
        if !queue.isEmpty || leases.contains(where: \.warming) { return probes.cadence.warming }
        return leases.isEmpty ? nil : probes.cadence.steady
    }

    private func ensureTimer() {
        guard let interval = cadence() else {
            cancelTimer()
            return
        }
        guard timerTask == nil || timerInterval != interval else { return }
        timerTask?.cancel()
        timerGeneration &+= 1
        let generation = timerGeneration
        timerInterval = interval
        timerTask = Task { [weak self] in
            await self?.runTimer(interval: interval, generation: generation)
        }
    }

    private func cancelTimer() {
        timerTask?.cancel()
        timerTask = nil
        timerInterval = nil
    }

    /** Samples when `interval` has passed since the last sample (any sample,
        a status read's included), sleeping to a clock deadline between ticks.
        A tick that changes the interval replaces this loop through
        `ensureTimer`. A loop that ends on its own (nothing left to sample)
        clears its slot, unless a newer loop already took it, so the next
        `ensureTimer` starts a timer instead of trusting a finished one. */
    private func runTimer(interval: Duration, generation: UInt64) async {
        let clock = ContinuousClock()
        while !Task.isCancelled, !stopped, cadence() != nil {
            let due = lastSampleAt.map { $0.advanced(by: interval) } ?? clock.now
            if due > clock.now {
                try? await clock.sleep(until: due)
                continue
            }
            await refreshAndSchedule()
        }
        if timerGeneration == generation {
            timerTask = nil
            timerInterval = nil
        }
    }

    private func observationForScheduling() async -> Observation {
        let current: Observation
        if timerTask != nil, let observation {
            current = observation
        } else {
            current = await freshObservation()
        }
        return await secondSampleIfRatesAreMissing(after: current)
    }

    private func secondSampleIfRatesAreMissing(after first: Observation) async -> Observation {
        let ratesCanFollow = !first.signals.hasRates && first.sample.swapTrafficBytes != nil
        guard ratesCanFollow, !leases.isEmpty else { return first }

        let due = (lastSampleAt ?? .now).advanced(by: .seconds(BudgetPolicy.minRateGapSeconds))
        do {
            try await ContinuousClock().sleep(until: due)
        } catch {
            return first
        }
        guard !stopped else { return first }

        return await sample()
    }

    private func freshObservation() async -> Observation {
        if let observation, let lastSampleAt,
            lastSampleAt.duration(to: .now) < probes.cadence.statusReuse
        {
            await sendDueWaitLines()
            return observation
        }
        let taken = await sample()
        scheduleSynchronously()
        await sendDueWaitLines()
        return taken
    }

    private func sample() async -> Observation {
        if let inFlight, inFlight.generation == devServerGeneration { return await inFlight.task.value }
        nextPassId &+= 1
        let passId = nextPassId
        let generation = devServerGeneration
        let task = Task { await self.measure(passId: passId, generation: generation) }
        inFlight = (generation, passId, task)
        return await task.value
    }

    private func measure(passId: UInt64, generation: UInt64) async -> Observation {
        let measuredLeaseIds = Set(leases.map(\.record.lease.leaseId))
        let leaseRoots = leases.compactMap(\.record.root?.pid)
        let devRoots = await probes.devServerRootPids()

        async let machine = probes.machineSample()
        let footprints =
            devRoots.isEmpty && leaseRoots.isEmpty
            ? BudgetFootprints() : await probes.footprints(devRoots, leaseRoots)
        let sample = await machine

        if inFlight?.id == passId { inFlight = nil }
        let taken = integrate(
            sample: sample, footprints: footprints, devRoots: devRoots, measuredLeaseIds: measuredLeaseIds)
        lastSampleAt = generation == devServerGeneration ? .now : nil
        return taken
    }

    private func integrate(
        sample: BudgetMachineSample,
        footprints: BudgetFootprints,
        devRoots: [pid_t],
        measuredLeaseIds: Set<String>
    ) -> Observation {
        var devReadings: [pid_t: Int] = [:]
        for root in devRoots {
            devReadings[root] = footprints.megabytes[root] ?? devServerReadings[root] ?? 0
        }
        devServerReadings = devReadings

        var warmupEnded = false
        for index in leases.indices where measuredLeaseIds.contains(leases[index].record.lease.leaseId) {
            let readingMb = leases[index].record.root.flatMap { root in
                footprints.identities[root.pid] == root ? footprints.megabytes[root.pid] : 0
            }
            if let readingMb {
                leases[index].readingMb = readingMb
                leases[index].peakMb = max(leases[index].peakMb ?? 0, readingMb)
                if leases[index].warming {
                    leases[index].readings.append(BudgetFootprintReading(at: sample.at, mb: readingMb))
                }
            }
            if leases[index].warming, advanceWarmup(index: index, now: sample.at) {
                warmupEnded = true
            }
        }
        if warmupEnded {
            persistLeases()
        }

        let signals: BudgetSignals
        let newReadings: BudgetSignals
        if let rateBase, let carried = observation?.signals,
            case let gapSeconds = sample.at.timeIntervalSince(rateBase.at),
            gapSeconds >= 0, gapSeconds < BudgetPolicy.minRateGapSeconds
        {
            signals = carried
            newReadings = BudgetSignals()
        } else {
            signals = BudgetPolicy.signals(previous: rateBase, current: sample)
            newReadings = signals
            rateBase = sample
        }
        let current = Observation(
            cpuLatch: (observation?.cpuLatch ?? .initial).advanced(
                cpuIdlePercent: newReadings.cpuIdlePercent, at: sample.at),
            criticalLatch: (observation?.criticalLatch ?? .initial).advanced(
                pressureLevel: sample.pressureLevel, swapMbPerSecond: newReadings.swapMbPerSecond, at: sample.at),
            devServerMb: devReadings.values.reduce(0, +),
            sample: sample,
            signals: signals,
            swapLatch: (observation?.swapLatch ?? .initial).advanced(
                swapMbPerSecond: newReadings.swapMbPerSecond, at: sample.at))
        observation = current
        return current
    }

    private func advanceWarmup(index: Int, now: Date) -> Bool {
        let lane = leases[index].lane
        let startedAt = leases[index].warmupStartedAt
        if let end = BudgetPolicy.warmupEnd(
            lane: lane, now: now, readings: leases[index].readings, startedAt: startedAt)
        {
            leases[index].warming = false
            leases[index].warmupEnd = end
            leases[index].warmupSeconds = BudgetLogRecord.roundedSeconds(now.timeIntervalSince(startedAt))
            leases[index].readings = []
            return true
        }
        leases[index].readings = BudgetPolicy.retainedWarmupReadings(
            lane: lane, now: now, readings: leases[index].readings)
        return false
    }

    private func currentRoom(_ observation: Observation) -> BudgetRoom {
        BudgetPolicy.room(
            devServerMb: observation.devServerMb,
            leases: leases.map(\.meter),
            sample: observation.sample,
            sharePercent: sharePercent)
    }

    private func currentGovernedMb() -> Int {
        leases.reduce(observation?.devServerMb ?? 0) { $0 + $1.meter.chargeMb }
    }

    private func applyReadings(
        to record: inout BudgetLogRecord, observation: Observation, room: BudgetRoom
    ) {
        record.cpuIdlePercent = observation.signals.cpuIdlePercent
        record.critical = observation.criticalLatch.isOn
        record.freeDiskMb = observation.sample.freeDiskMb
        record.governedMb = room.governedMb
        record.headroomMb = room.headroomMb
        record.occupiedMb = observation.sample.occupiedMb
        record.pressureLevel = observation.sample.pressureLevel
        record.roomMb = room.roomMb
        record.swapMbPerSecond = observation.signals.swapMbPerSecond
        record.swapping = observation.swapLatch.isOn
    }

    private func abandonedRecord(
        _ waiter: QueuedWaiter,
        reason: BudgetLogReason,
        at now: Date
    ) -> BudgetLogRecord {
        var record = BudgetLogRecord(
            checkout: waiter.checkout,
            event: .abandoned,
            kind: waiter.kind,
            label: waiter.label,
            lane: waiter.lane,
            pid: waiter.rootPid,
            queueDepth: queue.count,
            reason: reason,
            time: now,
            waitReason: waiter.why,
            waitSeconds: BudgetLogRecord.roundedSeconds(now.timeIntervalSince(waiter.queuedAt)))
        if let observation {
            applyReadings(to: &record, observation: observation, room: currentRoom(observation))
        }
        return record
    }

    private func logAbandoned(_ waiter: QueuedWaiter, reason: BudgetLogReason, at now: Date) {
        log?.append(abandonedRecord(waiter, reason: reason, at: now))
    }

    private func logLeaseEnded(
        _ lease: LiveLease,
        event: BudgetLogEvent,
        reason: BudgetLogReason?,
        at now: Date
    ) {
        let end = endOfWarmup(lease, at: now)
        logLeaseEnded(
            lease.record, event: event, peakMb: lease.peakMb, reason: reason, warmupEnd: end.end,
            warmupSeconds: end.seconds, at: now)
    }

    /** `restore-prune` omits `holdSeconds`: the exit happened during the
        outage and its time is unobserved. */
    private func logLeaseEnded(
        _ row: PersistedBudgetLease,
        event: BudgetLogEvent,
        peakMb: Int?,
        reason: BudgetLogReason?,
        warmupEnd: BudgetWarmupEnd?,
        warmupSeconds: Double?,
        at now: Date
    ) {
        log?.append(
            BudgetLogRecord(
                checkout: row.lease.checkout,
                event: event,
                governedMb: currentGovernedMb(),
                holdSeconds: reason == .restorePrune
                    ? nil : BudgetLogRecord.roundedSeconds(now.timeIntervalSince(row.lease.startedAt)),
                kind: row.lease.kind,
                label: row.lease.label,
                lane: row.lane ?? .default,
                leaseId: row.lease.leaseId,
                peakMb: peakMb,
                pid: row.lease.pid,
                queueDepth: queue.count,
                reason: reason,
                time: now,
                warmupEnd: warmupEnd,
                warmupSeconds: warmupSeconds))
    }

    private func endOfWarmup(_ lease: LiveLease, at now: Date) -> (end: BudgetWarmupEnd?, seconds: Double?) {
        if let end = lease.warmupEnd { return (end, lease.warmupSeconds) }
        guard lease.warming else { return (nil, nil) }
        let end =
            BudgetPolicy.warmupEnd(
                lane: lease.lane, leaseEnded: true, now: now, readings: lease.readings,
                startedAt: lease.warmupStartedAt) ?? .ended
        return (end, BudgetLogRecord.roundedSeconds(now.timeIntervalSince(lease.warmupStartedAt)))
    }

    private func buildStatus(
        observation: Observation, nextStopped: Bool?, nextWaiterId: String?
    ) -> BudgetStatusResult {
        let room = currentRoom(observation)
        let queueInfo = queue.map { waiter in
            waiter.info(stopped: waiter.waiterId == nextWaiterId ? nextStopped : nil)
        }
        let gates = BudgetSchedulerSignals(
            cpuLatch: observation.cpuLatch, criticalLatch: observation.criticalLatch, room: room,
            sample: observation.sample, signals: observation.signals, swapLatch: observation.swapLatch)
        return BudgetStatusResult(
            cpuIdlePercent: observation.signals.cpuIdlePercent,
            cpuSpare: gates.cpuSpare,
            critical: gates.critical,
            devServerMb: observation.devServerMb,
            freeDiskMb: observation.sample.freeDiskMb,
            governedMb: room.governedMb,
            headroomMb: room.headroomMb,
            leases: leases.map(\.info),
            occupiedMb: observation.sample.occupiedMb,
            pendingMb: room.pendingMb,
            physicalMb: observation.sample.physicalMb,
            pressureLevel: observation.sample.pressureLevel,
            queue: queueInfo,
            roomMb: room.roomMb,
            sampledAt: observation.sample.at,
            sharePercent: sharePercent,
            swapMbPerSecond: observation.signals.swapMbPerSecond,
            swapping: gates.swapping,
            thresholdMb: room.thresholdMb)
    }
}
