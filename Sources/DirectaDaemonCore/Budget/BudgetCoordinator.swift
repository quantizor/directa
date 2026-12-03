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
    public var root: ProcessIdentity?

    public init(
        holder: ProcessIdentity?, lane: BudgetLane? = nil, lease: PersistedLeaseDetails,
        root: ProcessIdentity? = nil
    ) {
        self.holder = holder
        self.lane = lane
        self.lease = lease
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
        /** nil for a lease restored from the file: no socket owns it until its
            holder re-acquires, and its holder's exit reclaims it. */
        var connectionId: UUID?
        var peakMb: Int?
        var readingMb: Int?
        /** Only while warming: the opening reading and the trailing warm-up
            window, which is all `BudgetPolicy.warmupEnd` reads. */
        var readings: [BudgetFootprintReading] = []
        let record: PersistedBudgetLease
        var warming: Bool
        var warmupEnd: BudgetWarmupEnd?
        var warmupSeconds: Double?

        var lane: BudgetLane { record.lane ?? .default }

        var meter: BudgetLeaseMeter {
            BudgetLeaseMeter(lane: lane, peakMb: peakMb, readingMb: readingMb, warming: warming)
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

        var scheduled: BudgetScheduledLease {
            BudgetScheduledLease(lane: lane, leaseId: record.lease.leaseId)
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
        var lastNotifiedAt: Date?
        let measuresRoot: Bool
        let queuedAt: Date
        let rootPid: Int
        let sendEvent: @Sendable (Data) -> Void
        let sequence: UInt64
        let waiterId: String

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

    /** The latest machine sample with what carries from one sample to the
        next: the rates it yields and the two latches. */
    private struct Observation {
        let cpuLatch: BudgetCpuLatch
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

    private var devServerGeneration: UInt64 = 0
    private var devServerReadings: [pid_t: Int] = [:]
    /** Keyed by lease id, one per restored lease that no connection owns yet.
        Not `ExitWatcher.shared`, whose slots are keyed by pid and shared with
        the supervisors. */
    private var holderWatches: [String: any DispatchSourceProcess] = [:]
    private var inFlight: Task<Observation, Never>?
    private var lastSampleAt: ContinuousClock.Instant?
    private var lastWaiting: [String: BudgetWaitReason] = [:]
    private var leases: [LiveLease] = []
    private var nextSequence: UInt64 = 0
    private var observation: Observation?
    private var queue: [QueuedWaiter] = []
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

    /** Restores the lease table a previous daemon persisted, keeping each row
        whose holder is still the same live process (pid, kernel start time,
        and unique id all equal) and dropping the rest (a reboot, a holder that
        exited, a recycled pid). The file is rewritten only when a row is
        dropped. A file that exists but cannot be read is left untouched and
        the table starts empty. Idempotent: a lease already in the table is
        skipped. A kept lease starts warmed: its running peak begins at its
        first reading after the restore. */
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
            let record = PersistedBudgetLease(
                holder: holder, lane: row.lane ?? .default, lease: row.lease, root: row.root ?? holder)
            leases.append(LiveLease(connectionId: nil, record: record, warming: false))
            armHolderWatch(leaseId: leaseId, pid: holder.pid)

            /** The holder can exit between the identity read and the watch
                arming, and a process source armed on a pid that already exited
                never fires; a second read after arming closes that window. */
            if probes.processIdentity(holder.pid) == holder {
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

    /** Acquires a machine budget lease for `connectionId`, parking until
        admitted or until `connectionId` closes. */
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

        /** Assign FIFO arrival sequence synchronously before any `await` so
            concurrent callers cannot invert arrival order across probe reads. */
        nextSequence += 1
        let arrivalSequence = nextSequence
        let canonicalCheckout = canonicalProjectPath(params.checkout)
        let waiterId = UUID().uuidString.lowercased()
        let holderPid = params.holderPid ?? params.pid

        if let adopted = adoptRestoredLease(holderPid: holderPid, connectionId: connectionId) {
            return adopted
        }

        /** Ancestor-lease backstop: when any live lease exists, check whether
            an ancestor PID already holds one (e.g. a parent stripped
            `DIRECTA_BUDGET_LEASE`) before admitting or queueing. */
        if !leases.isEmpty, let narrowPid = ProcessTree.narrowed(params.pid) {
            let ancestors = await probes.ancestorPids(narrowPid)
            guard !stopped, !isClosed() else { return .disconnected }
            let ancestorSet = Set(ancestors.map(Int.init))
            if let parentLease = leases.first(where: { ancestorSet.contains($0.record.lease.pid) }) {
                log?.append(
                    BudgetLogRecord(
                        checkout: canonicalCheckout,
                        event: .joinedAncestor,
                        joinedAncestorPid: parentLease.record.lease.pid,
                        kind: params.kind,
                        label: params.label,
                        lane: parentLease.lane,
                        leaseId: parentLease.record.lease.leaseId,
                        pid: params.pid,
                        queueDepth: queue.count,
                        time: probes.now()))
                return .admitted(
                    BudgetAcquireResult(
                        joinedAncestorPid: parentLease.record.lease.pid,
                        lane: parentLease.lane,
                        leaseId: parentLease.record.lease.leaseId))
            }
        }

        let root = await leaseRoot(requested: params.pid, holder: holderPid)
        guard !stopped, !isClosed() else { return .disconnected }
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
                measuresRoot: root.measured,
                queuedAt: now,
                rootPid: root.pid,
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

    /** Releases `leaseId` if owned by `connectionId`. Idempotent when the
        lease is already gone, and a no-op for a restored lease no connection
        owns (its holder's exit reclaims it); refuses attempts to release
        another connection's live lease. */
    public func release(leaseId: String, connectionId: UUID) throws {
        guard !stopped, let index = leases.firstIndex(where: { $0.record.lease.leaseId == leaseId }) else {
            return
        }
        guard let ownerId = leases[index].connectionId else { return }
        guard ownerId == connectionId else {
            throw WireError(
                code: .usage,
                message: "cannot release budget lease \(leaseId): owned by another connection")
        }
        let removed = leases.remove(at: index)
        persistLeases()
        logLeaseEnded(removed, event: .released, reason: nil, at: probes.now())
        rescheduleAfterReclaim()
    }

    /** Reclaims every live lease and queued waiter bound to `connectionId`.
        Once sealed, only that connection's waiters are released: its leases
        stay in the table the next daemon restores. */
    public func connectionClosed(_ connectionId: UUID) {
        let now = probes.now()
        let removedWaiters = queue.filter { $0.connectionId == connectionId }
        queue.removeAll { $0.connectionId == connectionId }
        for waiter in removedWaiters {
            logAbandoned(waiter, reason: .disconnect, at: now)
            waiter.continuation.resume(returning: .disconnected)
        }
        guard !stopped else { return }

        let removedLeases = leases.filter { $0.connectionId == connectionId }
        leases.removeAll { $0.connectionId == connectionId }
        if !removedLeases.isEmpty {
            persistLeases()
            for lease in removedLeases {
                logLeaseEnded(lease, event: .reclaimed, reason: .disconnect, at: now)
            }
        }
        rescheduleAfterReclaim()
    }

    /** Returns current machine budget capacity, health, live leases, and wait
        queue (checking whether the head waiter is stopped), from a sample no
        older than `BudgetCadence.statusReuse`. */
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

    /** A retried acquire from the holder of a restored lease takes that lease
        over instead of charging the budget twice: the previous daemon
        persisted the admission and then died before its answer reached the
        client, which reconnected and asked again. */
    private func adoptRestoredLease(holderPid: Int, connectionId: UUID) -> BudgetAcquireOutcome? {
        guard leases.contains(where: { $0.connectionId == nil }),
            let identity = recordableHolderIdentity(holderPid),
            let index = leases.firstIndex(where: {
                $0.connectionId == nil && $0.record.holder == identity
            })
        else { return nil }
        leases[index].connectionId = connectionId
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

    /** The process a lease is charged for: the caller's `pid`, unless that is
        launchd, the daemon, or one of the daemon's ancestors (charging any of
        them would charge the whole Mac or every server), in which case the
        holder stands in. When the holder is barred too, the lease names
        `requested` and measures nothing. */
    private func leaseRoot(requested: Int, holder: Int) async -> (measured: Bool, pid: Int) {
        let ancestors = Set(await probes.ancestorPids(probes.daemonPid).map(Int.init))
        func isBarred(_ pid: Int) -> Bool {
            pid < 2 || pid == Int(probes.daemonPid) || ancestors.contains(pid)
        }
        if !isBarred(requested) { return (true, requested) }
        if !isBarred(holder) { return (true, holder) }
        return (false, requested)
    }

    /** Launchd (pid 1) never exits and the daemon is the process being
        replaced, so a lease naming either stays bound to its socket alone. */
    private func isRecordableHolder(_ pid: Int) -> Bool {
        pid > 1 && pid != Int(getpid())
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

    private func holderExited(leaseId: String) {
        holderWatches.removeValue(forKey: leaseId)?.cancel()
        guard !stopped,
            let index = leases.firstIndex(where: { $0.record.lease.leaseId == leaseId && $0.connectionId == nil })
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
                await self?.refreshAndSchedule(notifyDueWaiters: false)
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
            let data = try JSONCoding.encoder().encode(BudgetLeasesFile(leases: leases.map(\.record)))
            try AtomicFile.write(data, to: leasesFile)
        } catch {
            DirectaLog.daemon.error("budget: failed to persist leases to \(leasesFile.path): \(error)")
        }
    }

    private func status(using observation: Observation) async -> BudgetStatusResult {
        let checked = await checkHeadStopped()
        let headStopped: Bool?
        if let head = queue.first {
            headStopped = (head.waiterId == checked.waiterId) ? checked.stopped : false
        } else {
            headStopped = nil
        }
        return buildStatus(observation: observation, headStopped: headStopped)
    }

    private func insertWaiterInOrder(_ waiter: QueuedWaiter) {
        if let index = queue.firstIndex(where: { $0.sequence > waiter.sequence }) {
            queue.insert(waiter, at: index)
        } else {
            queue.append(waiter)
        }
    }

    /** Strictly synchronous scheduling pass: prunes closed waiters, computes
        admissions via `BudgetPolicy.schedule` over the latest observation and
        the live meters, mutates `leases`/`queue`, and resumes admitted
        continuations without crossing any `await`. The table is persisted
        before any admitted client is answered, so a lease a client holds is
        always on disk for the next daemon. */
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
                leases: leases.map(\.scheduled),
                now: now,
                queue: queue.map(\.scheduled),
                signals: BudgetSchedulerSignals(
                    cpuLatch: observation.cpuLatch, room: room, sample: observation.sample,
                    signals: observation.signals, swapLatch: observation.swapLatch))
            lastWaiting = result.waiting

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
                let rootIdentity =
                    waiter.measuresRoot
                    ? ProcessTree.narrowed(waiter.rootPid).flatMap(probes.processIdentity) : nil
                leases.append(
                    LiveLease(
                        connectionId: waiter.connectionId,
                        record: PersistedBudgetLease(
                            holder: recordableHolderIdentity(waiter.holderPid),
                            lane: waiter.lane,
                            lease: PersistedLeaseDetails(
                                checkout: waiter.checkout,
                                kind: waiter.kind,
                                label: waiter.label,
                                leaseId: leaseId,
                                pid: waiter.rootPid,
                                startedAt: now),
                            root: rootIdentity),
                        warming: true))
                var record = BudgetLogRecord(
                    checkout: waiter.checkout,
                    event: .admitted,
                    kind: waiter.kind,
                    label: waiter.label,
                    lane: waiter.lane,
                    leaseId: leaseId,
                    pid: waiter.rootPid,
                    queueDepth: queue.count,
                    time: now,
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

    /** One tick: a fresh sample, then a scheduling pass, then (when asked) a
        waiting event to each waiter whose last one is a wait-line interval
        old. */
    private func refreshAndSchedule(notifyDueWaiters: Bool) async {
        guard !stopped else { return }
        _ = await sample()
        guard !stopped else { return }
        scheduleSynchronously()
        guard notifyDueWaiters, !queue.isEmpty else { return }

        let now = probes.now()
        let dueIds = queue.compactMap { waiter -> String? in
            guard let last = waiter.lastNotifiedAt else { return waiter.waiterId }
            return now.timeIntervalSince(last) >= probes.waitLineInterval ? waiter.waiterId : nil
        }
        guard !dueIds.isEmpty else { return }

        let checkedHead = await checkHeadStopped()
        for id in dueIds {
            await sendWaitingEvent(waiterId: id, checkedHead: checkedHead)
        }
    }

    private func notifyWaiter(waiterId: String) async {
        guard queue.contains(where: { $0.waiterId == waiterId }) else { return }
        let checkedHead = await checkHeadStopped()
        await sendWaitingEvent(waiterId: waiterId, checkedHead: checkedHead)
    }

    private func checkHeadStopped() async -> (waiterId: String?, stopped: Bool) {
        guard let head = queue.first, let pid = ProcessTree.narrowed(head.rootPid) else {
            return (nil, false)
        }
        let headId = head.waiterId
        let isStopped = await probes.isProcessStopped(pid)
        return (headId, isStopped)
    }

    private func sendWaitingEvent(
        waiterId: String,
        checkedHead: (waiterId: String?, stopped: Bool)
    ) async {
        guard let waiter = queue.first(where: { $0.waiterId == waiterId }) else { return }
        let why = lastWaiting[waiterId] ?? BudgetWaitReason(reason: .turn)
        let registered = why.reason == .diskLow ? await probes.isRegisteredProject(waiter.checkout) : false

        guard let index = queue.firstIndex(where: { $0.waiterId == waiterId }) else { return }
        if queue[index].isClosed() {
            let dead = queue.remove(at: index)
            logAbandoned(dead, reason: .disconnect, at: probes.now())
            dead.continuation.resume(returning: .disconnected)
            ensureTimer()
            return
        }

        let headInfo: BudgetWaiterInfo? =
            index == 0
            ? nil
            : queue.first.map { head in
                let isStopped = (head.waiterId == checkedHead.waiterId) ? checkedHead.stopped : false
                return head.info(stopped: isStopped)
            }
        let now = probes.now()
        let event = BudgetWaitingEvent(
            head: headInfo,
            lane: queue[index].lane,
            leases: leases.map(\.info),
            now: now,
            registeredCheckout: (why.reason == .diskLow && registered) ? true : nil,
            why: why)

        queue[index].lastNotifiedAt = now
        if let frame = try? NDJSON.encodeLine(WireEvent(event: BudgetWireEvent.waiting, params: event)) {
            queue[index].sendEvent(frame)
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
            await refreshAndSchedule(notifyDueWaiters: true)
        }
        if timerGeneration == generation {
            timerTask = nil
            timerInterval = nil
        }
    }

    /** The latest observation when the timer keeps it current, or one under
        `BudgetCadence.statusReuse` old; otherwise a new sample. This is why
        the first acquire after an idle gap samples before scheduling. */
    private func observationForScheduling() async -> Observation {
        if timerTask != nil, let observation { return observation }
        return await freshObservation()
    }

    private func freshObservation() async -> Observation {
        if let observation, let lastSampleAt,
            lastSampleAt.duration(to: .now) < probes.cadence.statusReuse
        {
            return observation
        }
        let taken = await sample()
        scheduleSynchronously()
        return taken
    }

    /** One machine sample and one footprint pass, concurrent requests
        coalesced onto the pass already running. */
    private func sample() async -> Observation {
        if let inFlight { return await inFlight.value }
        let task = Task { await self.measure() }
        inFlight = task
        return await task.value
    }

    private func measure() async -> Observation {
        let generation = devServerGeneration
        let measuredLeaseIds = Set(leases.map(\.record.lease.leaseId))
        let leaseRoots = leases.compactMap(\.record.root?.pid)
        let devRoots = await probes.devServerRootPids()

        var roots: [pid_t] = []
        var seen = Set<pid_t>()
        for root in devRoots + leaseRoots where root > 0 && seen.insert(root).inserted {
            roots.append(root)
        }

        async let machine = probes.machineSample()
        let footprints = roots.isEmpty ? BudgetFootprints() : await probes.footprints(roots)
        let sample = await machine

        inFlight = nil
        let taken = integrate(
            sample: sample, footprints: footprints, devRoots: devRoots, measuredLeaseIds: measuredLeaseIds)
        lastSampleAt = generation == devServerGeneration ? .now : nil
        return taken
    }

    /** Folds one sample into the meters and latches. A lease whose root no
        longer wears the recorded identity (exited, or its pid reused) reads 0.
        A running root the pass could not measure keeps its last reading. A
        lease admitted while the pass ran is skipped. */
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

        for index in leases.indices where measuredLeaseIds.contains(leases[index].record.lease.leaseId) {
            var readingMb: Int?
            if let root = leases[index].record.root {
                readingMb = footprints.identities[root.pid] == root ? footprints.megabytes[root.pid] : 0
            } else {
                readingMb = 0
            }
            if let readingMb {
                leases[index].readingMb = readingMb
                leases[index].peakMb = max(leases[index].peakMb ?? 0, readingMb)
                if leases[index].warming {
                    leases[index].readings.append(BudgetFootprintReading(at: sample.at, mb: readingMb))
                }
            }
            if leases[index].warming {
                advanceWarmup(index: index, now: sample.at)
            }
        }

        let signals = BudgetPolicy.signals(previous: observation?.sample, current: sample)
        let current = Observation(
            cpuLatch: (observation?.cpuLatch ?? .initial).advanced(
                cpuIdlePercent: signals.cpuIdlePercent, at: sample.at),
            devServerMb: devReadings.values.reduce(0, +),
            sample: sample,
            signals: signals,
            swapLatch: (observation?.swapLatch ?? .initial).advanced(
                swapMbPerSecond: signals.swapMbPerSecond, at: sample.at))
        observation = current
        return current
    }

    /** Ends the lease's warm-up when `BudgetPolicy.warmupEnd` says so, else
        trims its readings to the opening reading plus the trailing window.
        The opening reading stays because the stability check requires the
        window to start no earlier than it. */
    private func advanceWarmup(index: Int, now: Date) {
        let lane = leases[index].lane
        let startedAt = leases[index].record.lease.startedAt
        if let end = BudgetPolicy.warmupEnd(
            lane: lane, now: now, readings: leases[index].readings, startedAt: startedAt)
        {
            leases[index].warming = false
            leases[index].warmupEnd = end
            leases[index].warmupSeconds = BudgetLogRecord.roundedSeconds(now.timeIntervalSince(startedAt))
            leases[index].readings = []
            return
        }
        let tuning = BudgetPolicy.tuning(for: lane)
        let floorMb = tuning.placeholderMb * BudgetPolicy.warmFloorPercent / 100
        let windowStart = now.addingTimeInterval(-tuning.warmupWindowSeconds)
        let readings = leases[index].readings
        let opening = readings.first { $0.mb >= floorMb }
        leases[index].readings = readings.filter { $0.at >= windowStart || $0 == opening }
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

    /** How the lease's warm-up ended, nil for a lease restored warmed (its
        warm-up happened under the previous daemon). A lease that ended while
        warming is judged on its readings as of now. */
    private func endOfWarmup(_ lease: LiveLease, at now: Date) -> (end: BudgetWarmupEnd?, seconds: Double?) {
        if let end = lease.warmupEnd { return (end, lease.warmupSeconds) }
        guard lease.warming else { return (nil, nil) }
        let end =
            BudgetPolicy.warmupEnd(
                lane: lease.lane, leaseEnded: true, now: now, readings: lease.readings,
                startedAt: lease.record.lease.startedAt) ?? .ended
        return (end, BudgetLogRecord.roundedSeconds(now.timeIntervalSince(lease.record.lease.startedAt)))
    }

    private func buildStatus(observation: Observation, headStopped: Bool?) -> BudgetStatusResult {
        let room = currentRoom(observation)
        let queueInfo = queue.enumerated().map { index, waiter in
            waiter.info(stopped: index == 0 ? headStopped : nil)
        }
        return BudgetStatusResult(
            cpuIdlePercent: observation.signals.cpuIdlePercent,
            cpuSpare: observation.cpuLatch.isSpare,
            critical: BudgetPolicy.isCritical(
                pressureLevel: observation.sample.pressureLevel,
                swapMbPerSecond: observation.signals.swapMbPerSecond),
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
            swapping: observation.swapLatch.isOn,
            thresholdMb: room.thresholdMb)
    }
}
