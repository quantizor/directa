import Foundation

public struct BudgetConfigFile: Codable, Equatable, Sendable {
    public var sharePercent: Int?

    private enum CodingKeys: String, CodingKey {
        case sharePercent
        case usablePercent
    }

    public init(sharePercent: Int? = nil) {
        self.sharePercent = sharePercent
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sharePercent =
            try container.decodeIfPresent(Int.self, forKey: .sharePercent)
            ?? container.decodeIfPresent(Int.self, forKey: .usablePercent)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(sharePercent, forKey: .sharePercent)
        try container.encodeIfPresent(sharePercent, forKey: .usablePercent)
    }
}

public struct BudgetLaneTuning: Equatable, Sendable {
    public var placeholderMb: Int
    public var warmupCapSeconds: TimeInterval
    public var warmupWindowSeconds: TimeInterval

    public init(placeholderMb: Int, warmupCapSeconds: TimeInterval, warmupWindowSeconds: TimeInterval) {
        self.placeholderMb = placeholderMb
        self.warmupCapSeconds = warmupCapSeconds
        self.warmupWindowSeconds = warmupWindowSeconds
    }
}

public struct BudgetCpuTicks: Equatable, Sendable {
    public var idle: UInt32
    public var nice: UInt32
    public var system: UInt32
    public var user: UInt32

    public init(idle: UInt32, nice: UInt32, system: UInt32, user: UInt32) {
        self.idle = idle
        self.nice = nice
        self.system = system
        self.user = user
    }

    func idleShare(since earlier: BudgetCpuTicks) -> Double? {
        let idleTicks = UInt64(idle &- earlier.idle)
        let totalTicks =
            idleTicks + UInt64(nice &- earlier.nice) + UInt64(system &- earlier.system)
            + UInt64(user &- earlier.user)
        guard totalTicks > 0 else { return nil }

        return Double(idleTicks) / Double(totalTicks)
    }
}

public struct BudgetMachineSample: Equatable, Sendable {
    public var at: Date
    public var cpuTicks: BudgetCpuTicks?
    public var freeDiskMb: Int?
    public var occupiedMb: Int?
    public var physicalMb: Int
    public var pressureLevel: Int?
    public var swapTrafficBytes: UInt64?

    public init(
        at: Date,
        cpuTicks: BudgetCpuTicks? = nil,
        freeDiskMb: Int? = nil,
        occupiedMb: Int? = nil,
        physicalMb: Int,
        pressureLevel: Int? = nil,
        swapTrafficBytes: UInt64? = nil
    ) {
        self.at = at
        self.cpuTicks = cpuTicks
        self.freeDiskMb = freeDiskMb
        self.occupiedMb = occupiedMb
        self.physicalMb = physicalMb
        self.pressureLevel = pressureLevel
        self.swapTrafficBytes = swapTrafficBytes
    }
}

public struct BudgetSignals: Equatable, Sendable {
    public var cpuIdlePercent: Double?
    public var hasRates: Bool
    public var swapMbPerSecond: Double?

    public init(cpuIdlePercent: Double? = nil, hasRates: Bool = false, swapMbPerSecond: Double? = nil) {
        self.cpuIdlePercent = cpuIdlePercent
        self.hasRates = hasRates
        self.swapMbPerSecond = swapMbPerSecond
    }
}

public struct BudgetSwapLatch: Equatable, Sendable {
    public static let initial = BudgetSwapLatch(isOn: false, lastOverAt: nil)

    public var isOn: Bool
    public var lastOverAt: Date?

    public init(isOn: Bool, lastOverAt: Date?) {
        self.isOn = isOn
        self.lastOverAt = lastOverAt
    }

    public func advanced(swapMbPerSecond: Double?, at: Date) -> BudgetSwapLatch {
        if let swapMbPerSecond, swapMbPerSecond > BudgetPolicy.swapHoldMbPerSecond {
            return BudgetSwapLatch(isOn: true, lastOverAt: at)
        }
        guard isOn else { return self }

        let quietSeconds = lastOverAt.map { at.timeIntervalSince($0) } ?? .infinity
        return quietSeconds >= BudgetPolicy.swapQuietSeconds ? .initial : self
    }
}

public struct BudgetCpuLatch: Equatable, Sendable {
    public static let initial = BudgetCpuLatch(aboveSince: nil, isSpare: false, lastReadingAt: nil)

    public var aboveSince: Date?
    public var isSpare: Bool
    public var lastReadingAt: Date?

    public init(aboveSince: Date?, isSpare: Bool, lastReadingAt: Date? = nil) {
        self.aboveSince = aboveSince
        self.isSpare = isSpare
        self.lastReadingAt = lastReadingAt
    }

    public func advanced(cpuIdlePercent: Double?, at: Date) -> BudgetCpuLatch {
        guard let cpuIdlePercent else { return self }
        guard cpuIdlePercent > BudgetPolicy.cpuIdleAbovePercent else { return .initial }

        let isObservedSinceLastReading =
            lastReadingAt.map { at.timeIntervalSince($0) <= BudgetPolicy.maxRateGapSeconds } ?? false
        let since = isObservedSinceLastReading ? aboveSince ?? at : at
        let sustained = at.timeIntervalSince(since) >= BudgetPolicy.cpuSpareSeconds
        return BudgetCpuLatch(aboveSince: since, isSpare: isSpare || sustained, lastReadingAt: at)
    }
}

public struct BudgetCriticalLatch: Equatable, Sendable {
    public static let initial = BudgetCriticalLatch(heldUntil: nil)

    public var heldUntil: Date?
    public var pressureLevel: Int?
    public var swapMbPerSecond: Double?

    public var isOn: Bool { heldUntil != nil }

    public init(heldUntil: Date?, pressureLevel: Int? = nil, swapMbPerSecond: Double? = nil) {
        self.heldUntil = heldUntil
        self.pressureLevel = pressureLevel
        self.swapMbPerSecond = swapMbPerSecond
    }

    public func advanced(pressureLevel: Int?, swapMbPerSecond: Double?, at: Date) -> BudgetCriticalLatch {
        if BudgetPolicy.isCritical(pressureLevel: pressureLevel, swapMbPerSecond: swapMbPerSecond) {
            return BudgetCriticalLatch(
                heldUntil: at.addingTimeInterval(BudgetPolicy.criticalHoldSeconds),
                pressureLevel: pressureLevel,
                swapMbPerSecond: swapMbPerSecond)
        }
        guard let heldUntil, at < heldUntil else { return .initial }

        return self
    }
}

public struct BudgetFootprintReading: Equatable, Sendable {
    public var at: Date
    public var mb: Int

    public init(at: Date, mb: Int) {
        self.at = at
        self.mb = mb
    }
}

public struct BudgetLeaseMeter: Equatable, Sendable {
    public var lane: BudgetLane
    public var peakMb: Int?
    public var readingMb: Int?
    public var warming: Bool

    public var chargeMb: Int {
        BudgetPolicy.chargeMb(lane: lane, peakMb: peakMb, warming: warming)
    }

    public init(lane: BudgetLane, peakMb: Int? = nil, readingMb: Int? = nil, warming: Bool) {
        self.lane = lane
        self.peakMb = peakMb
        self.readingMb = readingMb
        self.warming = warming
    }
}

public struct BudgetRoom: Equatable, Sendable {
    public var governedMb: Int
    public var headroomMb: Int?
    public var pendingMb: Int
    public var roomMb: Int
    public var thresholdMb: Int

    public init(governedMb: Int, headroomMb: Int?, pendingMb: Int, roomMb: Int, thresholdMb: Int) {
        self.governedMb = governedMb
        self.headroomMb = headroomMb
        self.pendingMb = pendingMb
        self.roomMb = roomMb
        self.thresholdMb = thresholdMb
    }
}

public struct BudgetSchedulerSignals: Equatable, Sendable {
    public var cpuIdlePercent: Double?
    public var cpuSpare: Bool
    public var critical: Bool
    public var criticalPressureLevel: Int?
    public var criticalSwapMbPerSecond: Double?
    public var freeDiskMb: Int?
    public var hasRates: Bool
    public var roomMb: Int
    public var swapMbPerSecond: Double?
    public var swapping: Bool

    public init(
        cpuIdlePercent: Double? = nil,
        cpuSpare: Bool = true,
        critical: Bool = false,
        criticalPressureLevel: Int? = nil,
        criticalSwapMbPerSecond: Double? = nil,
        freeDiskMb: Int? = nil,
        hasRates: Bool = true,
        roomMb: Int,
        swapMbPerSecond: Double? = nil,
        swapping: Bool = false
    ) {
        self.cpuIdlePercent = cpuIdlePercent
        self.cpuSpare = cpuSpare
        self.critical = critical
        self.criticalPressureLevel = criticalPressureLevel
        self.criticalSwapMbPerSecond = criticalSwapMbPerSecond
        self.freeDiskMb = freeDiskMb
        self.hasRates = hasRates
        self.roomMb = roomMb
        self.swapMbPerSecond = swapMbPerSecond
        self.swapping = swapping
    }

    public init(
        cpuLatch: BudgetCpuLatch,
        criticalLatch: BudgetCriticalLatch,
        room: BudgetRoom,
        sample: BudgetMachineSample,
        signals: BudgetSignals,
        swapLatch: BudgetSwapLatch
    ) {
        self.init(
            cpuIdlePercent: signals.cpuIdlePercent,
            cpuSpare: cpuLatch.isSpare || signals.cpuIdlePercent == nil,
            critical: criticalLatch.isOn,
            criticalPressureLevel: criticalLatch.pressureLevel,
            criticalSwapMbPerSecond: criticalLatch.swapMbPerSecond,
            freeDiskMb: sample.freeDiskMb,
            hasRates: signals.hasRates,
            roomMb: room.roomMb,
            swapMbPerSecond: signals.swapMbPerSecond,
            swapping: swapLatch.isOn)
    }
}

public struct BudgetScheduledWaiter: Equatable, Sendable {
    public var lane: BudgetLane
    public var queuedAt: Date
    public var waiterId: String

    public init(lane: BudgetLane, queuedAt: Date, waiterId: String) {
        self.lane = lane
        self.queuedAt = queuedAt
        self.waiterId = waiterId
    }
}

public struct BudgetAdmission: Equatable, Sendable {
    public var lane: BudgetLane
    public var waiterId: String

    public init(lane: BudgetLane, waiterId: String) {
        self.lane = lane
        self.waiterId = waiterId
    }
}

public struct BudgetScheduleResult: Equatable, Sendable {
    public var admissions: [BudgetAdmission]
    public var waiting: [String: BudgetWaitReason]

    public init(admissions: [BudgetAdmission], waiting: [String: BudgetWaitReason] = [:]) {
        self.admissions = admissions
        self.waiting = waiting
    }
}

public enum BudgetPolicy {
    public static let agingSeconds: TimeInterval = 180
    public static let bypassEnvironmentKeys = [leaseEnvironmentKey, "CI"]
    public static let cpuIdleAbovePercent = 25.0
    public static let cpuSpareSeconds: TimeInterval = 30
    public static let criticalHoldSeconds: TimeInterval = 10
    public static let criticalPressureLevel = Int(DispatchSource.MemoryPressureEvent.critical.rawValue)
    public static let defaultSharePercent = 75
    public static let diskWaitBelowMb = 10 * 1_024
    public static let laneOrder: [BudgetLane] = [.fast, .default, .idle]
    public static let leaseEnvironmentKey = "DIRECTA_BUDGET_LEASE"
    public static let maxRateGapSeconds: TimeInterval = 12
    public static let maxSharePercent = 95
    public static let minRateGapSeconds: TimeInterval = 1
    public static let minSharePercent = 10
    public static let sliderStepPercent = 5
    public static let stablePercent = 5
    public static let swapCriticalMbPerSecond = 150.0
    public static let swapHoldMbPerSecond = 50.0
    public static let swapQuietSeconds: TimeInterval = 30
    public static let systemReserveFloorMb = 2_048
    public static let systemReservePercent = 10
    public static let waitLineIntervalSeconds: TimeInterval = 60
    public static let waitLinePrefix = "directa budget:"
    public static let warmFloorPercent = 25

    private static let agedLaneOrder: [BudgetLane] = [.default, .fast, .idle]
    private static let bytesPerMb = 1_048_576.0
    private static let mbPerGb = 1_024.0

    public static func tuning(for lane: BudgetLane) -> BudgetLaneTuning {
        switch lane {
        case .default:
            return BudgetLaneTuning(placeholderMb: 2_048, warmupCapSeconds: 60, warmupWindowSeconds: 10)
        case .fast:
            return BudgetLaneTuning(placeholderMb: 2_048, warmupCapSeconds: 30, warmupWindowSeconds: 2)
        case .idle:
            return BudgetLaneTuning(placeholderMb: 4_096, warmupCapSeconds: 60, warmupWindowSeconds: 10)
        }
    }

    public static func clampedSharePercent(_ percent: Int?) -> Int {
        guard let percent else { return defaultSharePercent }
        return min(max(percent, minSharePercent), maxSharePercent)
    }

    public static func physicalMemoryMb(physicalMemoryBytes: UInt64) -> Int {
        max(1, Int((Double(physicalMemoryBytes) / bytesPerMb).rounded(.down)))
    }

    public static func systemReserveMb(physicalMb: Int) -> Int {
        max(systemReserveFloorMb, physicalMb * systemReservePercent / 100)
    }

    public static func signals(previous: BudgetMachineSample?, current: BudgetMachineSample) -> BudgetSignals {
        guard let previous else { return BudgetSignals() }

        let elapsedSeconds = current.at.timeIntervalSince(previous.at)
        guard elapsedSeconds >= minRateGapSeconds, elapsedSeconds <= maxRateGapSeconds else { return BudgetSignals() }

        var swapMbPerSecond: Double?
        if let now = current.swapTrafficBytes, let before = previous.swapTrafficBytes, now >= before {
            swapMbPerSecond = roundedToTenths(Double(now - before) / bytesPerMb / elapsedSeconds)
        }

        let cpuIdlePercent = current.cpuTicks.flatMap { now in
            previous.cpuTicks.flatMap { now.idleShare(since: $0) }
        }.map { roundedToTenths($0 * 100) }

        return BudgetSignals(cpuIdlePercent: cpuIdlePercent, hasRates: true, swapMbPerSecond: swapMbPerSecond)
    }

    public static func isCritical(pressureLevel: Int?, swapMbPerSecond: Double?) -> Bool {
        pressureLevel == criticalPressureLevel || (swapMbPerSecond ?? 0) > swapCriticalMbPerSecond
    }

    public static func chargeMb(lane: BudgetLane, peakMb: Int?, warming: Bool) -> Int {
        let peak = peakMb ?? 0
        return warming ? max(tuning(for: lane).placeholderMb, peak) : peak
    }

    public static func thresholdMb(physicalMb: Int, sharePercent: Int) -> Int {
        physicalMb * clampedSharePercent(sharePercent) / 100
    }

    public static func room(
        devServerMb: Int,
        leases: [BudgetLeaseMeter],
        sample: BudgetMachineSample,
        sharePercent: Int
    ) -> BudgetRoom {
        var governedMb = max(0, devServerMb)
        var pendingMb = 0
        for lease in leases {
            let charge = lease.chargeMb
            governedMb += charge
            pendingMb += max(0, charge - (lease.readingMb ?? 0))
        }

        let threshold = thresholdMb(physicalMb: sample.physicalMb, sharePercent: sharePercent)
        let reserveMb = systemReserveMb(physicalMb: sample.physicalMb)
        let headroomMb = sample.occupiedMb.map { sample.physicalMb - $0 - pendingMb - reserveMb }
        return BudgetRoom(
            governedMb: governedMb,
            headroomMb: headroomMb,
            pendingMb: pendingMb,
            roomMb: threshold - governedMb,
            thresholdMb: threshold)
    }

    public static func retainedWarmupReadings(
        lane: BudgetLane,
        now: Date,
        readings: [BudgetFootprintReading]
    ) -> [BudgetFootprintReading] {
        let floorMb = warmFloorMb(lane: lane)
        let windowStart = now.addingTimeInterval(-tuning(for: lane).warmupWindowSeconds)
        var openingSeen = false
        var retained: [BudgetFootprintReading] = []

        for reading in readings {
            let isOpening = !openingSeen && reading.mb >= floorMb
            openingSeen = openingSeen || isOpening
            if isOpening || reading.at >= windowStart { retained.append(reading) }
        }
        return retained
    }

    public static func warmupEnd(
        lane: BudgetLane,
        leaseEnded: Bool = false,
        now: Date,
        readings: [BudgetFootprintReading],
        startedAt: Date
    ) -> BudgetWarmupEnd? {
        let tuning = tuning(for: lane)
        let floorMb = warmFloorMb(lane: lane)
        let windowStart = now.addingTimeInterval(-tuning.warmupWindowSeconds)

        if let openedAt = readings.first(where: { $0.mb >= floorMb })?.at, windowStart >= openedAt {
            var count = 0
            var highestMb = 0
            var lowestMb = Int.max
            for reading in readings where reading.at >= windowStart && reading.at <= now {
                count += 1
                highestMb = max(highestMb, reading.mb)
                lowestMb = min(lowestMb, reading.mb)
            }
            if count >= 2, highestMb > 0, (highestMb - lowestMb) * 100 < stablePercent * highestMb {
                return .stable
            }
        }

        if now.timeIntervalSince(startedAt) >= tuning.warmupCapSeconds { return .capped }
        return leaseEnded ? .ended : nil
    }

    public static func schedule(
        liveLeaseCount: Int,
        now: Date,
        queue: [BudgetScheduledWaiter],
        signals: BudgetSchedulerSignals
    ) -> BudgetScheduleResult {
        var waitingByLane = Dictionary(grouping: queue, by: \.lane)
        var roomMb = signals.roomMb
        var liveCount = liveLeaseCount
        var admissions: [BudgetAdmission] = []

        admitting: while true {
            let defaultHeadAged =
                waitingByLane[.default]?.first.map { now.timeIntervalSince($0.queuedAt) >= agingSeconds } ?? false
            let order = defaultHeadAged ? agedLaneOrder : laneOrder
            var noHeadSeenYet = true

            for lane in order {
                guard let head = waitingByLane[lane]?.first else { continue }

                let closed = closedGates(lane: lane, roomMb: roomMb, signals: signals)
                let loneRun = noHeadSeenYet && liveCount == 0 && !closed.contains(.critical)
                noHeadSeenYet = false

                if (closed.isEmpty && signals.hasRates) || loneRun {
                    admissions.append(BudgetAdmission(lane: lane, waiterId: head.waiterId))
                    waitingByLane[lane]?.removeFirst()
                    roomMb -= tuning(for: lane).placeholderMb
                    liveCount += 1
                    continue admitting
                }

                let agedDefaultBlockedOnlyBySwapping = defaultHeadAged && lane == .default && closed == [.swapping]
                if agedDefaultBlockedOnlyBySwapping { continue }
                break
            }
            break
        }

        var waiting: [String: BudgetWaitReason] = [:]
        for lane in laneOrder {
            guard let waiters = waitingByLane[lane], !waiters.isEmpty else { continue }

            let closed = closedGates(lane: lane, roomMb: roomMb, signals: signals)
            let reason = waitReason(closed.first ?? .turn, roomMb: roomMb, signals: signals)
            for waiter in waiters { waiting[waiter.waiterId] = reason }
        }
        return BudgetScheduleResult(admissions: admissions, waiting: waiting)
    }

    private static func warmFloorMb(lane: BudgetLane) -> Int {
        tuning(for: lane).placeholderMb * warmFloorPercent / 100
    }

    private static func closedGates(
        lane: BudgetLane, roomMb: Int, signals: BudgetSchedulerSignals
    ) -> [BudgetWaitReasonKind] {
        var closed: [BudgetWaitReasonKind] = []
        if signals.critical { closed.append(.critical) }
        if let freeDiskMb = signals.freeDiskMb, freeDiskMb < diskWaitBelowMb { closed.append(.diskLow) }
        if roomMb < tuning(for: lane).placeholderMb { closed.append(.room) }
        if lane != .fast, signals.swapping { closed.append(.swapping) }
        if lane == .idle, !signals.cpuSpare { closed.append(.cpuBusy) }
        return closed
    }

    private static func waitReason(
        _ kind: BudgetWaitReasonKind, roomMb: Int, signals: BudgetSchedulerSignals
    ) -> BudgetWaitReason {
        switch kind {
        case .cpuBusy:
            return BudgetWaitReason(cpuIdlePercent: signals.cpuIdlePercent, reason: .cpuBusy)
        case .critical:
            return BudgetWaitReason(
                pressureLevel: signals.criticalPressureLevel, reason: .critical,
                swapMbPerSecond: signals.criticalSwapMbPerSecond)
        case .diskLow:
            return BudgetWaitReason(freeDiskMb: signals.freeDiskMb, reason: .diskLow)
        case .room:
            return BudgetWaitReason(reason: .room, roomMb: roomMb)
        case .swapping:
            return BudgetWaitReason(reason: .swapping, swapMbPerSecond: signals.swapMbPerSecond)
        case .turn:
            return BudgetWaitReason(reason: .turn)
        }
    }

    private static func roundedToTenths(_ value: Double) -> Double {
        (value * 10).rounded() / 10
    }

    public static func shouldBypass(environment: [String: String]) -> Bool {
        bypassEnvironmentKeys.contains { key in
            guard let value = environment[key] else { return false }
            return !value.isEmpty
        }
    }

    public static func leasedEnvironment(inherited: [String: String], leaseId: String) -> [String: String] {
        var env = inherited
        env[leaseEnvironmentKey] = leaseId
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

    public static func formatTenths(_ value: Double) -> String {
        let scaled = Int((roundedToTenths(value) * 10).rounded())
        let sign = scaled < 0 ? "-" : ""
        return "\(sign)\(abs(scaled) / 10).\(abs(scaled) % 10)"
    }
}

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
                let tag = lease.warming ? ", warming" : ""
                return "\(MonitorSanitizer.sanitize(lease.kind)) in \(checkoutName) (age \(age), \(lease.chargeMb) MB\(tag))"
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
        return "\(BudgetPolicy.waitLinePrefix) waiting to run \(safeKind) \"\(safeLabel)\" (\(event.lane.rawValue) lane): \(formatReason(event.why, lane: event.lane)). Live leases: \(live).\(headSuffix)\(tail)"
    }

    private static func formatReason(_ why: BudgetWaitReason, lane: BudgetLane) -> String {
        switch why.reason {
        case .cpuBusy:
            let idle = why.cpuIdlePercent.map { "\(BudgetPolicy.formatTenths($0))% idle" } ?? "busy"
            return "CPU is not spare (\(idle)), and idle runs wait until it stays above \(Int(BudgetPolicy.cpuIdleAbovePercent))% idle for \(Int(BudgetPolicy.cpuSpareSeconds)) seconds"
        case .critical:
            let cause =
                why.pressureLevel == BudgetPolicy.criticalPressureLevel
                ? "memory pressure is critical"
                : "swap traffic is \(why.swapMbPerSecond.map(BudgetPolicy.formatTenths) ?? "high") MB/s, over the \(Int(BudgetPolicy.swapCriticalMbPerSecond)) MB/s limit"
            return "\(cause), so every run waits, a lone run too"
        case .diskLow:
            let freeGb = BudgetPolicy.formatGb(mb: why.freeDiskMb ?? 0)
            let floorGb = BudgetPolicy.formatGb(mb: BudgetPolicy.diskWaitBelowMb)
            return "free disk is \(freeGb) GB, under the \(floorGb) GB floor, while other runs hold leases"
        case .room:
            let needed = BudgetPolicy.tuning(for: lane).placeholderMb
            return "\(max(0, why.roomMb ?? 0)) MB of room is left for new runs, and the \(lane.rawValue) lane needs \(needed) MB"
        case .swapping:
            let rate = why.swapMbPerSecond.map { " (\(BudgetPolicy.formatTenths($0)) MB/s)" } ?? ""
            return "the Mac is swapping\(rate), and this lane waits until swap traffic stays quiet for \(Int(BudgetPolicy.swapQuietSeconds)) seconds"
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
        return " First in line: \(safeKind) \"\(safeLabel)\" (pid \(head.pid), \(head.lane.rawValue) lane\(stoppedTag)).\(advice)"
    }
}

public enum BudgetStatusFormatter {
    public static func format(_ status: BudgetStatusResult, now: Date = Date()) -> String {
        var lines: [String] = []

        let physicalGb = BudgetPolicy.formatGb(mb: status.physicalMb)
        let inUse =
            status.occupiedMb.map { "\(BudgetPolicy.formatGb(mb: $0)) of \(physicalGb) GB in use" }
            ?? "\(physicalGb) GB installed, use unreadable"
        let pressure =
            status.pressureLevel.map { SystemSample.pressureName(level: Int32(clamping: $0)) } ?? "unreadable"
        lines.append("Memory: \(inUse) · pressure \(pressure)")

        lines.append(
            "Governed: \(BudgetPolicy.formatGb(mb: status.governedMb)) of \(BudgetPolicy.formatGb(mb: status.thresholdMb)) GB (\(status.sharePercent)% of RAM) · \(BudgetPolicy.formatGb(mb: status.devServerMb)) GB dev servers · \(BudgetPolicy.formatGb(mb: status.pendingMb)) GB pending · room \(BudgetPolicy.formatGb(mb: status.roomMb)) GB"
        )

        let swap = status.swapMbPerSecond.map { "\(BudgetPolicy.formatTenths($0)) MB/s" } ?? "unmeasured"
        let cpu = status.cpuIdlePercent.map { "\(BudgetPolicy.formatTenths($0))% idle" } ?? "unmeasured"
        let flags = [
            status.critical ? "critical" : nil,
            status.swapping ? "swapping" : nil,
            status.cpuSpare ? "cpu spare" : nil,
        ].compactMap { $0 }
        let flagNote = flags.isEmpty ? "" : " · \(flags.joined(separator: ", "))"
        lines.append("Load: swap \(swap) · CPU \(cpu)\(flagNote)")

        if let disk = status.freeDiskMb {
            let lowNote =
                disk < BudgetPolicy.diskWaitBelowMb
                ? " (low: prune finished worktrees/caches in this project or run directa doctor --fix)"
                : ""
            lines.append("Disk: \(BudgetPolicy.formatGb(mb: disk)) GB free\(lowNote)")
        } else {
            lines.append("Disk: unreadable")
        }

        if status.leases.isEmpty {
            lines.append("Leases: none")
        } else {
            lines.append("Leases (\(status.leases.count)):")
            for lease in status.leases {
                let checkout = MonitorSanitizer.sanitize((lease.checkout as NSString).lastPathComponent)
                let age = BudgetPolicy.formatAge(seconds: now.timeIntervalSince(lease.startedAt))
                let peak = lease.peakMb.map { ", peak \($0) MB" } ?? ""
                let warming = lease.warming ? " [warming]" : ""
                lines.append(
                    "  \(MonitorSanitizer.sanitize(lease.kind)) \"\(MonitorSanitizer.sanitize(lease.label))\" · \(checkout) · \(lease.lane.rawValue) · pid \(lease.pid) · age \(age) · \(lease.chargeMb) MB charged\(peak)\(warming)"
                )
            }
        }

        if status.queue.isEmpty {
            lines.append("Queue: empty")
        } else {
            lines.append("Queue (\(status.queue.count)):")
            for (index, waiter) in status.queue.enumerated() {
                let checkout = MonitorSanitizer.sanitize((waiter.checkout as NSString).lastPathComponent)
                let age = BudgetPolicy.formatAge(seconds: now.timeIntervalSince(waiter.queuedAt))
                let stoppedPart = waiter.stopped == true ? " [stopped]" : ""
                lines.append(
                    "  #\(index + 1) \(MonitorSanitizer.sanitize(waiter.kind)) \"\(MonitorSanitizer.sanitize(waiter.label))\" · \(checkout) · \(waiter.lane.rawValue) · pid \(waiter.pid) · waiting \(age)\(stoppedPart)"
                )
            }
        }

        return lines.joined(separator: "\n")
    }
}
