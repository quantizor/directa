import Foundation

/** Lifecycle events written to `<logsDir>/daemon/budget.log`. */
public enum BudgetLogEvent: String, Codable, Equatable, Sendable {
    case abandoned
    case admitted
    case adopted
    case joinedAncestor = "joined-ancestor"
    case reclaimed
    case released
}

/** Structured reason for a reclaim or abandoned wait in `budget.log`. */
public enum BudgetLogReason: String, Codable, Equatable, Sendable {
    case daemonStop = "daemon-stop"
    case disconnect
    case holderExit = "holder-exit"
    case restorePrune = "restore-prune"
}

/** One NDJSON line in `<logsDir>/daemon/budget.log`. Carries wait/hold
    durations, memory and health readings, and queue depth so stalls and
    `--mb` sizing can be audited directly. */
public struct BudgetLogRecord: TelemetryLine, Codable, Equatable, Sendable {
    public static let fileName = "budget.log"
    public static let keepRotated = 2
    public static let maxBytes = 5 * 1024 * 1024

    public var backfill: Bool?
    public var budgetMb: Int?
    public var bypassCount: Int?
    public var checkout: String
    public var devServerRssMb: Int?
    public var event: BudgetLogEvent
    public var freeDiskMb: Int?
    public var holdSeconds: Double?
    public var joinedAncestorPid: Int?
    public var kind: String
    public var label: String
    public var leaseId: String?
    public var leasedMb: Int?
    public var levelPercent: Int?
    public var memoryMb: Int
    public var pid: Int
    public var priority: BudgetPriority?
    public var queueDepth: Int?
    public var reason: BudgetLogReason?
    public var requestMb: Int?
    public var time: Date
    public var waitSeconds: Double?
    public var workers: Int?

    public init(
        backfill: Bool? = nil,
        budgetMb: Int? = nil,
        bypassCount: Int? = nil,
        checkout: String,
        devServerRssMb: Int? = nil,
        event: BudgetLogEvent,
        freeDiskMb: Int? = nil,
        holdSeconds: Double? = nil,
        joinedAncestorPid: Int? = nil,
        kind: String,
        label: String,
        leaseId: String? = nil,
        leasedMb: Int? = nil,
        levelPercent: Int? = nil,
        memoryMb: Int,
        pid: Int,
        priority: BudgetPriority? = nil,
        queueDepth: Int? = nil,
        reason: BudgetLogReason? = nil,
        requestMb: Int? = nil,
        time: Date,
        waitSeconds: Double? = nil,
        workers: Int? = nil
    ) {
        self.backfill = backfill
        self.budgetMb = budgetMb
        self.bypassCount = bypassCount
        self.checkout = checkout
        self.devServerRssMb = devServerRssMb
        self.event = event
        self.freeDiskMb = freeDiskMb
        self.holdSeconds = holdSeconds
        self.joinedAncestorPid = joinedAncestorPid
        self.kind = kind
        self.label = label
        self.leaseId = leaseId
        self.leasedMb = leasedMb
        self.levelPercent = levelPercent
        self.memoryMb = memoryMb
        self.pid = pid
        self.priority = priority
        self.queueDepth = queueDepth
        self.reason = reason
        self.requestMb = requestMb
        self.time = time
        self.waitSeconds = waitSeconds
        self.workers = workers
    }

    /** Rounds a non-negative duration to milliseconds for clean JSON output. */
    public static func roundedSeconds(_ interval: TimeInterval) -> Double {
        max(0, (interval * 1_000).rounded() / 1_000)
    }
}
