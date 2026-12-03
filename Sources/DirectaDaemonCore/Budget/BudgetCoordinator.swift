import DirectaKit
import Foundation

/** Outcome of `BudgetCoordinator.acquire`. `.disconnected` signals that the
    client socket closed while waiting so `ControlServer` skips sending a frame
    onto a cancelled connection rather than synthesizing an `internal-error`. */
public enum BudgetAcquireOutcome: Sendable, Equatable {
    case admitted(BudgetAcquireResult)
    case disconnected
}

/** Daemon-side machine budget governor. Owns all live leases, the FIFO wait
    queue, persisted `usablePercent` (`budget.json`), coalesced probe refreshes,
    and a zero-idle-CPU ticker that runs only while the wait queue is non-empty. */
public actor BudgetCoordinator {
    private struct LiveLease {
        let backfill: Bool
        let checkout: String
        let connectionId: UUID
        let kind: String
        let label: String
        let leaseId: String
        let memoryMb: Int
        let pid: Int
        let startedAt: Date
        let workers: Int?

        var info: BudgetLeaseInfo {
            BudgetLeaseInfo(
                backfill: backfill,
                checkout: checkout,
                kind: kind,
                label: label,
                leaseId: leaseId,
                memoryMb: memoryMb,
                pid: pid,
                startedAt: startedAt,
                workers: workers)
        }

        var scheduled: BudgetScheduledLease {
            BudgetScheduledLease(backfill: backfill, leaseId: leaseId, memoryMb: memoryMb)
        }
    }

    private struct QueuedWaiter {
        let checkout: String
        let connectionId: UUID
        let continuation: CheckedContinuation<BudgetAcquireOutcome, Never>
        let isClosed: @Sendable () -> Bool
        let kind: String
        let label: String
        var lastNotifiedAt: Date?
        let pid: Int
        let queuedAt: Date
        let requestMb: Int
        let scale: BudgetWorkerScale?
        let sendEvent: @Sendable (Data) -> Void
        let sequence: UInt64
        let waiterId: String

        var scheduled: BudgetScheduledWaiter {
            BudgetScheduledWaiter(requestMb: requestMb, scale: scale, waiterId: waiterId)
        }

        func info(stopped: Bool? = nil) -> BudgetWaiterInfo {
            BudgetWaiterInfo(
                checkout: checkout,
                kind: kind,
                label: label,
                memoryMb: requestMb,
                pid: pid,
                queuedAt: queuedAt,
                stopped: stopped,
                waiterId: waiterId)
        }
    }

    private let configFile: URL
    private let overrideMb: Int?
    private let probes: BudgetProbes

    private var cachedRss: (at: ContinuousClock.Instant, mb: Int)?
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
        overrideMb: Int? = BudgetCoordinator.environmentOverrideMb(),
        probes: BudgetProbes
    ) {
        self.configFile = configFile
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

    /** Stops the background waiter ticker and releases any pending waiters as
        disconnected. Called on daemon drain/shutdown and test teardown. */
    public func stop() {
        stopped = true
        tickerTask?.cancel()
        tickerTask = nil
        let pending = queue
        queue.removeAll()
        for waiter in pending {
            waiter.continuation.resume(returning: .disconnected)
        }
        leases.removeAll()
    }

    /** Invalidates the cached dev-server footprint after an explicit
        `server.stop` or `group.down`, then re-evaluates queued waiters. */
    public func invalidateDevServerRssCache() {
        rssGeneration &+= 1
        cachedRss = nil
        guard !stopped, !queue.isEmpty else { return }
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

        /** Ancestor-lease backstop: when any live lease exists, check whether
            an ancestor PID already holds one (e.g. a parent stripped
            `DIRECTA_BUDGET_LEASE`) before admitting or queueing. */
        if !leases.isEmpty, let narrowPid = ProcessTree.narrowed(params.pid) {
            let ancestors = await probes.ancestorPids(narrowPid)
            guard !stopped, !isClosed() else { return .disconnected }
            let ancestorSet = Set(ancestors.map(Int.init))
            if let parentLease = leases.first(where: { ancestorSet.contains($0.pid) }) {
                let snapshot = await readSnapshot()
                guard !stopped, !isClosed() else { return .disconnected }
                let budgetMb = effectiveBudgetMb(snapshot)
                return .admitted(
                    BudgetAcquireResult(
                        backfill: false,
                        budgetMb: budgetMb,
                        joinedAncestorPid: parentLease.pid,
                        leaseId: parentLease.leaseId,
                        memoryMb: 0,
                        workers: nil))
            }
        }

        let snapshot = await readSnapshot()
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
                isClosed: isClosed,
                kind: params.kind,
                label: params.label,
                lastNotifiedAt: now,
                pid: params.pid,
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
        lease is already gone; refuses attempts to release another connection's
        live lease. */
    public func release(leaseId: String, connectionId: UUID) throws {
        guard let index = leases.firstIndex(where: { $0.leaseId == leaseId }) else {
            return
        }
        guard leases[index].connectionId == connectionId else {
            throw WireError(
                code: .usage,
                message: "cannot release budget lease \(leaseId): owned by another connection")
        }
        leases.remove(at: index)
        if let snapshot = lastSnapshot, !queue.isEmpty {
            scheduleSynchronously(snapshot: snapshot)
        }
        if !queue.isEmpty {
            Task { [weak self] in
                await self?.refreshAndSchedule(notifyDueWaiters: false)
            }
        }
    }

    /** Reclaims every live lease and queued waiter bound to `connectionId`. */
    public func connectionClosed(_ connectionId: UUID) {
        let removedLeases = leases.count
        leases.removeAll { $0.connectionId == connectionId }
        let removedWaiters = queue.filter { $0.connectionId == connectionId }
        queue.removeAll { $0.connectionId == connectionId }

        for waiter in removedWaiters {
            waiter.continuation.resume(returning: .disconnected)
        }

        if queue.isEmpty {
            stopTickerIfEmpty()
            return
        }

        if let snapshot = lastSnapshot, (leases.count != removedLeases || !removedWaiters.isEmpty) {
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
        let nextPercent = BudgetPolicy.clampedUsablePercent(requested)
        let fileData = try JSONCoding.fileEncoder().encode(BudgetConfigFile(usablePercent: nextPercent))
        try AtomicFile.write(fileData, to: configFile)
        usablePercent = nextPercent

        let snapshot = await readSnapshot()
        scheduleSynchronously(snapshot: snapshot)
        return await status(using: snapshot)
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
        resumes admitted continuations without crossing any `await`. */
    private func scheduleSynchronously(snapshot: BudgetSystemSnapshot) {
        pruneClosedWaiters()
        guard !queue.isEmpty else {
            stopTickerIfEmpty()
            return
        }

        let baseMb = baseBudgetMb(snapshot)
        let budgetMb = effectiveBudgetMb(snapshot)
        let admissions = BudgetPolicy.schedule(
            leases: leases.map(\.scheduled),
            queue: queue.map(\.scheduled),
            baseBudgetMb: baseMb,
            budgetMb: budgetMb,
            cpuCount: snapshot.cpuCount,
            usablePercent: usablePercent,
            levelPercent: snapshot.levelPercent,
            freeDiskMb: snapshot.freeDiskMb)

        let now = probes.now()
        for admission in admissions {
            guard let index = queue.firstIndex(where: { $0.waiterId == admission.waiterId }) else {
                continue
            }
            let waiter = queue.remove(at: index)
            if waiter.isClosed() {
                waiter.continuation.resume(returning: .disconnected)
                continue
            }
            let leaseId = UUID().uuidString.lowercased()
            let lease = LiveLease(
                backfill: admission.backfill,
                checkout: waiter.checkout,
                connectionId: waiter.connectionId,
                kind: waiter.kind,
                label: waiter.label,
                leaseId: leaseId,
                memoryMb: admission.memoryMb,
                pid: waiter.pid,
                startedAt: now,
                workers: admission.workers)
            leases.append(lease)
            waiter.continuation.resume(
                returning: .admitted(
                    BudgetAcquireResult(
                        backfill: admission.backfill,
                        budgetMb: budgetMb,
                        leaseId: leaseId,
                        memoryMb: admission.memoryMb,
                        workers: admission.workers)))
        }

        stopTickerIfEmpty()
    }

    private func pruneClosedWaiters() {
        var index = 0
        while index < queue.count {
            if queue[index].isClosed() {
                let dead = queue.remove(at: index)
                dead.continuation.resume(returning: .disconnected)
            } else {
                index += 1
            }
        }
    }

    private func refreshAndSchedule(notifyDueWaiters: Bool) async {
        guard !queue.isEmpty else {
            stopTickerIfEmpty()
            return
        }
        let snapshot = await readSnapshot()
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
        let leasedMb = leases.reduce(0) { $0 + $1.memoryMb }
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
