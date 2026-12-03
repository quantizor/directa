import Foundation

/** Persisted machine budget configuration in `<dataDir>/budget.json`. Optional
    fields keep older or empty files parsing cleanly. */
public struct BudgetConfigFile: Codable, Equatable, Sendable {
    public var usablePercent: Int?

    public init(usablePercent: Int? = nil) {
        self.usablePercent = usablePercent
    }
}

/** Minimal lease view `BudgetPolicy` schedules against. */
public struct BudgetScheduledLease: Equatable, Sendable {
    public var backfill: Bool
    public var leaseId: String
    public var memoryMb: Int

    public init(backfill: Bool, leaseId: String, memoryMb: Int) {
        self.backfill = backfill
        self.leaseId = leaseId
        self.memoryMb = memoryMb
    }
}

/** Minimal queued waiter view `BudgetPolicy` schedules against. */
public struct BudgetScheduledWaiter: Equatable, Sendable {
    public var bypassCount: Int
    public var priority: BudgetPriority?
    public var requestMb: Int
    public var scale: BudgetWorkerScale?
    public var waiterId: String

    public init(
        bypassCount: Int = 0,
        priority: BudgetPriority? = nil,
        requestMb: Int,
        scale: BudgetWorkerScale? = nil,
        waiterId: String
    ) {
        self.bypassCount = bypassCount
        self.priority = priority
        self.requestMb = requestMb
        self.scale = scale
        self.waiterId = waiterId
    }
}

/** One waiter admitted by `BudgetPolicy.schedule`. */
public struct BudgetAdmission: Equatable, Sendable {
    public var backfill: Bool
    public var memoryMb: Int
    public var waiterId: String
    public var workers: Int?

    public init(backfill: Bool, memoryMb: Int, waiterId: String, workers: Int? = nil) {
        self.backfill = backfill
        self.memoryMb = memoryMb
        self.waiterId = waiterId
        self.workers = workers
    }
}

/** Output of `BudgetPolicy.schedule`: ordered admissions plus updated
    anti-starvation bypass counts for still-queued regular waiters. */
public struct BudgetScheduleResult: Equatable, Sendable {
    public var admissions: [BudgetAdmission]
    public var bypassCounts: [String: Int]

    public init(admissions: [BudgetAdmission], bypassCounts: [String: Int] = [:]) {
        self.admissions = admissions
        self.bypassCounts = bypassCounts
    }
}

/** Pure machine-wide memory/CPU budget policy, scheduling state machine, and
    human-readable formatters. All I/O and clocks stay in `DirectaDaemonCore`
    and the CLI so every invariant is exhaustively unit-testable. */
public enum BudgetPolicy {
    public static let backfillBudgetFraction = 0.25
    public static let backfillMaxMb = 4_096
    public static let budgetOverrideEnvironmentKey = "DIRECTA_BUDGET_MB"
    public static let bypassEnvironmentKeys = [leaseEnvironmentKey, "CI"]
    public static let defaultUsablePercent = 75
    public static let diskWaitBelowMb = 10 * 1_024
    public static let leaseEnvironmentKey = "DIRECTA_BUDGET_LEASE"
    public static let levelAlwaysWaitBelowPercent = 15
    public static let levelWaitBelowPercent = 30
    public static let maxFastBypasses = 4
    public static let maxMemoryMb = 1_048_576
    public static let maxUsablePercent = 95
    public static let maxWorkers = 1_024
    public static let minUsablePercent = 10
    public static let sliderStepPercent = 5
    public static let waitLineIntervalSeconds: TimeInterval = 60
    public static let waitLinePrefix = "directa budget:"
    public static let workersEnvironmentKey = "DIRECTA_BUDGET_WORKERS"

    private static let bytesPerMb = 1_048_576.0
    private static let mbPerGb = 1_024.0

    public static func clampedUsablePercent(_ percent: Int?) -> Int {
        guard let percent else { return defaultUsablePercent }
        return min(max(percent, minUsablePercent), maxUsablePercent)
    }

    public static func physicalMemoryMb(physicalMemoryBytes: UInt64) -> Int {
        max(1, Int((Double(physicalMemoryBytes) / bytesPerMb).rounded(.down)))
    }

    public static func baseBudgetMb(physicalMemoryBytes: UInt64, usablePercent: Int) -> Int {
        let fraction = Double(clampedUsablePercent(usablePercent)) / 100.0
        return max(1, Int((Double(physicalMemoryBytes) * fraction / bytesPerMb).rounded(.down)))
    }

    public static func effectiveBudgetMb(
        physicalMemoryBytes: UInt64,
        usablePercent: Int,
        devServerRssMb: Int,
        overrideMb: Int?
    ) -> Int {
        if let overrideMb, overrideMb > 0 {
            return overrideMb
        }
        let base = baseBudgetMb(physicalMemoryBytes: physicalMemoryBytes, usablePercent: usablePercent)
        return max(1, base - max(0, devServerRssMb))
    }

    public static func usableCores(cpuCount: Int, usablePercent: Int) -> Int {
        let fraction = Double(clampedUsablePercent(usablePercent)) / 100.0
        return max(1, Int((Double(max(1, cpuCount)) * fraction).rounded(.down)))
    }

    public static func backfillCapMb(budgetMb: Int) -> Int {
        min(backfillMaxMb, max(0, Int((Double(budgetMb) * backfillBudgetFraction).rounded(.down))))
    }

    /** True when a run qualifies for the fast lane: explicit `.fast`, or
        automatic (`nil`) when its requested memory fits within the small-job
        cap. Explicit `.normal` opts out regardless of size. */
    public static func isFastJob(
        requestMb: Int, priority: BudgetPriority?, budgetMb: Int
    ) -> Bool {
        switch priority {
        case .fast:
            return true
        case .normal:
            return false
        case nil:
            return requestMb <= backfillCapMb(budgetMb: budgetMb)
        }
    }

    /** Bursting above `budgetMb` requires positive proof that live free memory
        and free disk are both above their healthy floors. */
    public static func canBurst(levelPercent: Int?, freeDiskMb: Int?) -> Bool {
        guard let levelPercent, levelPercent >= levelWaitBelowPercent,
            let freeDiskMb, freeDiskMb >= diskWaitBelowMb
        else { return false }
        return true
    }

    /** Health floor gate shared by admission and wait-reason reporting. Nil
        probes disable their own floor so a failing probe never bricks runs. */
    public static func healthWaitReason(
        levelPercent: Int?, freeDiskMb: Int?, liveCount: Int
    ) -> BudgetWaitReason? {
        if let levelPercent, levelPercent < levelAlwaysWaitBelowPercent {
            return BudgetWaitReason(levelPercent: levelPercent, reason: .levelCritical)
        }
        if liveCount > 0, let levelPercent, levelPercent < levelWaitBelowPercent {
            return BudgetWaitReason(levelPercent: levelPercent, reason: .levelLow)
        }
        if liveCount > 0, let freeDiskMb, freeDiskMb < diskWaitBelowMb {
            return BudgetWaitReason(freeDiskMb: freeDiskMb, reason: .diskLow)
        }
        return nil
    }

    /** Overflow-safe worker scaling. Backfilled runs and low-memory runs stay
        at `minWorkers`; otherwise extra workers take at most half of remaining
        budget and never exceed `usableCores` or `maxWorkers`. */
    public static func grantWorkers(
        budgetMb: Int,
        cpuCount: Int,
        usablePercent: Int,
        levelPercent: Int?,
        liveMb: Int,
        memoryMb: Int,
        scale: BudgetWorkerScale,
        allowGrowth: Bool
    ) -> (memoryMb: Int, workers: Int) {
        let lowMemory = levelPercent.map { $0 < levelWaitBelowPercent } ?? false
        guard allowGrowth, scale.maxWorkers > scale.minWorkers, !lowMemory else {
            return (memoryMb: memoryMb, workers: scale.minWorkers)
        }
        let maxDelta = scale.maxWorkers - scale.minWorkers
        let coreDelta = max(0, usableCores(cpuCount: cpuCount, usablePercent: usablePercent) - scale.minWorkers)
        let roomMb = max(0, budgetMb - liveMb - memoryMb)
        let memoryDelta = scale.extraMb > 0 ? (roomMb / 2) / scale.extraMb : maxDelta
        let extra = max(0, min(maxDelta, min(coreDelta, memoryDelta)))
        return (memoryMb: memoryMb + extra * scale.extraMb, workers: scale.minWorkers + extra)
    }

    /** Fast-lane priority + pressure-gated burst scheduler with anti-starvation.
        Repeats until a pass admits nothing:
        1. Drain fast waiters already at the head of the queue (normal admission
           within `budgetMb`, or burst up to `budgetMb + smallCap` at
           `minWorkers` while memory and disk probes are healthy).
        2. When a regular waiter `H` sits at the head, admit queued fast waiters
           behind `H` at `minWorkers` (`backfill: true`) within `budgetMb` or
           the pressure-gated burst ceiling. While `H` is blocked by running
           regular work, fast jobs pass freely; once `H` is unblocked by
           regular work, each fast jump increments `H.bypassCount` until
           `maxFastBypasses`, after which `H` is protected and freezes further
           jumps so it never starves.
        3. Admit regular head waiters in FIFO order while health floors pass
           and the head fits (a lone run admits even if dev-server RSS
           temporarily pushed `budgetMb` below `baseBudgetMb`). */
    public static func schedule(
        leases: [BudgetScheduledLease],
        queue: [BudgetScheduledWaiter],
        baseBudgetMb: Int,
        budgetMb: Int,
        cpuCount: Int,
        usablePercent: Int,
        levelPercent: Int?,
        freeDiskMb: Int?
    ) -> BudgetScheduleResult {
        var liveLeases = leases
        var remaining = queue
        var admitted: [BudgetAdmission] = []
        var bypassCounts: [String: Int] = [:]

        var liveMb = liveLeases.reduce(0) { $0 + $1.memoryMb }
        var regularLiveMb = liveLeases.reduce(0) { $0 + ($1.backfill ? 0 : $1.memoryMb) }

        let smallCap = backfillCapMb(budgetMb: budgetMb)
        let burstCeilingMb = budgetMb + smallCap
        let burstAllowed = canBurst(levelPercent: levelPercent, freeDiskMb: freeDiskMb)

        func healthBlocked() -> Bool {
            healthWaitReason(
                levelPercent: levelPercent, freeDiskMb: freeDiskMb, liveCount: liveLeases.count) != nil
        }

        func admitRegular(_ waiter: BudgetScheduledWaiter, effectiveMb: Int) {
            let grantedMemoryMb: Int
            let grantedWorkers: Int?
            if let scale = waiter.scale {
                let granted = grantWorkers(
                    budgetMb: budgetMb,
                    cpuCount: cpuCount,
                    usablePercent: usablePercent,
                    levelPercent: levelPercent,
                    liveMb: liveMb,
                    memoryMb: effectiveMb,
                    scale: scale,
                    allowGrowth: true)
                grantedMemoryMb = granted.memoryMb
                grantedWorkers = granted.workers
            } else {
                grantedMemoryMb = effectiveMb
                grantedWorkers = nil
            }
            admitted.append(
                BudgetAdmission(
                    backfill: false,
                    memoryMb: grantedMemoryMb,
                    waiterId: waiter.waiterId,
                    workers: grantedWorkers))
            liveLeases.append(
                BudgetScheduledLease(backfill: false, leaseId: waiter.waiterId, memoryMb: grantedMemoryMb))
            liveMb += grantedMemoryMb
            regularLiveMb += grantedMemoryMb
        }

        func admitFastLane(_ waiter: BudgetScheduledWaiter, effectiveMb: Int) {
            let grantedWorkers = waiter.scale?.minWorkers
            admitted.append(
                BudgetAdmission(
                    backfill: true,
                    memoryMb: effectiveMb,
                    waiterId: waiter.waiterId,
                    workers: grantedWorkers))
            liveLeases.append(
                BudgetScheduledLease(backfill: true, leaseId: waiter.waiterId, memoryMb: effectiveMb))
            liveMb += effectiveMb
        }

        while !remaining.isEmpty {
            let admittedBeforePass = admitted.count

            while let head = remaining.first,
                isFastJob(requestMb: head.requestMb, priority: head.priority, budgetMb: budgetMb)
            {
                if healthBlocked() { break }
                let headMb = min(head.requestMb, baseBudgetMb)
                if liveLeases.isEmpty || (liveMb + headMb <= budgetMb) {
                    admitRegular(head, effectiveMb: headMb)
                    remaining.removeFirst()
                } else if burstAllowed, liveMb + headMb <= burstCeilingMb {
                    admitFastLane(head, effectiveMb: headMb)
                    remaining.removeFirst()
                } else {
                    break
                }
            }

            if remaining.count > 1,
                let head = remaining.first,
                !isFastJob(requestMb: head.requestMb, priority: head.priority, budgetMb: budgetMb),
                !healthBlocked()
            {
                let headMb = min(head.requestMb, baseBudgetMb)
                let headBlockedByRegular = regularLiveMb > 0 && (regularLiveMb + headMb > budgetMb)
                let headProtected = !headBlockedByRegular && head.bypassCount >= maxFastBypasses

                if !headProtected {
                    var index = 1
                    while index < remaining.count {
                        if healthBlocked() { break }
                        let candidate = remaining[index]
                        guard isFastJob(
                            requestMb: candidate.requestMb, priority: candidate.priority, budgetMb: budgetMb)
                        else {
                            index += 1
                            continue
                        }
                        let candidateMb = min(candidate.requestMb, baseBudgetMb)
                        let fitsBudget = liveLeases.isEmpty || (liveMb + candidateMb <= budgetMb)
                        let fitsBurst = burstAllowed && (liveMb + candidateMb <= burstCeilingMb)
                        if fitsBudget || fitsBurst {
                            admitFastLane(candidate, effectiveMb: candidateMb)
                            remaining.remove(at: index)
                            if !headBlockedByRegular {
                                remaining[0].bypassCount += 1
                                bypassCounts[remaining[0].waiterId] = remaining[0].bypassCount
                                if remaining[0].bypassCount >= maxFastBypasses {
                                    break
                                }
                            }
                        } else {
                            index += 1
                        }
                    }
                }
            }

            while let head = remaining.first,
                !isFastJob(requestMb: head.requestMb, priority: head.priority, budgetMb: budgetMb)
            {
                if healthBlocked() { break }
                let headMb = min(head.requestMb, baseBudgetMb)
                let fits = liveLeases.isEmpty || (liveMb + headMb <= budgetMb)
                guard fits else { break }
                admitRegular(head, effectiveMb: headMb)
                bypassCounts.removeValue(forKey: head.waiterId)
                remaining.removeFirst()
            }

            if admitted.count == admittedBeforePass {
                break
            }
        }

        return BudgetScheduleResult(admissions: admitted, bypassCounts: bypassCounts)
    }

    /** Explains why a queued waiter cannot admit right now. Priority for a
        non-head waiter: health floors first, then insufficient room, then
        waiting its turn behind the head waiter. */
    public static func waitReason(
        for waiter: BudgetScheduledWaiter,
        isHead: Bool,
        leases: [BudgetScheduledLease],
        baseBudgetMb: Int,
        budgetMb: Int,
        levelPercent: Int?,
        freeDiskMb: Int?
    ) -> BudgetWaitReason {
        if let health = healthWaitReason(
            levelPercent: levelPercent, freeDiskMb: freeDiskMb, liveCount: leases.count)
        {
            return health
        }
        let liveMb = leases.reduce(0) { $0 + $1.memoryMb }
        let effectiveMb = min(waiter.requestMb, baseBudgetMb)
        if !leases.isEmpty, liveMb + effectiveMb > budgetMb {
            return BudgetWaitReason(budgetMb: budgetMb, liveMb: liveMb, reason: .room)
        }
        return isHead
            ? BudgetWaitReason(budgetMb: budgetMb, liveMb: liveMb, reason: .room)
            : BudgetWaitReason(reason: .turn)
    }

    /** True when the caller already runs inside a lease or in CI and must
        bypass the daemon so nested commands never deadlock. */
    public static func shouldBypass(environment: [String: String]) -> Bool {
        bypassEnvironmentKeys.contains { key in
            guard let value = environment[key] else { return false }
            return !value.isEmpty
        }
    }

    /** Environment for bypass, ancestor-join, and daemon-unreachable fallback:
        preserves an inherited `DIRECTA_BUDGET_WORKERS` when set, otherwise
        exports `minWorkers` whenever worker scaling was requested. */
    public static func fallbackEnvironment(
        inherited: [String: String], scale: BudgetWorkerScale?
    ) -> [String: String] {
        guard let scale else { return inherited }
        if let existing = inherited[workersEnvironmentKey], !existing.isEmpty {
            return inherited
        }
        var env = inherited
        env[workersEnvironmentKey] = String(scale.minWorkers)
        return env
    }

    /** Environment for an admitted child command. */
    public static func leasedEnvironment(
        inherited: [String: String],
        leaseId: String,
        workers: Int?,
        scale: BudgetWorkerScale?
    ) -> [String: String] {
        var env = inherited
        env[leaseEnvironmentKey] = leaseId
        if let workers {
            env[workersEnvironmentKey] = String(workers)
        } else if let scale, (env[workersEnvironmentKey] ?? "").isEmpty {
            env[workersEnvironmentKey] = String(scale.minWorkers)
        }
        return env
    }

    public static func formatAge(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let minutes = total / 60
        let remainder = total % 60
        return minutes == 0 ? "\(total)s" : "\(minutes)m \(remainder)s"
    }

    public static func formatGb(mb: Int) -> String {
        let scaled = Int((Double(max(0, mb)) / mbPerGb * 10.0).rounded(.down))
        let whole = scaled / 10
        let tenth = scaled % 10
        return tenth == 0 ? "\(whole)" : "\(whole).\(tenth)"
    }
}

/** Renders the stderr wait line pushed to queued `directa budget run` clients. */
public enum BudgetWaitLine {
    public static func format(kind: String, label: String, event: BudgetWaitingEvent) -> String {
        let safeKind = MonitorSanitizer.sanitize(kind)
        let safeLabel = MonitorSanitizer.sanitize(label)
        let live: String
        if event.leases.isEmpty {
            live = "none"
        } else {
            live = event.leases.map { lease in
                let checkoutName = MonitorSanitizer.sanitize((lease.checkout as NSString).lastPathComponent)
                let age = BudgetPolicy.formatAge(seconds: event.now.timeIntervalSince(lease.startedAt))
                let tag = lease.backfill ? ", backfill" : ""
                return "\(MonitorSanitizer.sanitize(lease.kind)) in \(checkoutName) (age \(age), \(lease.memoryMb) MB\(tag))"
            }.joined(separator: "; ")
        }
        let headSuffix = formatHead(event.head)
        let tail: String
        if event.why.reason == .diskLow, event.registeredCheckout == true {
            tail =
                " Low disk: free space within this project (remove finished worktrees or rebuildable build/test caches, or run directa doctor --fix). This run starts by itself once free disk rises above \(BudgetPolicy.formatGb(mb: BudgetPolicy.diskWaitBelowMb)) GB."
        } else {
            tail = " Nothing to do: this run starts by itself when it can."
        }
        return "\(BudgetPolicy.waitLinePrefix) waiting to run \(safeKind) \"\(safeLabel)\" (\(event.memoryMb) MB): \(formatReason(event.why)). Live leases: \(live).\(headSuffix)\(tail)"
    }

    private static func formatReason(_ why: BudgetWaitReason) -> String {
        switch why.reason {
        case .room:
            return "\(why.liveMb ?? 0) of \(why.budgetMb ?? 0) MB are leased"
        case .levelLow:
            return "free memory is at \(why.levelPercent ?? 0)%, under the \(BudgetPolicy.levelWaitBelowPercent)% floor, while other runs hold leases"
        case .diskLow:
            let freeGb = BudgetPolicy.formatGb(mb: why.freeDiskMb ?? 0)
            let floorGb = BudgetPolicy.formatGb(mb: BudgetPolicy.diskWaitBelowMb)
            return "free disk is \(freeGb) GB, under the \(floorGb) GB floor, while other runs hold leases"
        case .levelCritical:
            return "free memory is at \(why.levelPercent ?? 0)%, under the \(BudgetPolicy.levelAlwaysWaitBelowPercent)% floor, so every run waits, a lone run too"
        case .turn:
            return "another run is first in line"
        }
    }

    private static func formatHead(_ head: BudgetWaiterInfo?) -> String {
        guard let head else { return "" }
        let safeKind = MonitorSanitizer.sanitize(head.kind)
        let safeLabel = MonitorSanitizer.sanitize(head.label)
        let isStopped = head.stopped == true
        let stoppedTag = isStopped ? ", stopped" : ""
        let advice = isStopped
            ? " A stopped run holds the line: resume it with fg or end it with kill \(head.pid) then kill -CONT \(head.pid)."
            : ""
        return " First in line: \(safeKind) \"\(safeLabel)\" (pid \(head.pid), \(head.memoryMb) MB\(stoppedTag)).\(advice)"
    }
}

/** Human-readable renderer for `directa budget status` and `directa budget set`. */
public enum BudgetStatusFormatter {
    public static func format(_ status: BudgetStatusResult, now: Date = Date()) -> String {
        var lines: [String] = []
        let sourceNote: String
        if let overrideMb = status.budgetOverrideMb {
            sourceNote = "override \(overrideMb) MB"
        } else {
            sourceNote = "\(status.usablePercent)% of \(BudgetPolicy.formatGb(mb: status.physicalMemoryMb)) GB RAM - \(status.devServerRssMb) MB dev servers"
        }
        lines.append("Budget: \(status.budgetMb) MB (\(sourceNote))")
        lines.append("Usage:  \(status.leasedMb) MB leased, \(status.freeMb) MB free · \(status.usableCores) usable cores")

        var healthParts: [String] = []
        if let level = status.levelPercent {
            healthParts.append("memory level \(level)%")
        } else {
            healthParts.append("memory level unreadable")
        }
        if let disk = status.freeDiskMb {
            let lowNote =
                disk < BudgetPolicy.diskWaitBelowMb
                ? " (low: prune finished worktrees/caches in this project or run directa doctor --fix)"
                : ""
            healthParts.append("free disk \(BudgetPolicy.formatGb(mb: disk)) GB\(lowNote)")
        } else {
            healthParts.append("free disk unreadable")
        }
        lines.append("Health: \(healthParts.joined(separator: " · "))")

        if status.leases.isEmpty {
            lines.append("Leases: none")
        } else {
            lines.append("Leases (\(status.leases.count)):")
            for lease in status.leases {
                let checkout = MonitorSanitizer.sanitize((lease.checkout as NSString).lastPathComponent)
                let age = BudgetPolicy.formatAge(seconds: now.timeIntervalSince(lease.startedAt))
                let workersPart = lease.workers.map { ", \($0)w" } ?? ""
                let backfillPart = lease.backfill ? " [backfill]" : ""
                lines.append(
                    "  \(MonitorSanitizer.sanitize(lease.kind)) \"\(MonitorSanitizer.sanitize(lease.label))\" · \(checkout) · pid \(lease.pid) · age \(age) · \(lease.memoryMb) MB\(workersPart)\(backfillPart)"
                )
            }
        }

        if status.queue.isEmpty {
            lines.append("Queue:  empty")
        } else {
            lines.append("Queue (\(status.queue.count)):")
            for (index, waiter) in status.queue.enumerated() {
                let checkout = MonitorSanitizer.sanitize((waiter.checkout as NSString).lastPathComponent)
                let age = BudgetPolicy.formatAge(seconds: now.timeIntervalSince(waiter.queuedAt))
                let priorityPart = waiter.priority.map { " [\($0.rawValue)]" } ?? ""
                let stoppedPart = waiter.stopped == true ? " [stopped]" : ""
                lines.append(
                    "  #\(index + 1) \(MonitorSanitizer.sanitize(waiter.kind)) \"\(MonitorSanitizer.sanitize(waiter.label))\" · \(checkout) · pid \(waiter.pid) · waiting \(age) · \(waiter.memoryMb) MB\(priorityPart)\(stoppedPart)"
                )
            }
        }

        return lines.joined(separator: "\n")
    }
}
