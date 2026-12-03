import DirectaKit
import Dispatch
import Foundation

/** One row of `budget-leases.json`: the lease as `budget status` reports it,
    plus the identity of the process whose life bounds it once no socket does.
    `holder` is nil when that identity could not be recorded at admission, and
    the next daemon drops such a row rather than guess. */
public struct PersistedBudgetLease: Codable, Equatable, Sendable {
    public var holder: ProcessIdentity?
    public var lease: BudgetLeaseInfo

    public init(holder: ProcessIdentity?, lease: BudgetLeaseInfo) {
        self.holder = holder
        self.lease = lease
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

/** Daemon-side machine budget governor. Owns all live leases, the FIFO wait
    queue, persisted `usablePercent` (`budget.json`), the persisted lease table
    (`budget-leases.json`), coalesced probe refreshes, and a zero-idle-CPU
    ticker that runs only while the wait queue is non-empty. */
public actor BudgetCoordinator {
    private struct LiveLease {
        /** nil for a lease restored from the file: no socket owns it until its
            holder re-acquires, and its holder's exit reclaims it. */
        var connectionId: UUID?
        let record: PersistedBudgetLease

        var info: BudgetLeaseInfo { record.lease }

        var scheduled: BudgetScheduledLease {
            BudgetScheduledLease(backfill: info.backfill, leaseId: info.leaseId, memoryMb: info.memoryMb)
        }
    }

    private struct QueuedWaiter {
        var bypassCount: Int
        let checkout: String
        let connectionId: UUID
        let continuation: CheckedContinuation<BudgetAcquireOutcome, Never>
        let holderPid: Int
        let isClosed: @Sendable () -> Bool
        let kind: String
        let label: String
        var lastNotifiedAt: Date?
        let pid: Int
        let priority: BudgetPriority?
        let queuedAt: Date
        let requestMb: Int
        let scale: BudgetWorkerScale?
        let sendEvent: @Sendable (Data) -> Void
        let sequence: UInt64
        let waiterId: String

        var scheduled: BudgetScheduledWaiter {
            BudgetScheduledWaiter(
                bypassCount: bypassCount,
                priority: priority,
                requestMb: requestMb,
                scale: scale,
                waiterId: waiterId)
        }

        func info(stopped: Bool? = nil) -> BudgetWaiterInfo {
            BudgetWaiterInfo(
                checkout: checkout,
                kind: kind,
                label: label,
                memoryMb: requestMb,
                pid: pid,
                priority: priority,
                queuedAt: queuedAt,
                stopped: stopped,
                waiterId: waiterId)
        }
    }

    private let configFile: URL
    private let leasesFile: URL
    private let log: TelemetryLog?
    private let overrideMb: Int?
    private let probes: BudgetProbes
    private let watchQueue = DispatchQueue(label: "dev.quantizor.directa.budget.holder")

    private var cachedRss: (at: ContinuousClock.Instant, mb: Int)?
    /** Keyed by lease id, one per restored lease that no connection owns yet.
        Not `ExitWatcher.shared`, whose slots are keyed by pid and shared with
        the supervisors. */
    private var holderWatches: [String: any DispatchSourceProcess] = [:]
    private var inFlightProbe: (generation: UInt64, task: Task<BudgetSystemSnapshot, Never>)?
    private var lastSnapshot: BudgetSystemSnapshot?
    private var leases: [LiveLease] = []
    private var nextSequence: UInt64 = 0
    private var queue: [QueuedWaiter] = []
    private var rssGeneration: UInt64 = 0
    private var stopped = false
    private var tickerTask: Task<Void, Never>?
    private var usablePercent: Int
    private var warnedDiskUnreadable = false
    private var warnedMemoryUnreadable = false

    public init(
        configFile: URL,
        leasesFile: URL,
        log: TelemetryLog? = nil,
        overrideMb: Int? = BudgetCoordinator.environmentOverrideMb(),
        probes: BudgetProbes
    ) {
        self.configFile = configFile
        self.leasesFile = leasesFile
        self.log = log
        self.overrideMb = overrideMb.flatMap { $0 > 0 ? $0 : nil }
        self.probes = probes
        let saved = AtomicFile.loadDefensively(BudgetConfigFile.self, from: configFile)
        self.usablePercent = BudgetPolicy.clampedUsablePercent(saved?.usablePercent)
    }

    public static func environmentOverrideMb(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int? {
        guard let raw = environment[BudgetPolicy.budgetOverrideEnvironmentKey],
            let value = Int(raw), value > 0
        else { return nil }
        return value
    }

    /** Seals the coordinator: stops the background waiter ticker and the
        holder watches, and releases any pending waiters as disconnected (their
        clients requeue on the next daemon). Every mutation after this is a
        no-op, so the connection teardown that follows a drain or handoff never
        rewrites `budget-leases.json`, which keeps the table the next daemon
        restores. Called on daemon drain/shutdown/handoff and test teardown. */
    public func stop() {
        stopped = true
        tickerTask?.cancel()
        tickerTask = nil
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
        skipped. */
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

        var dropped: [BudgetLeaseInfo] = []
        for record in loaded.leases {
            let leaseId = record.lease.leaseId
            if leases.contains(where: { $0.info.leaseId == leaseId }) {
                continue
            }
            guard let holder = record.holder, isRecordableHolder(Int(holder.pid)),
                probes.processIdentity(holder.pid) == holder
            else {
                dropped.append(record.lease)
                continue
            }
            leases.append(LiveLease(connectionId: nil, record: record))
            armHolderWatch(leaseId: leaseId, pid: holder.pid)

            /** The holder can exit between the identity read and the watch
                arming, and a process source armed on a pid that already exited
                never fires; a second read after arming closes that window. */
            if probes.processIdentity(holder.pid) == holder {
                continue
            }
            holderWatches.removeValue(forKey: leaseId)?.cancel()
            leases.removeAll { $0.info.leaseId == leaseId }
            dropped.append(record.lease)
        }

        if !dropped.isEmpty {
            persistLeases()
            let now = probes.now()
            for info in dropped {
                logLeaseEnded(info, event: .reclaimed, holdSeconds: nil, reason: .restorePrune, at: now)
            }
        }
    }

    /** Invalidates the cached dev-server footprint after an explicit
        `server.stop` or `group.down`, then re-evaluates queued waiters. */
    public func invalidateDevServerRssCache() {
        guard !stopped else { return }
        rssGeneration &+= 1
        cachedRss = nil
        guard !queue.isEmpty else { return }
        Task { [weak self] in
            await self?.refreshAndSchedule(notifyDueWaiters: false)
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
        let effectiveHolderPid = params.holderPid ?? params.pid

        if let adopted = await adoptRestoredLease(
            holderPid: effectiveHolderPid, connectionId: connectionId, isClosed: isClosed)
        {
            return adopted
        }

        /** Ancestor-lease backstop: when any live lease exists, check whether
            an ancestor PID already holds one (e.g. a parent stripped
            `DIRECTA_BUDGET_LEASE`) before admitting or queueing. */
        var preloadedSnapshot: BudgetSystemSnapshot?
        if !leases.isEmpty, let narrowPid = ProcessTree.narrowed(params.pid) {
            let ancestors = await probes.ancestorPids(narrowPid)
            guard !stopped, !isClosed() else { return .disconnected }
            let ancestorSet = Set(ancestors.map(Int.init))
            if leases.contains(where: { ancestorSet.contains($0.info.pid) }) {
                let snapshot = await readSnapshot()
                guard !stopped, !isClosed() else { return .disconnected }
                if let parentLease = leases.first(where: { ancestorSet.contains($0.info.pid) }) {
                    let budgetMb = effectiveBudgetMb(snapshot)
                    log?.append(
                        BudgetLogRecord(
                            budgetMb: budgetMb,
                            checkout: canonicalCheckout,
                            devServerRssMb: snapshot.devServerRssMb,
                            event: .joinedAncestor,
                            freeDiskMb: snapshot.freeDiskMb,
                            joinedAncestorPid: parentLease.info.pid,
                            kind: params.kind,
                            label: params.label,
                            leaseId: parentLease.info.leaseId,
                            leasedMb: currentLeasedMb(),
                            levelPercent: snapshot.levelPercent,
                            memoryMb: 0,
                            pid: params.pid,
                            priority: params.priority,
                            queueDepth: queue.count,
                            requestMb: params.memoryMb,
                            time: probes.now()))
                    return .admitted(
                        BudgetAcquireResult(
                            backfill: false,
                            budgetMb: budgetMb,
                            joinedAncestorPid: parentLease.info.pid,
                            leaseId: parentLease.info.leaseId,
                            memoryMb: 0,
                            workers: nil))
                }
                preloadedSnapshot = snapshot
            }
        }

        let snapshot: BudgetSystemSnapshot
        if let preloadedSnapshot {
            snapshot = preloadedSnapshot
        } else {
            snapshot = await readSnapshot()
            guard !stopped, !isClosed() else { return .disconnected }
        }

        let now = probes.now()
        return await withCheckedContinuation { continuation in
            guard !stopped, !isClosed() else {
                continuation.resume(returning: .disconnected)
                return
            }
            let waiter = QueuedWaiter(
                bypassCount: 0,
                checkout: canonicalCheckout,
                connectionId: connectionId,
                continuation: continuation,
                holderPid: effectiveHolderPid,
                isClosed: isClosed,
                kind: params.kind,
                label: params.label,
                lastNotifiedAt: now,
                pid: params.pid,
                priority: params.priority,
                queuedAt: now,
                requestMb: params.memoryMb,
                scale: params.scale,
                sendEvent: sendEvent,
                sequence: arrivalSequence,
                waiterId: waiterId)

            insertWaiterInOrder(waiter)
            scheduleSynchronously(snapshot: snapshot)

            if queue.contains(where: { $0.waiterId == waiterId }) {
                ensureTickerRunning()
                Task { [weak self] in
                    await self?.notifyWaiter(waiterId: waiterId, snapshot: snapshot)
                }
            }
        }
    }

    /** Releases `leaseId` if owned by `connectionId`. Idempotent when the
        lease is already gone, and a no-op for a restored lease no connection
        owns (its holder's exit reclaims it); refuses attempts to release
        another connection's live lease. */
    public func release(leaseId: String, connectionId: UUID) throws {
        guard !stopped, let index = leases.firstIndex(where: { $0.info.leaseId == leaseId }) else {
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
        logLeaseEnded(removed.info, event: .released, reason: nil, at: probes.now())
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
                logLeaseEnded(lease.info, event: .reclaimed, reason: .disconnect, at: now)
            }
        }

        if queue.isEmpty {
            stopTickerIfEmpty()
            return
        }

        if let snapshot = lastSnapshot, (!removedLeases.isEmpty || !removedWaiters.isEmpty) {
            scheduleSynchronously(snapshot: snapshot)
        }
        if !queue.isEmpty {
            Task { [weak self] in
                await self?.refreshAndSchedule(notifyDueWaiters: false)
            }
        }
    }

    /** Returns current machine budget capacity, health, live leases, and wait
        queue (checking whether the head waiter is stopped). */
    public func status() async -> BudgetStatusResult {
        let snapshot = await readSnapshot()
        return await status(using: snapshot)
    }

    /** Persists a new `usablePercent` (or resets to default 75% when nil),
        immediately re-runs the scheduler, and returns the updated status. */
    public func configure(usablePercent requested: Int?) async throws -> BudgetStatusResult {
        let params = BudgetConfigureParams(usablePercent: requested)
        if let error = params.refusal() {
            throw error
        }
        guard !stopped else {
            throw WireError(
                code: .daemonStarting,
                hint: requested.map { "run: directa budget set --percent \($0)" } ?? "run: directa budget set --reset",
                message: "the daemon is shutting down, so the machine budget was not changed")
        }
        let nextPercent = BudgetPolicy.clampedUsablePercent(requested)
        let fileData = try JSONCoding.fileEncoder().encode(BudgetConfigFile(usablePercent: nextPercent))
        try AtomicFile.write(fileData, to: configFile)
        usablePercent = nextPercent

        let snapshot = await readSnapshot()
        scheduleSynchronously(snapshot: snapshot)
        return await status(using: snapshot)
    }

    /** A retried acquire from the holder of a restored lease takes that lease
        over instead of charging the budget twice: the previous daemon
        persisted the admission and then died before its answer reached the
        client, which reconnected and asked again. */
    private func adoptRestoredLease(
        holderPid: Int,
        connectionId: UUID,
        isClosed: @Sendable () -> Bool
    ) async -> BudgetAcquireOutcome? {
        guard leases.contains(where: { $0.connectionId == nil }),
            let identity = recordableHolderIdentity(holderPid),
            leases.contains(where: { $0.connectionId == nil && $0.record.holder == identity })
        else { return nil }
        let snapshot = await readSnapshot()
        guard !stopped, !isClosed() else { return .disconnected }
        guard
            let index = leases.firstIndex(where: {
                $0.connectionId == nil && $0.record.holder == identity
            })
        else { return nil }
        leases[index].connectionId = connectionId
        let info = leases[index].info
        holderWatches.removeValue(forKey: info.leaseId)?.cancel()
        persistLeases()
        let budgetMb = effectiveBudgetMb(snapshot)
        log?.append(
            BudgetLogRecord(
                backfill: info.backfill,
                budgetMb: budgetMb,
                checkout: info.checkout,
                devServerRssMb: snapshot.devServerRssMb,
                event: .adopted,
                freeDiskMb: snapshot.freeDiskMb,
                kind: info.kind,
                label: info.label,
                leaseId: info.leaseId,
                leasedMb: currentLeasedMb(),
                levelPercent: snapshot.levelPercent,
                memoryMb: info.memoryMb,
                pid: info.pid,
                queueDepth: queue.count,
                time: probes.now(),
                workers: info.workers))
        return .admitted(
            BudgetAcquireResult(
                backfill: info.backfill,
                budgetMb: budgetMb,
                leaseId: info.leaseId,
                memoryMb: info.memoryMb,
                workers: info.workers))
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
            let index = leases.firstIndex(where: { $0.info.leaseId == leaseId && $0.connectionId == nil })
        else { return }
        let removed = leases.remove(at: index)
        persistLeases()
        logLeaseEnded(removed.info, event: .reclaimed, reason: .holderExit, at: probes.now())
        rescheduleAfterReclaim()
    }

    private func rescheduleAfterReclaim() {
        if queue.isEmpty {
            stopTickerIfEmpty()
            return
        }
        if let snapshot = lastSnapshot {
            scheduleSynchronously(snapshot: snapshot)
        }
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

    private func status(using snapshot: BudgetSystemSnapshot) async -> BudgetStatusResult {
        let checked = await checkHeadStopped()
        let headStopped: Bool?
        if let head = queue.first {
            headStopped = (head.waiterId == checked.waiterId) ? checked.stopped : false
        } else {
            headStopped = nil
        }
        return buildStatus(snapshot: snapshot, headStopped: headStopped)
    }

    // MARK: - Scheduling & notifications

    private func insertWaiterInOrder(_ waiter: QueuedWaiter) {
        if let index = queue.firstIndex(where: { $0.sequence > waiter.sequence }) {
            queue.insert(waiter, at: index)
        } else {
            queue.append(waiter)
        }
    }

    /** Strictly synchronous scheduling pass: prunes closed waiters, computes
        admissions via `BudgetPolicy.schedule`, mutates `leases`/`queue`, and
        resumes admitted continuations without crossing any `await`. The table
        is persisted before any admitted client is answered, so a lease a
        client holds is always on disk for the next daemon. */
    private func scheduleSynchronously(snapshot: BudgetSystemSnapshot) {
        guard !stopped else { return }
        pruneClosedWaiters()
        guard !queue.isEmpty else {
            stopTickerIfEmpty()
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
            let baseMb = baseBudgetMb(snapshot)
            let budgetMb = effectiveBudgetMb(snapshot)
            let scheduleResult = BudgetPolicy.schedule(
                leases: leases.map(\.scheduled),
                queue: queue.map(\.scheduled),
                baseBudgetMb: baseMb,
                budgetMb: budgetMb,
                cpuCount: snapshot.cpuCount,
                usablePercent: usablePercent,
                levelPercent: snapshot.levelPercent,
                freeDiskMb: snapshot.freeDiskMb)

            for (waiterId, count) in scheduleResult.bypassCounts {
                if let index = queue.firstIndex(where: { $0.waiterId == waiterId }) {
                    queue[index].bypassCount = count
                }
            }

            skippedClosed = false
            for admission in scheduleResult.admissions {
                guard let index = queue.firstIndex(where: { $0.waiterId == admission.waiterId }) else {
                    continue
                }
                let waiter = queue.remove(at: index)
                if waiter.isClosed() {
                    stagedLogs.append(abandonedRecord(waiter, reason: .disconnect, snapshot: snapshot, at: now))
                    waiter.continuation.resume(returning: .disconnected)
                    skippedClosed = true
                    continue
                }
                let leaseId = UUID().uuidString.lowercased()
                let info = BudgetLeaseInfo(
                    backfill: admission.backfill,
                    checkout: waiter.checkout,
                    kind: waiter.kind,
                    label: waiter.label,
                    leaseId: leaseId,
                    memoryMb: admission.memoryMb,
                    pid: waiter.pid,
                    startedAt: now,
                    workers: admission.workers)
                leases.append(
                    LiveLease(
                        connectionId: waiter.connectionId,
                        record: PersistedBudgetLease(
                            holder: recordableHolderIdentity(waiter.holderPid), lease: info)))
                stagedLogs.append(
                    BudgetLogRecord(
                        backfill: admission.backfill,
                        budgetMb: budgetMb,
                        bypassCount: waiter.bypassCount > 0 ? waiter.bypassCount : nil,
                        checkout: waiter.checkout,
                        devServerRssMb: snapshot.devServerRssMb,
                        event: .admitted,
                        freeDiskMb: snapshot.freeDiskMb,
                        kind: waiter.kind,
                        label: waiter.label,
                        leaseId: leaseId,
                        leasedMb: currentLeasedMb(),
                        levelPercent: snapshot.levelPercent,
                        memoryMb: admission.memoryMb,
                        pid: waiter.pid,
                        priority: waiter.priority,
                        queueDepth: queue.count,
                        requestMb: waiter.requestMb != admission.memoryMb ? waiter.requestMb : nil,
                        time: now,
                        waitSeconds: BudgetLogRecord.roundedSeconds(now.timeIntervalSince(waiter.queuedAt)),
                        workers: admission.workers))
                granted.append(
                    (
                        waiter.continuation,
                        BudgetAcquireResult(
                            backfill: admission.backfill,
                            budgetMb: budgetMb,
                            leaseId: leaseId,
                            memoryMb: admission.memoryMb,
                            workers: admission.workers)
                    ))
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
        for grant in granted {
            grant.continuation.resume(returning: .admitted(grant.result))
        }

        stopTickerIfEmpty()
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

    private func refreshAndSchedule(notifyDueWaiters: Bool) async {
        guard !stopped, !queue.isEmpty else {
            stopTickerIfEmpty()
            return
        }
        let snapshot = await readSnapshot()
        guard !stopped else { return }
        scheduleSynchronously(snapshot: snapshot)
        guard notifyDueWaiters, !queue.isEmpty else { return }

        let now = probes.now()
        let dueIds = queue.compactMap { waiter -> String? in
            guard let last = waiter.lastNotifiedAt else { return waiter.waiterId }
            return now.timeIntervalSince(last) >= probes.waitLineInterval ? waiter.waiterId : nil
        }
        guard !dueIds.isEmpty else { return }

        let checkedHead = await checkHeadStopped()
        let diskLow = snapshot.freeDiskMb.map { $0 < BudgetPolicy.diskWaitBelowMb } ?? false
        var registeredById: [String: Bool] = [:]
        if diskLow {
            for id in dueIds {
                if let waiter = queue.first(where: { $0.waiterId == id }) {
                    registeredById[id] = await probes.isRegisteredProject(waiter.checkout)
                }
            }
        }
        for id in dueIds {
            sendWaitingEvent(
                waiterId: id,
                snapshot: snapshot,
                checkedHead: checkedHead,
                registeredCheckout: registeredById[id] == true)
        }
    }

    private func notifyWaiter(waiterId: String, snapshot: BudgetSystemSnapshot) async {
        guard let waiter = queue.first(where: { $0.waiterId == waiterId }) else { return }
        let checkedHead = await checkHeadStopped()
        let diskLow = snapshot.freeDiskMb.map { $0 < BudgetPolicy.diskWaitBelowMb } ?? false
        let registered = diskLow ? await probes.isRegisteredProject(waiter.checkout) : false
        sendWaitingEvent(
            waiterId: waiterId,
            snapshot: snapshot,
            checkedHead: checkedHead,
            registeredCheckout: registered)
    }

    private func checkHeadStopped() async -> (waiterId: String?, stopped: Bool) {
        guard let head = queue.first, let pid = ProcessTree.narrowed(head.pid) else {
            return (nil, false)
        }
        let headId = head.waiterId
        let isStopped = await probes.isProcessStopped(pid)
        return (headId, isStopped)
    }

    private func sendWaitingEvent(
        waiterId: String,
        snapshot: BudgetSystemSnapshot,
        checkedHead: (waiterId: String?, stopped: Bool),
        registeredCheckout: Bool
    ) {
        guard let index = queue.firstIndex(where: { $0.waiterId == waiterId }) else { return }
        if queue[index].isClosed() {
            let dead = queue.remove(at: index)
            logAbandoned(dead, reason: .disconnect, at: probes.now())
            dead.continuation.resume(returning: .disconnected)
            stopTickerIfEmpty()
            return
        }

        let isHead = index == 0
        let waiter = queue[index]
        let baseMb = baseBudgetMb(snapshot)
        let budgetMb = effectiveBudgetMb(snapshot)
        let why = BudgetPolicy.waitReason(
            for: waiter.scheduled,
            isHead: isHead,
            leases: leases.map(\.scheduled),
            baseBudgetMb: baseMb,
            budgetMb: budgetMb,
            levelPercent: snapshot.levelPercent,
            freeDiskMb: snapshot.freeDiskMb)

        let headInfo: BudgetWaiterInfo? =
            isHead
            ? nil
            : queue.first.map { head in
                let isStopped = (head.waiterId == checkedHead.waiterId) ? checkedHead.stopped : false
                return head.info(stopped: isStopped)
            }
        let now = probes.now()
        let event = BudgetWaitingEvent(
            head: headInfo,
            leases: leases.map(\.info),
            memoryMb: min(waiter.requestMb, baseMb),
            now: now,
            registeredCheckout: (why.reason == .diskLow && registeredCheckout) ? true : nil,
            why: why)

        queue[index].lastNotifiedAt = now
        if let frame = try? NDJSON.encodeLine(WireEvent(event: BudgetWireEvent.waiting, params: event)) {
            waiter.sendEvent(frame)
        }
    }

    // MARK: - Ticker & coalesced probes

    private func ensureTickerRunning() {
        guard !stopped, tickerTask == nil, !queue.isEmpty else { return }
        let interval = probes.tickerInterval
        tickerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { break }
                await self.refreshAndSchedule(notifyDueWaiters: true)
            }
        }
    }

    private func stopTickerIfEmpty() {
        guard queue.isEmpty else { return }
        tickerTask?.cancel()
        tickerTask = nil
    }

    private func readSnapshot() async -> BudgetSystemSnapshot {
        let startGeneration = rssGeneration
        if let inFlight = inFlightProbe, inFlight.generation == startGeneration {
            return await inFlight.task.value
        }
        let cachedRssValue: Int?
        if let cached = cachedRss, cached.at.duration(to: .now) < probes.rssCacheTTL {
            cachedRssValue = cached.mb
        } else {
            cachedRssValue = nil
        }
        let probes = self.probes
        let task = Task<BudgetSystemSnapshot, Never> {
            async let level = probes.memoryStatusLevel()
            async let disk = probes.freeDiskMb()
            let rss: Int
            if let cachedRssValue {
                rss = cachedRssValue
            } else {
                rss = await probes.devServerFootprintMb()
            }
            return BudgetSystemSnapshot(
                cpuCount: probes.cpuCount(),
                devServerRssMb: rss,
                freeDiskMb: await disk,
                levelPercent: await level,
                physicalMemoryBytes: probes.physicalMemoryBytes())
        }
        inFlightProbe = (generation: startGeneration, task: task)
        let snapshot = await task.value
        if inFlightProbe?.generation == startGeneration {
            inFlightProbe = nil
        }
        if cachedRssValue == nil, rssGeneration == startGeneration {
            cachedRss = (at: .now, mb: snapshot.devServerRssMb)
        }
        if snapshot.levelPercent == nil, !warnedMemoryUnreadable {
            warnedMemoryUnreadable = true
            DirectaLog.daemon.error("budget: could not read kern.memorystatus_level; memory floor disabled")
        }
        if snapshot.freeDiskMb == nil, !warnedDiskUnreadable {
            warnedDiskUnreadable = true
            DirectaLog.daemon.error("budget: could not read free disk space; disk floor disabled")
        }
        lastSnapshot = snapshot
        return snapshot
    }

    private func currentLeasedMb() -> Int {
        leases.reduce(0) { $0 + $1.info.memoryMb }
    }

    private func abandonedRecord(
        _ waiter: QueuedWaiter,
        reason: BudgetLogReason,
        snapshot: BudgetSystemSnapshot?,
        at now: Date
    ) -> BudgetLogRecord {
        BudgetLogRecord(
            budgetMb: snapshot.map { effectiveBudgetMb($0) },
            bypassCount: waiter.bypassCount > 0 ? waiter.bypassCount : nil,
            checkout: waiter.checkout,
            devServerRssMb: snapshot?.devServerRssMb,
            event: .abandoned,
            freeDiskMb: snapshot?.freeDiskMb,
            kind: waiter.kind,
            label: waiter.label,
            leasedMb: currentLeasedMb(),
            levelPercent: snapshot?.levelPercent,
            memoryMb: waiter.requestMb,
            pid: waiter.pid,
            priority: waiter.priority,
            queueDepth: queue.count,
            reason: reason,
            time: now,
            waitSeconds: BudgetLogRecord.roundedSeconds(now.timeIntervalSince(waiter.queuedAt)))
    }

    private func logAbandoned(_ waiter: QueuedWaiter, reason: BudgetLogReason, at now: Date) {
        log?.append(abandonedRecord(waiter, reason: reason, snapshot: lastSnapshot, at: now))
    }

    private func logLeaseEnded(
        _ info: BudgetLeaseInfo,
        event: BudgetLogEvent,
        holdSeconds: Double? = nil,
        reason: BudgetLogReason?,
        at now: Date
    ) {
        let resolvedHold: Double?
        if let holdSeconds {
            resolvedHold = holdSeconds
        } else if reason == .restorePrune {
            resolvedHold = nil
        } else {
            resolvedHold = BudgetLogRecord.roundedSeconds(now.timeIntervalSince(info.startedAt))
        }
        log?.append(
            BudgetLogRecord(
                backfill: info.backfill,
                checkout: info.checkout,
                event: event,
                holdSeconds: resolvedHold,
                kind: info.kind,
                label: info.label,
                leaseId: info.leaseId,
                leasedMb: currentLeasedMb(),
                memoryMb: info.memoryMb,
                pid: info.pid,
                queueDepth: queue.count,
                reason: reason,
                time: now,
                workers: info.workers))
    }

    private func baseBudgetMb(_ snapshot: BudgetSystemSnapshot) -> Int {
        if let overrideMb {
            return overrideMb
        }
        return BudgetPolicy.baseBudgetMb(
            physicalMemoryBytes: snapshot.physicalMemoryBytes, usablePercent: usablePercent)
    }

    private func effectiveBudgetMb(_ snapshot: BudgetSystemSnapshot) -> Int {
        BudgetPolicy.effectiveBudgetMb(
            physicalMemoryBytes: snapshot.physicalMemoryBytes,
            usablePercent: usablePercent,
            devServerRssMb: snapshot.devServerRssMb,
            overrideMb: overrideMb)
    }

    private func buildStatus(
        snapshot: BudgetSystemSnapshot, headStopped: Bool?
    ) -> BudgetStatusResult {
        let budgetMb = effectiveBudgetMb(snapshot)
        let leasedMb = leases.reduce(0) { $0 + $1.info.memoryMb }
        let queueInfo = queue.enumerated().map { index, waiter in
            waiter.info(stopped: index == 0 ? headStopped : nil)
        }
        return BudgetStatusResult(
            budgetMb: budgetMb,
            budgetOverrideMb: overrideMb,
            devServerRssMb: snapshot.devServerRssMb,
            freeDiskMb: snapshot.freeDiskMb,
            freeMb: max(0, budgetMb - leasedMb),
            leasedMb: leasedMb,
            leases: leases.map(\.info),
            levelPercent: snapshot.levelPercent,
            physicalMemoryMb: BudgetPolicy.physicalMemoryMb(
                physicalMemoryBytes: snapshot.physicalMemoryBytes),
            queue: queueInfo,
            usableCores: BudgetPolicy.usableCores(
                cpuCount: snapshot.cpuCount, usablePercent: usablePercent),
            usablePercent: usablePercent)
    }
}
