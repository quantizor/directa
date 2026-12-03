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
        let scale = BudgetWorkerScale(extraMb: 1_000, maxWorkers: 16, minWorkers: 2)
        // Half-room is strictly the smallest bound: room=12000 -> half=6000 -> +6 -> 8 (below max 16 and cores 12).
        let memoryBound = BudgetPolicy.grantWorkers(
            budgetMb: 20_000,
            cpuCount: 16,
            usablePercent: 75,
            levelPercent: 60,
            liveMb: 4_000,
            memoryMb: 4_000,
            scale: scale,
            allowGrowth: true)
        #expect(memoryBound.workers == 8)
        #expect(memoryBound.memoryMb == 10_000)

        // Usable cores is strictly the smallest bound: 8 * 75% = 6 cores (below max 16 and memory bound).
        let coreBound = BudgetPolicy.grantWorkers(
            budgetMb: 100_000,
            cpuCount: 8,
            usablePercent: 75,
            levelPercent: 60,
            liveMb: 0,
            memoryMb: 4_000,
            scale: scale,
            allowGrowth: true)
        #expect(coreBound.workers == 6)
        #expect(coreBound.memoryMb == 8_000)

        // Fixed workers (min == max, extraMb == 0).
        let fixed = BudgetPolicy.grantWorkers(
            budgetMb: 20_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            liveMb: 0,
            memoryMb: 4_000,
            scale: BudgetWorkerScale(extraMb: 0, maxWorkers: 2, minWorkers: 2),
            allowGrowth: true)
        #expect(fixed.workers == 2)
        #expect(fixed.memoryMb == 4_000)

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
            freeDiskMb: 50_000).admissions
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
            BudgetScheduledWaiter(requestMb: 4_000, waiterId: "burst-1"),
            BudgetScheduledWaiter(requestMb: 2_000, waiterId: "over-burst"),
        ]
        // budget = 24000, smallCap = min(4096, 6000) = 4096, burstCeiling = 28096.
        // regularLiveMb(18000) + head(10000) = 28000 > 24000 -> head blocked by regular work.
        // small-1 (2000) + small-2 (3000) fit in budget (23000 <= 24000);
        // burst-1 (4000) fits in burst (27000 <= 28096); over-burst (2000) exceeds burst ceiling.
        // Because head is blocked by regular work, its bypassCount does not increment.
        let result = BudgetPolicy.schedule(
            leases: leases,
            queue: queue,
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000)
        #expect(result.admissions.map(\.waiterId) == ["small-1", "small-2", "burst-1"])
        #expect(result.admissions.allSatisfy { $0.backfill })
        #expect(result.admissions[0].workers == 2)
        #expect(result.admissions[0].memoryMb == 2_000)
        #expect(result.bypassCounts.isEmpty)
    }

    @Test func fastJobsJumpAheadOfUnblockedHeadUntilAntiStarvationCapFreezesJumps() {
        // Regular work exited; only a 5000 MB backfill job remains.
        // Head wants 20000 MB (5000 + 20000 > 24000, so head must wait for backfill to drain),
        // and regularLiveMb(0) + head(20000) <= 24000 -> jumps count against head's bypass budget.
        let leases = [BudgetScheduledLease(backfill: true, leaseId: "bf1", memoryMb: 5_000)]
        let queue = [
            BudgetScheduledWaiter(bypassCount: 0, requestMb: 20_000, waiterId: "head"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "s1"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "s2"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "s3"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "s4"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "s5-frozen"),
        ]
        let firstPass = BudgetPolicy.schedule(
            leases: leases,
            queue: queue,
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000)
        #expect(firstPass.admissions.map(\.waiterId) == ["s1", "s2", "s3", "s4"])
        #expect(firstPass.bypassCounts["head"] == BudgetPolicy.maxFastBypasses)

        // Once head hits maxFastBypasses, further small jobs freeze so head never starves.
        let frozenPass = BudgetPolicy.schedule(
            leases: leases,
            queue: [
                BudgetScheduledWaiter(
                    bypassCount: BudgetPolicy.maxFastBypasses, requestMb: 20_000, waiterId: "head"),
                BudgetScheduledWaiter(requestMb: 1_000, waiterId: "s5-frozen"),
            ],
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000)
        #expect(frozenPass.admissions.isEmpty)
    }

    @Test func smallJobBurstsAboveFullBudgetWhenMemoryAndDiskAreHealthyAndWaitsOtherwise() {
        let fullLease = [BudgetScheduledLease(backfill: false, leaseId: "huge", memoryMb: 24_000)]
        let queue = [
            BudgetScheduledWaiter(requestMb: 2_000, waiterId: "s1"),
            BudgetScheduledWaiter(requestMb: 2_000, waiterId: "s2"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "s3-over-cap"),
        ]
        // Healthy: burstCeiling = 24000 + 4096 = 28096 -> s1 (26000) and s2 (28000) burst, s3 (29000) waits.
        let healthy = BudgetPolicy.schedule(
            leases: fullLease,
            queue: queue,
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000)
        #expect(healthy.admissions.map(\.waiterId) == ["s1", "s2"])
        #expect(healthy.admissions.allSatisfy { $0.backfill })

        // Unreadable memory probe disables burst above budget (normal budget still works).
        let nilLevel = BudgetPolicy.schedule(
            leases: fullLease,
            queue: queue,
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: nil,
            freeDiskMb: 50_000)
        #expect(nilLevel.admissions.isEmpty)

        // Unreadable disk probe disables burst above budget.
        let nilDisk = BudgetPolicy.schedule(
            leases: fullLease,
            queue: queue,
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: nil)
        #expect(nilDisk.admissions.isEmpty)

        // Low memory (< 30%) or low disk (< 10 GB) blocks burst.
        #expect(
            BudgetPolicy.schedule(
                leases: fullLease, queue: queue, baseBudgetMb: 24_000, budgetMb: 24_000,
                cpuCount: 12, usablePercent: 75, levelPercent: 25, freeDiskMb: 50_000
            ).admissions.isEmpty)
        #expect(
            BudgetPolicy.schedule(
                leases: fullLease, queue: queue, baseBudgetMb: 24_000, budgetMb: 24_000,
                cpuCount: 12, usablePercent: 75, levelPercent: 60, freeDiskMb: 8_192
            ).admissions.isEmpty)
    }

    @Test func explicitPriorityFastPromotesLargerQuickRunAndNormalDemotesSmallLongRun() {
        let leases = [BudgetScheduledLease(backfill: false, leaseId: "r1", memoryMb: 18_000)]
        let queue = [
            BudgetScheduledWaiter(requestMb: 10_000, waiterId: "head"),
            BudgetScheduledWaiter(priority: .normal, requestMb: 1_000, waiterId: "small-but-long"),
            BudgetScheduledWaiter(priority: .fast, requestMb: 6_000, waiterId: "big-but-quick"),
            BudgetScheduledWaiter(priority: .fast, requestMb: 6_000, waiterId: "big-quick-over-burst"),
        ]
        // budget = 24000, burstCeiling = 28096.
        // small-but-long (--priority normal) does NOT jump ahead of head even though 1000 <= 4096.
        // big-but-quick (--priority fast, 6000) DOES jump ahead (18000 + 6000 = 24000 <= 24000).
        // big-quick-over-burst (6000) still respects burstCeiling (24000 + 6000 = 30000 > 28096).
        let result = BudgetPolicy.schedule(
            leases: leases,
            queue: queue,
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000)
        #expect(result.admissions.map(\.waiterId) == ["big-but-quick"])
        #expect(result.admissions[0].backfill)
    }

    @Test func protectedHeadAdmitsFirstAndNextQueuedFastJobBurstsInSamePass() {
        let queue = [
            BudgetScheduledWaiter(
                bypassCount: BudgetPolicy.maxFastBypasses, requestMb: 24_000, waiterId: "protected-head"),
            BudgetScheduledWaiter(requestMb: 24_000, waiterId: "second-large"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "small"),
        ]
        let result = BudgetPolicy.schedule(
            leases: [],
            queue: queue,
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000)
        #expect(result.admissions.map(\.waiterId) == ["protected-head", "small"])
        #expect(!result.admissions[0].backfill)
        #expect(result.admissions[1].backfill)
    }

    @Test func smallJobTakesLoneLowMemorySlotAheadOfUnprotectedLargeRun() {
        // levelPercent 25% (< 30%, >= 15%) allows only one lone run at a time.
        // Small job runs first so it finishes in seconds instead of waiting behind a huge run.
        let queue = [
            BudgetScheduledWaiter(requestMb: 24_000, waiterId: "huge"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "small-1"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "small-2"),
        ]
        let result = BudgetPolicy.schedule(
            leases: [],
            queue: queue,
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 25,
            freeDiskMb: 50_000)
        #expect(result.admissions.map(\.waiterId) == ["small-1"])
        #expect(result.bypassCounts["huge"] == 1)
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
            freeDiskMb: 50_000).admissions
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

    @Test func backfillFreezesWhenNoRegularLeasesRemainAndHeadReachedBypassCapEvenIfDevServersDipBudgetBelowHead() {
        // Dev servers dipped budgetMb (14576) below headMb (20000); regular work exited (regularLiveMb == 0),
        // leaving only backfill B1. Once head hits maxFastBypasses, backfill MUST freeze so B1 drains and H enters alone.
        let leases = [BudgetScheduledLease(backfill: true, leaseId: "bf1", memoryMb: 2_000)]
        let queue = [
            BudgetScheduledWaiter(
                bypassCount: BudgetPolicy.maxFastBypasses, requestMb: 20_000, waiterId: "head"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "small-2"),
        ]
        let admitted = BudgetPolicy.schedule(
            leases: leases,
            queue: queue,
            baseBudgetMb: 24_576,
            budgetMb: 14_576,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000).admissions
        #expect(admitted.isEmpty)
    }

    @Test func oversizedRequestClampsToBaseBudgetAndHealthFloorsBlockBackfill() {
        let clamped = BudgetPolicy.schedule(
            leases: [],
            queue: [BudgetScheduledWaiter(requestMb: 60_000, waiterId: "huge")],
            baseBudgetMb: 24_000,
            budgetMb: 24_000,
            cpuCount: 12,
            usablePercent: 75,
            levelPercent: 60,
            freeDiskMb: 50_000).admissions
        #expect(clamped.count == 1)
        #expect(clamped[0].memoryMb == 24_000)

        let regular = [BudgetScheduledLease(backfill: false, leaseId: "r1", memoryMb: 18_000)]
        let queue = [
            BudgetScheduledWaiter(requestMb: 10_000, waiterId: "head"),
            BudgetScheduledWaiter(requestMb: 1_000, waiterId: "small"),
        ]
        #expect(
            BudgetPolicy.schedule(
                leases: regular, queue: queue, baseBudgetMb: 24_000, budgetMb: 24_000,
                cpuCount: 12, usablePercent: 75, levelPercent: 25, freeDiskMb: 50_000
            ).admissions.isEmpty)
        #expect(
            BudgetPolicy.schedule(
                leases: regular, queue: queue, baseBudgetMb: 24_000, budgetMb: 24_000,
                cpuCount: 12, usablePercent: 75, levelPercent: 60, freeDiskMb: 8_192
            ).admissions.isEmpty)
    }

    @Test func statusFormatterWaitReasonAndLeasedEnvironmentCoverAllBranches() {
        let now = Date(timeIntervalSince1970: 1_752_868_125)
        let leases = [BudgetScheduledLease(backfill: false, leaseId: "r1", memoryMb: 18_000)]
        #expect(
            BudgetPolicy.waitReason(
                for: BudgetScheduledWaiter(requestMb: 2_000, waiterId: "w2"),
                isHead: false, leases: leases, baseBudgetMb: 24_000, budgetMb: 24_000,
                levelPercent: 60, freeDiskMb: 50_000
            ).reason == .turn)
        #expect(
            BudgetPolicy.waitReason(
                for: BudgetScheduledWaiter(requestMb: 8_000, waiterId: "w2"),
                isHead: false, leases: leases, baseBudgetMb: 24_000, budgetMb: 24_000,
                levelPercent: 60, freeDiskMb: 50_000
            ).reason == .room)

        let scale = BudgetWorkerScale(extraMb: 500, maxWorkers: 6, minWorkers: 2)
        let withWorkers = BudgetPolicy.leasedEnvironment(
            inherited: ["DIRECTA_BUDGET_WORKERS": "2"], leaseId: "l1", workers: 5, scale: scale)
        #expect(withWorkers["DIRECTA_BUDGET_LEASE"] == "l1")
        #expect(withWorkers["DIRECTA_BUDGET_WORKERS"] == "5")
        let ancestorJoin = BudgetPolicy.leasedEnvironment(
            inherited: [:], leaseId: "l1", workers: nil, scale: scale)
        #expect(ancestorJoin["DIRECTA_BUDGET_WORKERS"] == "2")

        let status = BudgetStatusResult(
            budgetMb: 12_000,
            budgetOverrideMb: 12_000,
            devServerRssMb: 0,
            freeDiskMb: 8_192,
            freeMb: 6_000,
            leasedMb: 6_000,
            leases: [
                BudgetLeaseInfo(
                    backfill: true, checkout: "/tmp/app", kind: "test", label: "unit\n",
                    leaseId: "l1", memoryMb: 6_000, pid: 100, startedAt: now.addingTimeInterval(-10), workers: 2)
            ],
            levelPercent: nil,
            physicalMemoryMb: 32_768,
            queue: [
                BudgetWaiterInfo(
                    checkout: "/tmp/app", kind: "browser", label: "e2e", memoryMb: 8_000,
                    pid: 200, priority: .normal, queuedAt: now.addingTimeInterval(-5), stopped: true, waiterId: "w1")
            ],
            usableCores: 9,
            usablePercent: 75)
        let rendered = BudgetStatusFormatter.format(status, now: now)
        #expect(rendered.contains("override 12000 MB"))
        #expect(rendered.contains("memory level unreadable"))
        #expect(rendered.contains("free disk 8 GB (low: prune finished worktrees/caches"))
        #expect(rendered.contains("2w [backfill]"))
        #expect(rendered.contains("[normal] [stopped]"))
    }
}
