import DirectaKit
import Foundation
import Testing

@Suite struct BudgetPolicyTests {
    private static let ram32Gb: UInt64 = 32 * 1_024 * 1_024 * 1_024

    @Test func budgetAndCoreMathFollowsUsablePercentAndDevServerFootprint() {
        #expect(BudgetPolicy.physicalMemoryMb(physicalMemoryBytes: Self.ram32Gb) == 32_768)
        #expect(BudgetPolicy.baseBudgetMb(physicalMemoryBytes: Self.ram32Gb, usablePercent: 75) == 24_576)
        #expect(BudgetPolicy.baseBudgetMb(physicalMemoryBytes: Self.ram32Gb, usablePercent: 50) == 16_384)
        #expect(
            BudgetPolicy.effectiveBudgetMb(
                physicalMemoryBytes: Self.ram32Gb,
                usablePercent: 75,
                devServerRssMb: 1_576,
                overrideMb: nil) == 23_000)
        #expect(
            BudgetPolicy.effectiveBudgetMb(
                physicalMemoryBytes: Self.ram32Gb,
                usablePercent: 75,
                devServerRssMb: 50_000,
                overrideMb: nil) == 1)
        #expect(
            BudgetPolicy.effectiveBudgetMb(
                physicalMemoryBytes: Self.ram32Gb,
                usablePercent: 75,
                devServerRssMb: 2_000,
                overrideMb: 12_000) == 12_000)
        #expect(BudgetPolicy.usableCores(cpuCount: 12, usablePercent: 75) == 9)
        #expect(BudgetPolicy.usableCores(cpuCount: 12, usablePercent: 50) == 6)
        #expect(BudgetPolicy.usableCores(cpuCount: 1, usablePercent: 10) == 1)
    }

    @Test func healthFloorsGateAloneAtCriticalAndWithLiveLeasesAtLowOrDisk() {
        #expect(
            BudgetPolicy.healthWaitReason(levelPercent: 14, freeDiskMb: 50_000, liveCount: 0)
                == BudgetWaitReason(levelPercent: 14, reason: .levelCritical))
        #expect(
            BudgetPolicy.healthWaitReason(levelPercent: 15, freeDiskMb: 50_000, liveCount: 0) == nil)
        #expect(
            BudgetPolicy.healthWaitReason(levelPercent: 25, freeDiskMb: 50_000, liveCount: 0) == nil)
        #expect(
            BudgetPolicy.healthWaitReason(levelPercent: 25, freeDiskMb: 50_000, liveCount: 1)
                == BudgetWaitReason(levelPercent: 25, reason: .levelLow))
        #expect(
            BudgetPolicy.healthWaitReason(levelPercent: 50, freeDiskMb: 8_192, liveCount: 0) == nil)
        #expect(
            BudgetPolicy.healthWaitReason(levelPercent: 50, freeDiskMb: 8_192, liveCount: 1)
                == BudgetWaitReason(freeDiskMb: 8_192, reason: .diskLow))
        #expect(
            BudgetPolicy.healthWaitReason(levelPercent: nil, freeDiskMb: nil, liveCount: 2) == nil)
    }

    @Test func grantWorkersExpandsWithinHalfRoomAndCapsOnBackfillOrLowMemory() {
        let scale = BudgetWorkerScale(extraMb: 1_000, maxWorkers: 8, minWorkers: 2)
        let normal = BudgetPolicy.grantWorkers(
            budgetMb: 20_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            liveMb: 4_000,
            memoryMb: 4_000,
            scale: scale,
            allowGrowth: true)
        // room = 12000 -> half = 6000 -> +6 workers -> min(8, 9, 2+6) = 8
        #expect(normal.workers == 8)
        #expect(normal.memoryMb == 10_000)

        let backfilled = BudgetPolicy.grantWorkers(
            budgetMb: 20_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            liveMb: 4_000,
            memoryMb: 2_000,
            scale: scale,
            allowGrowth: false)
        #expect(backfilled.workers == 2)
        #expect(backfilled.memoryMb == 2_000)

        let lowMemory = BudgetPolicy.grantWorkers(
            budgetMb: 20_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 25,
            liveMb: 0,
            memoryMb: 4_000,
            scale: scale,
            allowGrowth: true)
        #expect(lowMemory.workers == 2)
        #expect(lowMemory.memoryMb == 4_000)
    }

    @Test func fifoHeadGetsFirstCrackAndConsecutiveHeadsAdmit() {
        let queue = [
            BudgetScheduledWaiter(requestMb: 4_000, waiterId: "w1"),
            BudgetScheduledWaiter(requestMb: 4_000, waiterId: "w2"),
            BudgetScheduledWaiter(requestMb: 4_000, waiterId: "w3"),
        ]
        let admitted = BudgetPolicy.schedule(
            leases: [],
            queue: queue,
            baseBudgetMb: 10_000,
            budgetMb: 10_000,
            cpuCount: 8,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000)
        #expect(admitted.map(\.waiterId) == ["w1", "w2"])
        #expect(admitted.allSatisfy { !$0.backfill })
    }

    @Test func nonStarvingBackfillAdmitsSmallJobsAtMinWorkersWhileRegularWorkBlocksHead() {
        let leases = [BudgetScheduledLease(backfill: false, leaseId: "r1", memoryMb: 18_000)]
        let smallScale = BudgetWorkerScale(extraMb: 500, maxWorkers: 6, minWorkers: 2)
        let queue = [
            BudgetScheduledWaiter(requestMb: 10_000, waiterId: "head"),
            BudgetScheduledWaiter(requestMb: 5_000, waiterId: "too-big"),
            BudgetScheduledWaiter(requestMb: 2_000, scale: smallScale, waiterId: "small-1"),
            BudgetScheduledWaiter(requestMb: 3_000, waiterId: "small-2"),
            BudgetScheduledWaiter(requestMb: 2_000, waiterId: "no-room"),
        ]
        // budget = 24000, backfillCap = min(4096, 6000) = 4096
        // regularLiveMb(18000) + head(10000) = 28000 > 24000 -> backfill allowed
        let admitted = BudgetPolicy.schedule(
            leases: leases,
            queue: queue,
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000)
        #expect(admitted.map(\.waiterId) == ["small-1", "small-2"])
        #expect(admitted.allSatisfy { $0.backfill })
        #expect(admitted[0].workers == 2)
        #expect(admitted[0].memoryMb == 2_000)
    }

    @Test func backfillFreezesImmediatelyWhenRegularLivePlusHeadFitsBudget() {
        // Regular work exited; only a 5000 MB backfill job remains.
        // Head wants 20000 MB (5000 + 20000 > 24000, so head must still wait),
        // but regularLiveMb(0) + head(20000) <= 24000 -> backfill MUST FREEZE.
        let leases = [BudgetScheduledLease(backfill: true, leaseId: "bf1", memoryMb: 5_000)]
        let queue = [
            BudgetScheduledWaiter(requestMb: 20_000, waiterId: "head"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "small"),
        ]
        let admitted = BudgetPolicy.schedule(
            leases: leases,
            queue: queue,
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000)
        #expect(admitted.isEmpty)
    }

    @Test func loneHeadAdmitsEvenWhenDevServerRssTemporarilyDipsBudgetBelowBase() {
        let queue = [BudgetScheduledWaiter(requestMb: 10_000, waiterId: "solo")]
        let admitted = BudgetPolicy.schedule(
            leases: [],
            queue: queue,
            baseBudgetMb: 24_000,
            budgetMb: 4_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000)
        #expect(admitted.count == 1)
        // Recorded against baseBudgetMb (10_000), not the momentary dipped budgetMb (4_000).
        #expect(admitted[0].memoryMb == 10_000)
    }

    @Test func waitLineIncludesStoppedHeadAdviceAndSanitizesControlChars() {
        let now = Date(timeIntervalSince1970: 1_752_868_125)
        let event = BudgetWaitingEvent(
            head: BudgetWaiterInfo(
                checkout: "/Users/me/code/app",
                kind: "browser",
                label: "pnpm\u{001B}[31m test\n",
                memoryMb: 10_240,
                pid: 4321,
                queuedAt: now.addingTimeInterval(-90),
                stopped: true,
                waiterId: "w-head"),
            leases: [
                BudgetLeaseInfo(
                    backfill: true,
                    checkout: "/Users/me/code/pirl",
                    kind: "typecheck",
                    label: "pnpm typecheck",
                    leaseId: "l1",
                    memoryMb: 2_048,
                    pid: 1111,
                    startedAt: now.addingTimeInterval(-65))
            ],
            memoryMb: 4_000,
            now: now,
            why: BudgetWaitReason(reason: .turn))
        let line = BudgetWaitLine.format(kind: "test", label: "pnpm test", event: event)
        #expect(line.hasPrefix("directa budget: waiting to run test \"pnpm test\" (4000 MB): another run is first in line."))
        #expect(line.contains("typecheck in pirl (age 1m 5s, 2048 MB, backfill)"))
        #expect(line.contains("First in line: browser \"pnpm test\" (pid 4321, 10240 MB, stopped)."))
        #expect(line.contains("resume it with fg or end it with kill 4321 then kill -CONT 4321."))
        #expect(!line.contains("\u{001B}"))
        #expect(!line.contains("\n"))
    }

    @Test func bypassAndFallbackEnvironmentPropagateWorkersConsistently() {
        #expect(BudgetPolicy.shouldBypass(environment: ["DIRECTA_BUDGET_LEASE": "abc"]))
        #expect(BudgetPolicy.shouldBypass(environment: ["CI": "1"]))
        #expect(!BudgetPolicy.shouldBypass(environment: ["DIRECTA_BUDGET_LEASE": "", "CI": ""]))

        let scale = BudgetWorkerScale(extraMb: 1_000, maxWorkers: 6, minWorkers: 2)
        let fallback = BudgetPolicy.fallbackEnvironment(inherited: ["PATH": "/usr/bin"], scale: scale)
        #expect(fallback["DIRECTA_BUDGET_WORKERS"] == "2")

        let preserved = BudgetPolicy.fallbackEnvironment(
            inherited: ["DIRECTA_BUDGET_WORKERS": "4"], scale: scale)
        #expect(preserved["DIRECTA_BUDGET_WORKERS"] == "4")
    }

    @Test func diskLowWaitLineIncludesCleanupHintOnlyForRegisteredProjects() {
        let now = Date(timeIntervalSince1970: 1_752_868_125)
        let leases = [
            BudgetLeaseInfo(
                backfill: false,
                checkout: "/Users/me/code/pirl",
                kind: "test",
                label: "pnpm test",
                leaseId: "l1",
                memoryMb: 4_000,
                pid: 1_001,
                startedAt: now.addingTimeInterval(-30))
        ]
        let registeredEvent = BudgetWaitingEvent(
            leases: leases,
            memoryMb: 2_000,
            now: now,
            registeredCheckout: true,
            why: BudgetWaitReason(freeDiskMb: 9_216, reason: .diskLow))
        let registeredLine = BudgetWaitLine.format(kind: "guardrails", label: "pnpm guardrails", event: registeredEvent)
        #expect(registeredLine.contains("Low disk: free space within this project"))
        #expect(registeredLine.contains("directa doctor --fix"))

        let unregisteredEvent = BudgetWaitingEvent(
            leases: leases,
            memoryMb: 2_000,
            now: now,
            registeredCheckout: nil,
            why: BudgetWaitReason(freeDiskMb: 9_216, reason: .diskLow))
        let unregisteredLine = BudgetWaitLine.format(kind: "guardrails", label: "pnpm guardrails", event: unregisteredEvent)
        #expect(!unregisteredLine.contains("Low disk: free space within this project"))
        #expect(unregisteredLine.contains("Nothing to do: this run starts by itself when it can."))
    }
}
