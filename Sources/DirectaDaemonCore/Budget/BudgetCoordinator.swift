import DirectaKit
import Dispatch
import Foundation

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

public struct PersistedBudgetLease: Codable, Equatable, Sendable {
    public var holder: ProcessIdentity?
    public var joinedHolders: [ProcessIdentity]?
    public var lane: BudgetLane
    public var lease: PersistedLeaseDetails
    public var peakMb: Int?
    public var root: ProcessIdentity?

    public var recordedHolders: [ProcessIdentity] {
        (holder.map { [$0] } ?? []) + (joinedHolders ?? [])
    }

    private enum CodingKeys: String, CodingKey {
        case holder
        case joinedHolders
        case lane
        case lease
        case peakMb
        case root
    }

    public init(
        holder: ProcessIdentity?, joinedHolders: [ProcessIdentity]? = nil, lane: BudgetLane = .default,
        lease: PersistedLeaseDetails, peakMb: Int? = nil, root: ProcessIdentity? = nil
    ) {
        self.holder = holder
        self.joinedHolders = joinedHolders
        self.lane = lane
        self.lease = lease
        self.peakMb = peakMb
        self.root = root
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let holder = try container.decodeIfPresent(ProcessIdentity.self, forKey: .holder)
        let storedLane = try container.decodeIfPresent(BudgetLane.self, forKey: .lane)
        let storedRoot = try container.decodeIfPresent(ProcessIdentity.self, forKey: .root)
        self.holder = holder
        self.joinedHolders = try container.decodeIfPresent([ProcessIdentity].self, forKey: .joinedHolders)
        self.lane = storedLane ?? .default
        self.lease = try container.decode(PersistedLeaseDetails.self, forKey: .lease)
        self.peakMb = try container.decodeIfPresent(Int.self, forKey: .peakMb)
        self.root = storedLane == nil ? storedRoot ?? holder : storedRoot
    }
}

public struct BudgetLeasesFile: Codable, Equatable, Sendable {
    public var leases: [PersistedBudgetLease]

    public init(leases: [PersistedBudgetLease] = []) {
        self.leases = leases
    }
}

public enum BudgetAcquireOutcome: Sendable, Equatable {
    case admitted(BudgetAcquireResult)
    case disconnected
}

public actor BudgetCoordinator {
    private enum Warmup {
        case ended(BudgetWarmupEnd, seconds: Double)
        case unmeasured
        case warming(readings: [BudgetFootprintReading], startedAt: Date)
    }

    private struct LeaseRoot {
        let pid: pid_t
        let pids: [pid_t]
    }

    private struct LiveLease {
        var connections: Set<UUID> = []
        var peakMb: Int?
        var readingMb: Int?
        var record: PersistedBudgetLease
        var warmup: Warmup

        var chargesPlaceholderOnly: Bool { record.root == nil }

        var isWarming: Bool {
            if case .warming = warmup { return true }
            return false
        }

        var lane: BudgetLane { record.lane }

        var persisted: PersistedBudgetLease {
            var row = record
            row.peakMb = peakMb
            return row
        }

        var meter: BudgetLeaseMeter {
            BudgetLeaseMeter(
                lane: lane, peakMb: peakMb, readingMb: readingMb, warming: isWarming || chargesPlaceholderOnly)
        }

        mutating func recordWarmupReading(_ reading: BudgetFootprintReading) {
            guard case .warming(var readings, let startedAt) = warmup else { return }
            warmup = .unmeasured
            readings.append(reading)
            warmup = .warming(readings: readings, startedAt: startedAt)
        }

        mutating func advanceWarmup(now: Date) -> Bool {
            guard case .warming(let readings, let startedAt) = warmup else { return false }
            if let end = BudgetPolicy.warmupEnd(lane: lane, now: now, readings: readings, startedAt: startedAt) {
                warmup = .ended(end, seconds: BudgetLogRecord.roundedSeconds(now.timeIntervalSince(startedAt)))
                return true
            }
            warmup = .warming(
                readings: BudgetPolicy.retainedWarmupReadings(lane: lane, now: now, readings: readings),
                startedAt: startedAt)
            return false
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
                warming: isWarming)
        }
    }

    private struct QueuedWaiter {
        let checkout: String
        let connectionId: UUID
        let continuation: CheckedContinuation<BudgetAcquireOutcome, Never>
        let holderPid: pid_t
        let isClosed: @Sendable () -> Bool
        let kind: String
        let label: String
        let lane: BudgetLane
        var lastNotifiedAt: Date
        let queuedAt: Date
        let root: LeaseRoot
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
                pid: Int(root.pid),
                queuedAt: queuedAt,
                stopped: stopped,
                waiterId: waiterId)
        }
    }

    private struct CheckedHead {
        let stopped: Bool
        let waiter: QueuedWaiter?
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
    private let statusChanges: StatusChangeSignal?
    private let watchQueue = DispatchQueue(label: "dev.quantizor.directa.budget.holder")

    private var daemonAncestors: Set<pid_t>?
    private var devServerGeneration: UInt64 = 0
    private var devServerReadings: [pid_t: Int] = [:]
    private var devServerWatch: Task<Void, Never>?
    private var holderWatches: [String: [pid_t: any DispatchSourceProcess]] = [:]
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
        probes: BudgetProbes,
        statusChanges: StatusChangeSignal? = nil
    ) {
        self.configFile = configFile
        self.leasesFile = leasesFile
        self.log = log
        self.probes = probes
        let saved = AtomicFile.loadDefensively(BudgetConfigFile.self, from: configFile)
        self.sharePercent = BudgetPolicy.clampedSharePercent(saved?.sharePercent)
        self.statusChanges = statusChanges
    }

    public func stop() {
        stopped = true
        stopSampling()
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
            var readingHolders: [ProcessIdentity] = []
            for holder in row.recordedHolders
            where !readingHolders.contains(holder) && isRecordableHolder(holder.pid)
                && probes.processIdentity(holder.pid) == holder
            {
                readingHolders.append(holder)
            }
            guard !readingHolders.isEmpty else {
                dropped.append(row)
                continue
            }
            let isMeasured = row.root != nil
            leases.append(
                LiveLease(
                    peakMb: isMeasured ? row.peakMb : nil,
                    record: PersistedBudgetLease(
                        holder: row.holder, joinedHolders: row.joinedHolders, lane: row.lane, lease: row.lease,
                        root: row.root),
                    warmup: isMeasured ? .warming(readings: [], startedAt: probes.now()) : .unmeasured))
            for holder in readingHolders {
                armHolderWatch(leaseId: leaseId, pid: holder.pid)

                let holderOutlivedTheWatchArming = probes.processIdentity(holder.pid) == holder
                if !holderOutlivedTheWatchArming {
                    cancelHolderWatch(leaseId: leaseId, pid: holder.pid)
                }
            }
            if holderWatches[leaseId] == nil {
                leases.removeAll { $0.record.lease.leaseId == leaseId }
                dropped.append(row)
            }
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

    public func devServersChanged() {
        guard !stopped else { return }
        devServerGeneration &+= 1
        lastSampleAt = nil
        if timerTask != nil {
            cancelTimer()
            ensureTimer()
        }
    }

    private func followDevServers() {
        guard devServerWatch == nil, let statusChanges else { return }
        devServerWatch = Task { [weak self] in
            await self?.watchDevServerRoots(following: statusChanges)
        }
    }

    private func watchDevServerRoots(following changes: StatusChangeSignal) async {
        var knownRoots: Set<pid_t>?
        while !Task.isCancelled, !stopped {
            let token = changes.token
            let currentRoots = Set(await probes.devServerRootPids())
            if let knownRoots, knownRoots != currentRoots {
                devServersChanged()
            }
            knownRoots = currentRoots
            _ = await changes.wait(after: token, timeoutSeconds: StatusChangeSignal.maxWaitSeconds)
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
        let requestedPid = pid_t(clamping: params.pid)
        let holderPid = params.holderPid.map { pid_t(clamping: $0) } ?? requestedPid

        if let adopted = adoptRestoredLease(holderPid: holderPid, connectionId: connectionId) {
            return adopted
        }

        let (root, rootAncestors) = await leaseRoot(requested: requestedPid, holder: holderPid)
        guard !stopped, !isClosed() else { return .disconnected }

        if let joinable = joinableLease(root: root, ancestors: rootAncestors),
            let joinedIndex = leases.firstIndex(where: { $0.record.lease.leaseId == joinable.record.lease.leaseId })
        {
            leases[joinedIndex].connections.insert(connectionId)
            if let joinedHolder = recordableHolderIdentity(holderPid),
                case let record = leases[joinedIndex].record,
                !record.recordedHolders.contains(joinedHolder)
            {
                leases[joinedIndex].record.joinedHolders = (record.joinedHolders ?? []) + [joinedHolder]
                persistLeases()
            }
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
                root: root,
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

    private func adoptRestoredLease(holderPid: pid_t, connectionId: UUID) -> BudgetAcquireOutcome? {
        guard !holderWatches.isEmpty,
            let identity = recordableHolderIdentity(holderPid),
            let index = leases.firstIndex(where: {
                holderWatches[$0.record.lease.leaseId]?[identity.pid] != nil
                    && $0.record.recordedHolders.contains(identity)
            })
        else { return nil }
        leases[index].connections.insert(connectionId)
        let adopted = leases[index]
        cancelHolderWatch(leaseId: adopted.record.lease.leaseId, pid: identity.pid)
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

    private func daemonAncestorSet() async -> Set<pid_t> {
        if let daemonAncestors { return daemonAncestors }
        let found = Set(await probes.ancestorPids(probes.daemonPid))
        daemonAncestors = found
        return found
    }

    private func ancestorSet(of pid: pid_t, skippingWhenSameAs other: pid_t? = nil) async -> Set<pid_t> {
        pid == other ? [] : Set(await probes.ancestorPids(pid))
    }

    private func leaseRoot(requested: pid_t, holder: pid_t) async -> (root: LeaseRoot, ancestors: Set<pid_t>) {
        async let daemonAncestors = daemonAncestorSet()
        async let devServerRootPids = probes.devServerRootPids()
        async let requestedAncestors = ancestorSet(of: requested)
        async let holderAncestors = ancestorSet(of: holder, skippingWhenSameAs: requested)
        let devServerRoots = Set(await devServerRootPids)
        let daemonAncestorPids = await daemonAncestors
        let requestedAncestorPids = await requestedAncestors
        let holderAncestorPids = await holderAncestors

        func isBarred(_ pid: pid_t, ancestors: Set<pid_t>) -> Bool {
            pid < 2 || pid == probes.daemonPid || daemonAncestorPids.contains(pid) || devServerRoots.contains(pid)
                || !ancestors.isDisjoint(with: devServerRoots)
        }

        let requestedBarred = isBarred(requested, ancestors: requestedAncestorPids)
        let holderBarred = holder == requested ? requestedBarred : isBarred(holder, ancestors: holderAncestorPids)
        if requestedBarred {
            return holderBarred
                ? (LeaseRoot(pid: requested, pids: []), [])
                : (LeaseRoot(pid: holder, pids: [holder]), holderAncestorPids)
        }
        let pids = holderBarred || holder == requested ? [requested] : [requested, holder]
        return (LeaseRoot(pid: requested, pids: pids), requestedAncestorPids)
    }

    private func firstIdentity(of pids: [pid_t]) -> ProcessIdentity? {
        for pid in pids {
            if let identity = probes.processIdentity(pid) {
                return identity
            }
        }
        return nil
    }

    private func joinableLease(root: LeaseRoot, ancestors: Set<pid_t>) -> LiveLease? {
        guard !leases.isEmpty, let rootPid = root.pids.first else { return nil }
        let ownIdentity = probes.processIdentity(rootPid)
        return leases.first { lease in
            guard let leaseRoot = lease.record.root else { return false }
            if leaseRoot == ownIdentity { return true }
            return ancestors.contains(leaseRoot.pid) && probes.processIdentity(leaseRoot.pid) == leaseRoot
        }
    }

    private func isRecordableHolder(_ pid: pid_t) -> Bool {
        pid > 1 && pid != probes.daemonPid
    }

    private func recordableHolderIdentity(_ pid: pid_t) -> ProcessIdentity? {
        guard isRecordableHolder(pid) else { return nil }
        return probes.processIdentity(pid)
    }

    private func armHolderWatch(leaseId: String, pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: watchQueue)
        source.setEventHandler { [weak self] in
            Task { [weak self] in
                await self?.holderExited(leaseId: leaseId, pid: pid)
            }
        }
        holderWatches[leaseId, default: [:]][pid] = source
        source.resume()
    }

    private func cancelHolderWatch(leaseId: String, pid: pid_t) {
        guard var watches = holderWatches[leaseId], let source = watches.removeValue(forKey: pid) else { return }
        source.cancel()
        holderWatches[leaseId] = watches.isEmpty ? nil : watches
    }

    private func hasNoHolder(_ lease: LiveLease) -> Bool {
        lease.connections.isEmpty && holderWatches[lease.record.lease.leaseId] == nil
    }

    private func holderExited(leaseId: String, pid: pid_t) {
        cancelHolderWatch(leaseId: leaseId, pid: pid)
        guard !stopped,
            let index = leases.firstIndex(where: { $0.record.lease.leaseId == leaseId && hasNoHolder($0) })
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
        for watches in holderWatches.values {
            for source in watches.values {
                source.cancel()
            }
        }
        holderWatches.removeAll()
    }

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
        buildStatus(observation: observation, head: await checkedHead())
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
                let rootIdentity = firstIdentity(of: waiter.root.pids)
                let leasePid = Int(rootIdentity?.pid ?? waiter.root.pid)
                leases.append(
                    LiveLease(
                        connections: [waiter.connectionId],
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
                        warmup: .warming(readings: [], startedAt: now)))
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

        let head = await checkedHead()
        for id in dueIds {
            await sendWaitingEvent(waiterId: id, head: head)
        }
    }

    private func notifyWaiter(waiterId: String) async {
        guard queue.contains(where: { $0.waiterId == waiterId }) else { return }
        await sendWaitingEvent(waiterId: waiterId, head: await checkedHead())
    }

    private func checkedHead() async -> CheckedHead {
        guard let waiter = nextWaiter() else { return CheckedHead(stopped: false, waiter: nil) }
        return CheckedHead(stopped: await probes.isProcessStopped(waiter.root.pid), waiter: waiter)
    }

    private func sendWaitingEvent(waiterId: String, head: CheckedHead) async {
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

        let headInfo = head.waiter.flatMap { $0.waiterId == waiterId ? nil : $0.info(stopped: head.stopped) }
        let now = probes.now()
        let event = BudgetWaitingEvent(
            head: headInfo,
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

    private func cadence() -> Duration? {
        guard !stopped else { return nil }
        if !queue.isEmpty || leases.contains(where: \.isWarming) { return probes.cadence.warming }
        return leases.isEmpty ? nil : probes.cadence.steady
    }

    private func ensureTimer() {
        guard let interval = cadence() else {
            stopSampling()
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
        followDevServers()
    }

    private func cancelTimer() {
        timerTask?.cancel()
        timerTask = nil
        timerInterval = nil
    }

    private func stopSampling() {
        cancelTimer()
        devServerWatch?.cancel()
        devServerWatch = nil
    }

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
            stopSampling()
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
                leases[index].recordWarmupReading(BudgetFootprintReading(at: sample.at, mb: readingMb))
            }
            if leases[index].advanceWarmup(now: sample.at) {
                warmupEnded = true
            }
        }
        if warmupEnded {
            persistLeases()
        }

        if let rateBase, let kept = observation, sample.at < rateBase.at {
            return kept
        }

        let signals: BudgetSignals
        let newReadings: BudgetSignals
        if let rateBase, let carried = observation?.signals,
            case let gapSeconds = sample.at.timeIntervalSince(rateBase.at),
            gapSeconds < BudgetPolicy.minRateGapSeconds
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
            pid: Int(waiter.root.pid),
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
                lane: row.lane,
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
        switch lease.warmup {
        case .ended(let end, let seconds):
            return (end, seconds)
        case .unmeasured:
            return (nil, nil)
        case .warming(let readings, let startedAt):
            let end =
                BudgetPolicy.warmupEnd(
                    lane: lease.lane, leaseEnded: true, now: now, readings: readings, startedAt: startedAt)
                ?? .ended
            return (end, BudgetLogRecord.roundedSeconds(now.timeIntervalSince(startedAt)))
        }
    }

    private func buildStatus(observation: Observation, head: CheckedHead) -> BudgetStatusResult {
        let room = currentRoom(observation)
        let queueInfo = queue.map { waiter in
            waiter.info(stopped: waiter.waiterId == head.waiter?.waiterId ? head.stopped : nil)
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
