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

/** How a lease's warm-up ended: readings held steady (`stable`), the lane's
    warm-up cap passed first (`capped`), or the lease ended while warming
    (`ended`). */
public enum BudgetWarmupEnd: String, Codable, Equatable, Sendable {
    case capped
    case ended
    case stable
}

/** One NDJSON line in `<logsDir>/daemon/budget.log`. Carries wait and hold
    durations, the machine sample's readings, and queue depth so stalls and
    lane tuning can be audited directly. A reading the sample lacks is absent,
    never zero. */
public struct BudgetLogRecord: TelemetryLine, Codable, Equatable, Sendable {
    public static let fileName = "budget.log"
    public static let keepRotated = 2
    public static let maxBytes = 5 * 1024 * 1024

    public var checkout: String
    public var cpuIdlePercent: Double?
    public var critical: Bool?
    public var event: BudgetLogEvent
    public var freeDiskMb: Int?
    public var governedMb: Int?
    public var headroomMb: Int?
    public var holdSeconds: Double?
    public var joinedAncestorPid: Int?
    public var kind: String
    public var label: String
    public var lane: BudgetLane
    public var leaseId: String?
    public var occupiedMb: Int?
    public var peakMb: Int?
    public var pid: Int
    public var pressureLevel: Int?
    public var queueDepth: Int?
    public var reason: BudgetLogReason?
    public var roomMb: Int?
    public var swapMbPerSecond: Double?
    public var swapping: Bool?
    public var time: Date
    public var waitReason: BudgetWaitReason?
    public var waitSeconds: Double?
    public var warmupEnd: BudgetWarmupEnd?
    public var warmupSeconds: Double?

    public init(
        checkout: String,
        cpuIdlePercent: Double? = nil,
        critical: Bool? = nil,
        event: BudgetLogEvent,
        freeDiskMb: Int? = nil,
        governedMb: Int? = nil,
        headroomMb: Int? = nil,
        holdSeconds: Double? = nil,
        joinedAncestorPid: Int? = nil,
        kind: String,
        label: String,
        lane: BudgetLane,
        leaseId: String? = nil,
        occupiedMb: Int? = nil,
        peakMb: Int? = nil,
        pid: Int,
        pressureLevel: Int? = nil,
        queueDepth: Int? = nil,
        reason: BudgetLogReason? = nil,
        roomMb: Int? = nil,
        swapMbPerSecond: Double? = nil,
        swapping: Bool? = nil,
        time: Date,
        waitReason: BudgetWaitReason? = nil,
        waitSeconds: Double? = nil,
        warmupEnd: BudgetWarmupEnd? = nil,
        warmupSeconds: Double? = nil
    ) {
        self.checkout = checkout
        self.cpuIdlePercent = cpuIdlePercent
        self.critical = critical
        self.event = event
        self.freeDiskMb = freeDiskMb
        self.governedMb = governedMb
        self.headroomMb = headroomMb
        self.holdSeconds = holdSeconds
        self.joinedAncestorPid = joinedAncestorPid
        self.kind = kind
        self.label = label
        self.lane = lane
        self.leaseId = leaseId
        self.occupiedMb = occupiedMb
        self.peakMb = peakMb
        self.pid = pid
        self.pressureLevel = pressureLevel
        self.queueDepth = queueDepth
        self.reason = reason
        self.roomMb = roomMb
        self.swapMbPerSecond = swapMbPerSecond
        self.swapping = swapping
        self.time = time
        self.waitReason = waitReason
        self.waitSeconds = waitSeconds
        self.warmupEnd = warmupEnd
        self.warmupSeconds = warmupSeconds
    }

    /** Rounds a non-negative duration to milliseconds for clean JSON output. */
    public static func roundedSeconds(_ interval: TimeInterval) -> Double {
        max(0, (interval * 1_000).rounded() / 1_000)
    }
}
