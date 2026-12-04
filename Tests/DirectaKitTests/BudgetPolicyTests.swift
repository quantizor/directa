import DirectaKit
import Foundation
import Testing

private let t0 = Date(timeIntervalSince1970: 1_752_868_000)

private func at(_ seconds: Double) -> Date {
    t0.addingTimeInterval(seconds)
}

private func waiter(_ id: String, _ lane: BudgetLane, queuedAt: Date = t0) -> BudgetScheduledWaiter {
    BudgetScheduledWaiter(lane: lane, queuedAt: queuedAt, waiterId: id)
}

private func run(
    liveLeaseCount: Int = 1,
    queue: [BudgetScheduledWaiter],
    signals: BudgetSchedulerSignals,
    now: Date = t0
) -> BudgetScheduleResult {
    BudgetPolicy.schedule(liveLeaseCount: liveLeaseCount, now: now, queue: queue, signals: signals)
}

private func readings(_ points: [(Double, Int)]) -> [BudgetFootprintReading] {
    points.map { BudgetFootprintReading(at: at($0.0), mb: $0.1) }
}

private let mb = 1_048_576 as UInt64

@Suite struct BudgetPolicyTests {
    @Test func sharePercentClampsToItsRangeAndDefaultsWhenAbsent() {
        #expect(BudgetPolicy.clampedSharePercent(nil) == 75)
        #expect(BudgetPolicy.clampedSharePercent(5) == 10)
        #expect(BudgetPolicy.clampedSharePercent(10) == 10)
        #expect(BudgetPolicy.clampedSharePercent(60) == 60)
        #expect(BudgetPolicy.clampedSharePercent(95) == 95)
        #expect(BudgetPolicy.clampedSharePercent(200) == 95)
    }

    @Test func systemReserveIsTenPercentOfRamWithATwoGigabyteFloor() {
        #expect(BudgetPolicy.systemReserveMb(physicalMb: 8_192) == 2_048)
        #expect(BudgetPolicy.systemReserveMb(physicalMb: 20_480) == 2_048)
        #expect(BudgetPolicy.systemReserveMb(physicalMb: 32_768) == 3_276)
        #expect(BudgetPolicy.systemReserveMb(physicalMb: 65_536) == 6_553)
        #expect(BudgetPolicy.physicalMemoryMb(physicalMemoryBytes: 32 * 1_024 * 1_024 * 1_024) == 32_768)
    }

    @Test func laneTuningHoldsEachLanesPlaceholderWarmupWindowAndCap() {
        #expect(
            BudgetPolicy.tuning(for: .fast)
                == BudgetLaneTuning(placeholderMb: 2_048, warmupCapSeconds: 30, warmupWindowSeconds: 2))
        #expect(
            BudgetPolicy.tuning(for: .default)
                == BudgetLaneTuning(placeholderMb: 2_048, warmupCapSeconds: 60, warmupWindowSeconds: 10))
        #expect(
            BudgetPolicy.tuning(for: .idle)
                == BudgetLaneTuning(placeholderMb: 4_096, warmupCapSeconds: 60, warmupWindowSeconds: 10))
    }

    @Test func theSharePayloadWritesBothKeysAndReadsEitherOne() throws {
        let encoded = String(
            decoding: try JSONCoding.encoder().encode(BudgetConfigFile(sharePercent: 60)), as: UTF8.self)
        #expect(encoded == #"{"sharePercent":60,"usablePercent":60}"#)
        #expect(
            String(decoding: try JSONCoding.encoder().encode(BudgetConfigFile()), as: UTF8.self) == "{}")

        let decoder = JSONCoding.decoder()
        #expect(try decoder.decode(BudgetConfigFile.self, from: Data(#"{"sharePercent":60}"#.utf8)).sharePercent == 60)
        #expect(try decoder.decode(BudgetConfigFile.self, from: Data(#"{"usablePercent":55}"#.utf8)).sharePercent == 55)
        #expect(
            try decoder.decode(BudgetConfigFile.self, from: Data(#"{"sharePercent":60,"usablePercent":55}"#.utf8))
                .sharePercent == 60)
        #expect(try decoder.decode(BudgetConfigFile.self, from: Data("{}".utf8)).sharePercent == nil)
    }

    private func sample(
        _ seconds: Double,
        ticks: BudgetCpuTicks? = nil,
        swapMb: UInt64? = nil
    ) -> BudgetMachineSample {
        BudgetMachineSample(
            at: at(seconds),
            cpuTicks: ticks,
            physicalMb: 32_768,
            swapTrafficBytes: swapMb.map { $0 * mb })
    }

    @Test func swapRateIsTrafficDeltaOverElapsedSecondsRoundedToTenths() {
        let steady = BudgetPolicy.signals(
            previous: sample(0, swapMb: 100), current: sample(2, swapMb: 130))
        #expect(steady.swapMbPerSecond == 15.0)

        let irregular = BudgetPolicy.signals(
            previous: sample(0, swapMb: 100), current: sample(3, swapMb: 200))
        #expect(irregular.swapMbPerSecond == 33.3)
    }

    @Test func cpuIdleIsTheIdleShareOfTickDeltas() {
        let signals = BudgetPolicy.signals(
            previous: sample(0, ticks: BudgetCpuTicks(idle: 1_000, nice: 0, system: 200, user: 800)),
            current: sample(2, ticks: BudgetCpuTicks(idle: 1_750, nice: 0, system: 300, user: 950)))
        #expect(signals.cpuIdlePercent == 75.0)
    }

    @Test func cpuIdleSurvivesATickCounterThatWrapsPastItsWidth() {
        let signals = BudgetPolicy.signals(
            previous: sample(
                0, ticks: BudgetCpuTicks(idle: UInt32.max - 49, nice: 0, system: UInt32.max - 9, user: 100)),
            current: sample(2, ticks: BudgetCpuTicks(idle: 150, nice: 0, system: 190, user: 200)))
        #expect(signals.cpuIdlePercent == 40.0)
    }

    @Test func ratesStayAbsentWithoutTwoUsableSamples() {
        let ticks = BudgetCpuTicks(idle: 100, nice: 0, system: 50, user: 50)

        #expect(BudgetPolicy.signals(previous: nil, current: sample(10, ticks: ticks, swapMb: 5)) == BudgetSignals())
        #expect(
            BudgetPolicy.signals(previous: sample(0), current: sample(1, ticks: ticks, swapMb: 5))
                == BudgetSignals(hasRates: true))
        #expect(
            BudgetPolicy.signals(previous: sample(0, ticks: ticks, swapMb: 5), current: sample(1))
                == BudgetSignals(hasRates: true))
        #expect(
            BudgetPolicy.signals(
                previous: sample(10, ticks: ticks, swapMb: 50), current: sample(11, ticks: ticks, swapMb: 40))
                == BudgetSignals(hasRates: true))
        #expect(
            BudgetPolicy.signals(
                previous: sample(10, ticks: ticks, swapMb: 50), current: sample(10, ticks: ticks, swapMb: 60))
                == BudgetSignals())
    }

    @Test func ratesAreAbsentWhenTheSamplesAreCloserThanTheMinimumRateGap() {
        let before = BudgetCpuTicks(idle: 100, nice: 0, system: 50, user: 50)
        let after = BudgetCpuTicks(idle: 200, nice: 0, system: 100, user: 100)
        let previous = sample(0, ticks: before, swapMb: 100)

        #expect(
            BudgetPolicy.signals(previous: previous, current: sample(0.05, ticks: after, swapMb: 103))
                == BudgetSignals())
        #expect(
            BudgetPolicy.signals(previous: previous, current: sample(0.999, ticks: after, swapMb: 150))
                == BudgetSignals())
        #expect(
            BudgetPolicy.signals(previous: previous, current: sample(1, ticks: after, swapMb: 150))
                == BudgetSignals(cpuIdlePercent: 50.0, hasRates: true, swapMbPerSecond: 50.0))
    }

    @Test func ratesAreAbsentWhenTheSamplesAreFurtherApartThanTheRateGap() {
        let before = BudgetCpuTicks(idle: 100, nice: 0, system: 50, user: 50)
        let after = BudgetCpuTicks(idle: 200, nice: 0, system: 100, user: 100)
        let previous = sample(0, ticks: before, swapMb: 100)

        #expect(
            BudgetPolicy.signals(previous: previous, current: sample(5, ticks: after, swapMb: 150))
                == BudgetSignals(cpuIdlePercent: 50.0, hasRates: true, swapMbPerSecond: 10.0))
        #expect(
            BudgetPolicy.signals(previous: previous, current: sample(12, ticks: after, swapMb: 220))
                == BudgetSignals(cpuIdlePercent: 50.0, hasRates: true, swapMbPerSecond: 10.0))
        #expect(
            BudgetPolicy.signals(previous: previous, current: sample(13, ticks: after, swapMb: 130))
                == BudgetSignals())
        #expect(
            BudgetPolicy.signals(previous: previous, current: sample(3_600, ticks: after, swapMb: 130))
                == BudgetSignals())
    }

    @Test func criticalLatchHoldsTenSecondsAfterTheLastSampleThatFiredIt() {
        let fired = BudgetCriticalLatch.initial.advanced(pressureLevel: 4, swapMbPerSecond: 12, at: at(0))
        #expect(fired == BudgetCriticalLatch(heldUntil: at(10), pressureLevel: 4, swapMbPerSecond: 12))
        #expect(fired.isOn)

        #expect(fired.advanced(pressureLevel: 1, swapMbPerSecond: 0, at: at(9.9)) == fired)
        #expect(fired.advanced(pressureLevel: 1, swapMbPerSecond: 0, at: at(9.9)).isOn)
        #expect(fired.advanced(pressureLevel: 1, swapMbPerSecond: 0, at: at(10)) == .initial)
        #expect(!fired.advanced(pressureLevel: 1, swapMbPerSecond: 0, at: at(10)).isOn)
        #expect(BudgetCriticalLatch.initial.advanced(pressureLevel: nil, swapMbPerSecond: nil, at: at(0)) == .initial)
    }

    @Test func theLatchFiresOnPressureLevelFourOrSwapOverTheCriticalRate() {
        let byPressure = BudgetCriticalLatch.initial.advanced(pressureLevel: 4, swapMbPerSecond: nil, at: at(0))
        #expect(byPressure == BudgetCriticalLatch(heldUntil: at(10), pressureLevel: 4))

        let bySwap = BudgetCriticalLatch.initial.advanced(pressureLevel: 1, swapMbPerSecond: 150.1, at: at(0))
        #expect(bySwap == BudgetCriticalLatch(heldUntil: at(10), pressureLevel: 1, swapMbPerSecond: 150.1))

        #expect(
            BudgetCriticalLatch.initial.advanced(pressureLevel: 2, swapMbPerSecond: 150.0, at: at(0)) == .initial)
    }

    @Test func aCriticalSampleDuringTheHoldRestartsTheHoldAndReplacesTheFiringReadings() {
        let fired = BudgetCriticalLatch.initial.advanced(pressureLevel: 4, swapMbPerSecond: 12, at: at(0))
        let renewed = fired.advanced(pressureLevel: 1, swapMbPerSecond: 200, at: at(6))
        #expect(renewed == BudgetCriticalLatch(heldUntil: at(16), pressureLevel: 1, swapMbPerSecond: 200))
        #expect(renewed.advanced(pressureLevel: 1, swapMbPerSecond: 0, at: at(15.9)) == renewed)
        #expect(renewed.advanced(pressureLevel: 1, swapMbPerSecond: 0, at: at(16)) == .initial)
        #expect(
            fired.advanced(pressureLevel: 4, swapMbPerSecond: nil, at: at(12))
                == BudgetCriticalLatch(heldUntil: at(22), pressureLevel: 4))
    }

    @Test func swapLatchTurnsOnOnlyWhenTheRateExceedsTheHoldRate() {
        #expect(BudgetSwapLatch.initial.advanced(swapMbPerSecond: 50.0, at: at(0)) == .initial)
        #expect(
            BudgetSwapLatch.initial.advanced(swapMbPerSecond: 50.1, at: at(0))
                == BudgetSwapLatch(isOn: true, lastOverAt: at(0)))
    }

    @Test func swapLatchHoldsThroughQuietSamplesUntilTheQuietWindowPasses() {
        let on = BudgetSwapLatch(isOn: true, lastOverAt: at(0))
        #expect(on.advanced(swapMbPerSecond: 5, at: at(15)) == on)
        #expect(on.advanced(swapMbPerSecond: 50, at: at(29.9)) == on)
        #expect(on.advanced(swapMbPerSecond: 5, at: at(30)) == .initial)
    }

    @Test func aSwapOverSampleDuringTheHoldRestartsTheQuietWindow() {
        let on = BudgetSwapLatch(isOn: true, lastOverAt: at(0))
        let renewed = on.advanced(swapMbPerSecond: 60, at: at(25))
        #expect(renewed == BudgetSwapLatch(isOn: true, lastOverAt: at(25)))
        #expect(renewed.advanced(swapMbPerSecond: 5, at: at(54.9)) == renewed)
        #expect(renewed.advanced(swapMbPerSecond: 5, at: at(55)) == .initial)
    }

    @Test func aSwapSampleWithNoRateCountsAsQuietButStillLetsTheHoldExpire() {
        let on = BudgetSwapLatch(isOn: true, lastOverAt: at(0))
        #expect(BudgetSwapLatch.initial.advanced(swapMbPerSecond: nil, at: at(0)) == .initial)
        #expect(on.advanced(swapMbPerSecond: nil, at: at(15)) == on)
        #expect(on.advanced(swapMbPerSecond: nil, at: at(30)) == .initial)
    }

    @Test func swapLatchReadsTimestampsSoIrregularSpacingChangesNothing() {
        let on = BudgetSwapLatch(isOn: true, lastOverAt: at(0))
        #expect(on.advanced(swapMbPerSecond: 0, at: at(200)) == .initial)

        var rapid = on
        for step in 1...59 {
            rapid = rapid.advanced(swapMbPerSecond: 0, at: at(Double(step) * 0.5))
        }
        #expect(rapid == on)
    }

    @Test func cpuLatchTurnsOnOnceIdleStaysAboveTheThresholdForTheSpareWindow() {
        let first = BudgetCpuLatch.initial.advanced(cpuIdlePercent: 30, at: at(0))
        #expect(first == BudgetCpuLatch(aboveSince: at(0), isSpare: false, lastReadingAt: at(0)))

        let later = first.advanced(cpuIdlePercent: 40, at: at(10))
            .advanced(cpuIdlePercent: 40, at: at(20))
            .advanced(cpuIdlePercent: 40, at: at(29.9))
        #expect(later == BudgetCpuLatch(aboveSince: at(0), isSpare: false, lastReadingAt: at(29.9)))

        let spare = later.advanced(cpuIdlePercent: 40, at: at(30))
        #expect(spare == BudgetCpuLatch(aboveSince: at(0), isSpare: true, lastReadingAt: at(30)))
        #expect(
            spare.advanced(cpuIdlePercent: 90, at: at(40))
                == BudgetCpuLatch(aboveSince: at(0), isSpare: true, lastReadingAt: at(40)))
    }

    @Test func cpuLatchTurnsOffAtTheFirstSampleAtOrBelowTheThreshold() {
        let spare = BudgetCpuLatch(aboveSince: at(0), isSpare: true, lastReadingAt: at(30))
        #expect(spare.advanced(cpuIdlePercent: 25.0, at: at(31)) == .initial)
        #expect(
            spare.advanced(cpuIdlePercent: 25.1, at: at(31))
                == BudgetCpuLatch(aboveSince: at(0), isSpare: true, lastReadingAt: at(31)))
    }

    @Test func aDipBelowTheThresholdRestartsTheSpareWindow() {
        var latch = BudgetCpuLatch.initial.advanced(cpuIdlePercent: 30, at: at(0))
        latch = latch.advanced(cpuIdlePercent: 25, at: at(10))
        #expect(latch == .initial)

        latch = latch.advanced(cpuIdlePercent: 30, at: at(11))
        #expect(latch == BudgetCpuLatch(aboveSince: at(11), isSpare: false, lastReadingAt: at(11)))
        for reading in [21.0, 31.0, 40.9] {
            latch = latch.advanced(cpuIdlePercent: 30, at: at(reading))
            #expect(!latch.isSpare)
        }
        #expect(latch.advanced(cpuIdlePercent: 30, at: at(41)).isSpare)
    }

    @Test func cpuLatchLeavesItsStateAloneForASampleWithNoReading() {
        #expect(BudgetCpuLatch.initial.advanced(cpuIdlePercent: nil, at: at(0)) == .initial)

        let counting = BudgetCpuLatch(aboveSince: at(0), isSpare: false, lastReadingAt: at(25))
        #expect(counting.advanced(cpuIdlePercent: nil, at: at(40)) == counting)
        #expect(counting.advanced(cpuIdlePercent: nil, at: at(30)).advanced(cpuIdlePercent: 30, at: at(30)).isSpare)

        let spare = BudgetCpuLatch(aboveSince: at(0), isSpare: true, lastReadingAt: at(25))
        #expect(spare.advanced(cpuIdlePercent: nil, at: at(40)) == spare)
    }

    @Test func cpuLatchCountsTheTimeBetweenReadingsNotTheirNumber() {
        var rapid = BudgetCpuLatch.initial
        for step in 0...59 {
            rapid = rapid.advanced(cpuIdlePercent: 30, at: at(Double(step) * 0.5))
        }
        #expect(!rapid.isSpare)

        var sparse = BudgetCpuLatch.initial
        for reading in [0.0, 10, 20, 30] {
            sparse = sparse.advanced(cpuIdlePercent: 30, at: at(reading))
        }
        #expect(sparse.isSpare)
    }

    @Test func aReadingAfterAGapPastTheRateGapRestartsTheSpareCount() {
        var edge = BudgetCpuLatch.initial
        for reading in [0.0, 12, 24, 36] {
            edge = edge.advanced(cpuIdlePercent: 30, at: at(reading))
        }
        #expect(edge.isSpare)

        var latch = BudgetCpuLatch.initial.advanced(cpuIdlePercent: 30, at: at(0))
            .advanced(cpuIdlePercent: 30, at: at(12))
        latch = latch.advanced(cpuIdlePercent: 30, at: at(24.5))
        #expect(latch == BudgetCpuLatch(aboveSince: at(24.5), isSpare: false, lastReadingAt: at(24.5)))
        for reading in [34.5, 44.5] {
            latch = latch.advanced(cpuIdlePercent: 30, at: at(reading))
            #expect(!latch.isSpare)
        }
        #expect(latch.advanced(cpuIdlePercent: 30, at: at(54.5)).isSpare)

        let spare = BudgetCpuLatch(aboveSince: at(0), isSpare: true, lastReadingAt: at(30))
        #expect(
            spare.advanced(cpuIdlePercent: 30, at: at(500))
                == BudgetCpuLatch(aboveSince: at(500), isSpare: true, lastReadingAt: at(500)))
    }

    @Test func warmupIsStableOnceTheTrailingWindowHoldsTwoSamplesVaryingUnderFivePercent() {
        let steady = readings([(0, 600), (1, 1_000), (2, 1_000), (3, 1_020), (4, 1_030)])
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(4), readings: steady, startedAt: t0) == .stable)

        let justOver = readings([(0, 600), (1, 1_000), (2, 1_000), (3, 1_060), (4, 1_060)])
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(4), readings: justOver, startedAt: t0) == nil)

        let exactlyFive = readings([(0, 600), (1, 950), (2, 950), (3, 950), (4, 1_000)])
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(4), readings: exactlyFive, startedAt: t0) == nil)
    }

    @Test func warmupKeepsWarmingWhileReadingsClimbOrSwing() {
        let climbing = readings([(0, 600), (1, 900), (2, 1_200), (3, 1_500), (4, 1_800), (5, 2_100)])
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(5), readings: climbing, startedAt: t0) == nil)

        let swinging = readings([(0, 800), (1, 2_000), (2, 800), (3, 2_000), (4, 800), (5, 2_000)])
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(5), readings: swinging, startedAt: t0) == nil)
    }

    @Test func warmupNeedsTwoSamplesInsideTheTrailingWindow() {
        let lone = readings([(0, 1_000)])
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(2), readings: lone, startedAt: t0) == nil)

        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(2.5), readings: [], startedAt: t0) == nil)

        let pair = readings([(0, 1_000), (2, 1_000)])
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(2), readings: pair, startedAt: t0) == .stable)
    }

    @Test func warmupWindowOpensOnlyOnceAReadingReachesTheFloor() {
        let late = readings([(0, 100), (1, 100), (2, 100), (3, 800), (4, 800), (5, 800)])
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(2), readings: Array(late.prefix(3)), startedAt: t0) == nil)
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(4), readings: Array(late.prefix(5)), startedAt: t0) == nil)
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(5), readings: late, startedAt: t0) == .stable)
    }

    @Test func warmupFloorIsAQuarterOfTheLanesPlaceholder() {
        let steady = readings((0...12).map { (Double($0), 700) })
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(2), readings: steady, startedAt: t0) == .stable)
        #expect(BudgetPolicy.warmupEnd(lane: .idle, now: at(12), readings: steady, startedAt: t0) == nil)

        let atFloor = readings((0...12).map { (Double($0), 1_024) })
        #expect(BudgetPolicy.warmupEnd(lane: .idle, now: at(12), readings: atFloor, startedAt: t0) == .stable)
        let belowFloor = readings((0...12).map { (Double($0), 1_023) })
        #expect(BudgetPolicy.warmupEnd(lane: .idle, now: at(12), readings: belowFloor, startedAt: t0) == nil)

        let defaultAtFloor = readings((0...12).map { (Double($0), 512) })
        #expect(BudgetPolicy.warmupEnd(lane: .default, now: at(12), readings: defaultAtFloor, startedAt: t0) == .stable)
        let defaultBelowFloor = readings((0...12).map { (Double($0), 511) })
        #expect(BudgetPolicy.warmupEnd(lane: .default, now: at(12), readings: defaultBelowFloor, startedAt: t0) == nil)
    }

    @Test func warmupEndsCappedWhenTheLanesCapPassesBeforeReadingsSettle() {
        let swinging = readings((0...30).map { (Double($0), $0 % 2 == 0 ? 800 : 2_000) })
        #expect(
            BudgetPolicy.warmupEnd(
                lane: .fast, now: at(29.9), readings: Array(swinging.prefix(30)), startedAt: t0) == nil)
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(30), readings: swinging, startedAt: t0) == .capped)

        let slow = readings((0...60).map { (Double($0), $0 % 2 == 0 ? 2_000 : 4_000) })
        #expect(
            BudgetPolicy.warmupEnd(
                lane: .default, now: at(59.9), readings: Array(slow.prefix(60)), startedAt: t0) == nil)
        #expect(BudgetPolicy.warmupEnd(lane: .default, now: at(60), readings: slow, startedAt: t0) == .capped)
        #expect(BudgetPolicy.warmupEnd(lane: .idle, now: at(60), readings: slow, startedAt: t0) == .capped)
    }

    @Test func aStableWindowBeatsTheCapWhenBothHoldAtOnce() {
        let steady = readings((0...30).map { (Double($0), 1_500) })
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(30), readings: steady, startedAt: t0) == .stable)
    }

    @Test func defaultAndIdleLanesNeedATenSecondWindowToSettle() {
        let steady = readings((0...12).map { (Double($0), 2_000) })
        #expect(BudgetPolicy.warmupEnd(lane: .default, now: at(9), readings: steady, startedAt: t0) == nil)
        #expect(BudgetPolicy.warmupEnd(lane: .default, now: at(10), readings: steady, startedAt: t0) == .stable)
        #expect(BudgetPolicy.warmupEnd(lane: .idle, now: at(10), readings: steady, startedAt: t0) == .stable)
    }

    @Test func anEmptyTreeNeverCountsAsStable() {
        let emptied = readings([(0, 1_000), (1, 0), (2, 0), (3, 0), (4, 0)])
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(4), readings: emptied, startedAt: t0) == nil)
        #expect(BudgetPolicy.warmupEnd(lane: .fast, now: at(30), readings: emptied, startedAt: t0) == .capped)
    }

    @Test func aLeaseThatEndsWhileStillWarmingEndsItsWarmupAsEnded() {
        let swinging = readings([(0, 800), (1, 2_000), (2, 800)])
        #expect(
            BudgetPolicy.warmupEnd(
                lane: .fast, leaseEnded: true, now: at(2), readings: swinging, startedAt: t0) == .ended)
        #expect(BudgetPolicy.warmupEnd(lane: .fast, leaseEnded: true, now: at(2), readings: [], startedAt: t0) == .ended)

        let steady = readings([(0, 1_000), (1, 1_000), (2, 1_000)])
        #expect(
            BudgetPolicy.warmupEnd(lane: .fast, leaseEnded: true, now: at(2), readings: steady, startedAt: t0)
                == .stable)
        #expect(
            BudgetPolicy.warmupEnd(lane: .fast, leaseEnded: true, now: at(30), readings: swinging, startedAt: t0)
                == .capped)
    }

    @Test func retainedReadingsKeepTheOpeningReadingAndTheTrailingWindow() {
        let series = readings([(0, 100), (1, 600), (2, 2_000), (3, 800), (8, 2_000), (9, 800), (10, 2_000)])

        #expect(
            BudgetPolicy.retainedWarmupReadings(lane: .fast, now: at(10), readings: series)
                == readings([(1, 600), (8, 2_000), (9, 800), (10, 2_000)]))
        #expect(
            BudgetPolicy.retainedWarmupReadings(lane: .fast, now: at(2), readings: Array(series.prefix(3)))
                == readings([(0, 100), (1, 600), (2, 2_000)]))
        #expect(
            BudgetPolicy.retainedWarmupReadings(lane: .default, now: at(11), readings: series)
                == readings([(1, 600), (2, 2_000), (3, 800), (8, 2_000), (9, 800), (10, 2_000)]))
    }

    @Test func retainedReadingsKeepOnlyTheWindowWhileNoReadingReachesTheFloor() {
        let low = readings([(0, 100), (1, 200), (2, 300), (3, 400), (4, 500)])
        #expect(
            BudgetPolicy.retainedWarmupReadings(lane: .fast, now: at(4), readings: low)
                == readings([(2, 300), (3, 400), (4, 500)]))
        #expect(BudgetPolicy.retainedWarmupReadings(lane: .fast, now: at(4), readings: []) == [])
    }

    @Test func warmupEndIsTheSameOverRetainedReadingsAsOverTheWholeSeries() {
        let series = readings(
            [(0, 100), (1, 600)] + (2...14).map { (Double($0), $0 % 2 == 0 ? 2_000 : 800) }
                + (15...25).map { (Double($0), 1_000) })
        var carried: [BudgetFootprintReading] = []
        var ends: [BudgetWarmupEnd?] = []

        for (index, reading) in series.enumerated() {
            let now = reading.at
            carried = BudgetPolicy.retainedWarmupReadings(lane: .fast, now: now, readings: carried + [reading])
            let wholeSeries = BudgetPolicy.warmupEnd(
                lane: .fast, now: now, readings: Array(series.prefix(index + 1)), startedAt: t0)
            #expect(
                BudgetPolicy.warmupEnd(lane: .fast, now: now, readings: carried, startedAt: t0) == wholeSeries,
                "at \(now.timeIntervalSince(t0)) s")
            ends.append(wholeSeries)
        }
        #expect(ends.first == .some(nil))
        #expect(ends.last == .some(.stable))
        #expect(carried == readings([(1, 600), (23, 1_000), (24, 1_000), (25, 1_000)]))
    }

    @Test func aWarmingLeaseChargesTheLargerOfItsLanePlaceholderAndRunningPeak() {
        #expect(BudgetPolicy.chargeMb(lane: .fast, peakMb: nil, warming: true) == 2_048)
        #expect(BudgetPolicy.chargeMb(lane: .fast, peakMb: 1_000, warming: true) == 2_048)
        #expect(BudgetPolicy.chargeMb(lane: .fast, peakMb: 5_000, warming: true) == 5_000)
        #expect(BudgetPolicy.chargeMb(lane: .default, peakMb: 1_000, warming: true) == 2_048)
        #expect(BudgetPolicy.chargeMb(lane: .default, peakMb: 3_000, warming: true) == 3_000)
        #expect(BudgetPolicy.chargeMb(lane: .idle, peakMb: nil, warming: true) == 4_096)
    }

    @Test func aWarmedLeaseChargesItsRunningPeakEvenAfterItsReadingFalls() {
        #expect(BudgetPolicy.chargeMb(lane: .default, peakMb: 1_500, warming: false) == 1_500)
        #expect(BudgetPolicy.chargeMb(lane: .default, peakMb: nil, warming: false) == 0)
        #expect(
            BudgetLeaseMeter(lane: .default, peakMb: 5_000, readingMb: 100, warming: false).chargeMb == 5_000)
    }

    private func roomSample(occupiedMb: Int?) -> BudgetMachineSample {
        BudgetMachineSample(at: t0, occupiedMb: occupiedMb, physicalMb: 32_768)
    }

    private let roomLeases = [
        BudgetLeaseMeter(lane: .default, peakMb: 6_000, readingMb: 6_000, warming: false),
        BudgetLeaseMeter(lane: .idle, peakMb: 1_000, readingMb: 1_000, warming: true),
    ]

    @Test func thresholdIsTheClampedSharePercentOfPhysicalMemory() {
        #expect(BudgetPolicy.thresholdMb(physicalMb: 32_768, sharePercent: 75) == 24_576)
        #expect(BudgetPolicy.thresholdMb(physicalMb: 32_768, sharePercent: 10) == 3_276)
        #expect(BudgetPolicy.thresholdMb(physicalMb: 32_768, sharePercent: 95) == 31_129)
        #expect(BudgetPolicy.thresholdMb(physicalMb: 32_768, sharePercent: 5) == 3_276)
        #expect(BudgetPolicy.thresholdMb(physicalMb: 32_768, sharePercent: 200) == 31_129)
    }

    @Test func roomIsTheShareThresholdLessGovernedAndHeadroomIsOnlyAFigure() {
        let calm = BudgetPolicy.room(
            devServerMb: 1_500, leases: roomLeases, sample: roomSample(occupiedMb: 10_000), sharePercent: 75)
        #expect(
            calm
                == BudgetRoom(
                    governedMb: 11_596, headroomMb: 16_396, pendingMb: 3_096, roomMb: 12_980, thresholdMb: 24_576))

        let crowded = BudgetPolicy.room(
            devServerMb: 1_500, leases: roomLeases, sample: roomSample(occupiedMb: 25_000), sharePercent: 75)
        #expect(
            crowded
                == BudgetRoom(
                    governedMb: 11_596, headroomMb: 1_396, pendingMb: 3_096, roomMb: 12_980, thresholdMb: 24_576))

        let overOccupied = BudgetPolicy.room(
            devServerMb: 1_500, leases: roomLeases, sample: roomSample(occupiedMb: 40_000), sharePercent: 75)
        #expect(overOccupied.headroomMb == -13_604)
        #expect(overOccupied.roomMb == 12_980)

        let unread = BudgetPolicy.room(
            devServerMb: 1_500, leases: roomLeases, sample: roomSample(occupiedMb: nil), sharePercent: 75)
        #expect(
            unread
                == BudgetRoom(
                    governedMb: 11_596, headroomMb: nil, pendingMb: 3_096, roomMb: 12_980, thresholdMb: 24_576))
    }

    @Test func roomIsZeroAtTheThresholdAndNegativeOneMegabyteOver() {
        let atThreshold = BudgetPolicy.room(
            devServerMb: 24_576, leases: [], sample: roomSample(occupiedMb: nil), sharePercent: 75)
        #expect(atThreshold.roomMb == 0)

        let over = BudgetPolicy.room(
            devServerMb: 24_577, leases: [], sample: roomSample(occupiedMb: nil), sharePercent: 75)
        #expect(over.roomMb == -1)

        let under = BudgetPolicy.room(
            devServerMb: 24_575, leases: [], sample: roomSample(occupiedMb: nil), sharePercent: 75)
        #expect(under.roomMb == 1)
    }

    @Test func roomGoesNegativeWhenGovernedWorkPassesTheThreshold() {
        let room = BudgetPolicy.room(
            devServerMb: 20_000, leases: roomLeases, sample: roomSample(occupiedMb: 10_000), sharePercent: 75)
        #expect(room.roomMb == -5_520)
    }

    @Test func aLeaseWithNoReadingYetIsPendingItsWholeCharge() {
        let room = BudgetPolicy.room(
            devServerMb: 0,
            leases: [BudgetLeaseMeter(lane: .default, warming: true)],
            sample: roomSample(occupiedMb: 10_000),
            sharePercent: 75)
        #expect(room.pendingMb == 2_048)
        #expect(room.governedMb == 2_048)
    }

    @Test func aReadingAboveTheChargeAddsNoPending() {
        let room = BudgetPolicy.room(
            devServerMb: 0,
            leases: [BudgetLeaseMeter(lane: .fast, peakMb: 3_000, readingMb: 3_500, warming: false)],
            sample: roomSample(occupiedMb: 10_000),
            sharePercent: 75)
        #expect(room.pendingMb == 0)
    }

    @Test func roomClampsTheSharePercentToItsRange() {
        let room = BudgetPolicy.room(
            devServerMb: 0, leases: [], sample: roomSample(occupiedMb: nil), sharePercent: 200)
        #expect(room.thresholdMb == 31_129)
    }

    @Test func schedulerSignalsCombineTheSampleLatchesAndRoom() {
        let room = BudgetRoom(governedMb: 0, headroomMb: nil, pendingMb: 0, roomMb: 7_000, thresholdMb: 0)
        let sample = BudgetMachineSample(at: t0, freeDiskMb: 50_000, physicalMb: 32_768, pressureLevel: 2)
        let calm = BudgetSchedulerSignals(
            cpuLatch: BudgetCpuLatch(aboveSince: nil, isSpare: true),
            criticalLatch: .initial,
            room: room,
            sample: sample,
            signals: BudgetSignals(cpuIdlePercent: 80, hasRates: true, swapMbPerSecond: 4),
            swapLatch: .initial)
        #expect(
            calm
                == BudgetSchedulerSignals(
                    cpuIdlePercent: 80,
                    cpuSpare: true,
                    critical: false,
                    freeDiskMb: 50_000,
                    roomMb: 7_000,
                    swapMbPerSecond: 4,
                    swapping: false))

        let strained = BudgetSchedulerSignals(
            cpuLatch: .initial,
            criticalLatch: BudgetCriticalLatch(heldUntil: at(10), pressureLevel: 4, swapMbPerSecond: 200),
            room: room,
            sample: BudgetMachineSample(at: t0, physicalMb: 32_768, pressureLevel: 4),
            signals: BudgetSignals(cpuIdlePercent: 10, hasRates: true, swapMbPerSecond: 200),
            swapLatch: BudgetSwapLatch(isOn: true, lastOverAt: t0))
        #expect(
            strained
                == BudgetSchedulerSignals(
                    cpuIdlePercent: 10,
                    cpuSpare: false,
                    critical: true,
                    criticalPressureLevel: 4,
                    criticalSwapMbPerSecond: 200,
                    roomMb: 7_000,
                    swapMbPerSecond: 200,
                    swapping: true))
    }

    @Test func aQuietSampleInsideTheCriticalHoldKeepsCriticalOnWithTheFiringSamplesReadings() {
        let room = BudgetRoom(governedMb: 0, headroomMb: nil, pendingMb: 0, roomMb: 50_000, thresholdMb: 0)
        let fired = BudgetCriticalLatch.initial.advanced(pressureLevel: 1, swapMbPerSecond: 180, at: at(0))
        let held = fired.advanced(pressureLevel: 1, swapMbPerSecond: 3, at: at(4))

        let signals = BudgetSchedulerSignals(
            cpuLatch: .initial, criticalLatch: held, room: room,
            sample: BudgetMachineSample(at: at(4), physicalMb: 32_768, pressureLevel: 1),
            signals: BudgetSignals(swapMbPerSecond: 3), swapLatch: .initial)
        #expect(signals.critical)
        #expect(signals.swapMbPerSecond == 3)

        let result = run(queue: [waiter("w", .fast)], signals: signals)
        #expect(result.admissions.isEmpty)
        #expect(
            result.waiting["w"] == BudgetWaitReason(pressureLevel: 1, reason: .critical, swapMbPerSecond: 180))
    }

    @Test func schedulerSignalsReadCriticalFromTheLatchNotFromTheSampleAlone() {
        let room = BudgetRoom(governedMb: 0, headroomMb: nil, pendingMb: 0, roomMb: 7_000, thresholdMb: 0)
        let released = BudgetSchedulerSignals(
            cpuLatch: .initial, criticalLatch: .initial, room: room,
            sample: BudgetMachineSample(at: at(4), physicalMb: 32_768, pressureLevel: 4),
            signals: BudgetSignals(swapMbPerSecond: 200), swapLatch: .initial)
        #expect(!released.critical)
    }

    @Test func aSampleWithNoCpuReadingCountsAsSpareForThatSampleOnly() {
        let room = BudgetRoom(governedMb: 0, headroomMb: nil, pendingMb: 0, roomMb: 7_000, thresholdMb: 0)
        let sample = BudgetMachineSample(at: t0, physicalMb: 32_768)
        let counting = BudgetCpuLatch(aboveSince: at(-10), isSpare: false)

        let unread = BudgetSchedulerSignals(
            cpuLatch: counting, criticalLatch: .initial, room: room, sample: sample, signals: BudgetSignals(),
            swapLatch: .initial)
        #expect(unread.cpuSpare)

        let read = BudgetSchedulerSignals(
            cpuLatch: counting, criticalLatch: .initial, room: room, sample: sample,
            signals: BudgetSignals(cpuIdlePercent: 10), swapLatch: .initial)
        #expect(!read.cpuSpare)
    }

    @Test func everyLaneAdmitsWhenNoGateIsClosedAndRoomCoversItsPlaceholder() {
        for lane in BudgetLane.allCases {
            let placeholder = BudgetPolicy.tuning(for: lane).placeholderMb
            let result = run(
                queue: [waiter("w", lane)], signals: BudgetSchedulerSignals(roomMb: placeholder))
            #expect(result.admissions == [BudgetAdmission(lane: lane, waiterId: "w")])
            #expect(result.waiting.isEmpty)
        }
    }

    @Test func theRoomGateBlocksALaneJustBelowItsPlaceholderAndAdmitsAtIt() {
        for lane in BudgetLane.allCases {
            let placeholder = BudgetPolicy.tuning(for: lane).placeholderMb
            let blocked = run(
                queue: [waiter("w", lane)], signals: BudgetSchedulerSignals(roomMb: placeholder - 1))
            #expect(blocked.admissions.isEmpty)
            #expect(
                blocked.waiting["w"] == BudgetWaitReason(reason: .room, roomMb: placeholder - 1))
        }
    }

    @Test func theCriticalGateBlocksEveryLaneEvenWithNoLeaseLive() {
        for lane in BudgetLane.allCases {
            for liveLeaseCount in [1, 0] {
                let result = run(
                    liveLeaseCount: liveLeaseCount,
                    queue: [waiter("w", lane)],
                    signals: BudgetSchedulerSignals(
                        critical: true, criticalPressureLevel: 4, criticalSwapMbPerSecond: 12, roomMb: 50_000,
                        swapMbPerSecond: 3))
                #expect(result.admissions.isEmpty)
                #expect(
                    result.waiting["w"]
                        == BudgetWaitReason(pressureLevel: 4, reason: .critical, swapMbPerSecond: 12))
            }
        }
    }

    @Test func theDiskGateBlocksBelowTheFloorWhileALeaseIsLiveAndAdmitsAtIt() {
        for lane in BudgetLane.allCases {
            let blocked = run(
                queue: [waiter("w", lane)],
                signals: BudgetSchedulerSignals(freeDiskMb: 10_239, roomMb: 50_000))
            #expect(blocked.admissions.isEmpty)
            #expect(blocked.waiting["w"] == BudgetWaitReason(freeDiskMb: 10_239, reason: .diskLow))

            let atFloor = run(
                queue: [waiter("w", lane)],
                signals: BudgetSchedulerSignals(freeDiskMb: 10_240, roomMb: 50_000))
            #expect(atFloor.admissions.count == 1)

            let unread = run(
                queue: [waiter("w", lane)], signals: BudgetSchedulerSignals(freeDiskMb: nil, roomMb: 50_000))
            #expect(unread.admissions.count == 1)
        }
    }

    @Test func theSwappingGateBlocksDefaultAndIdleButNotFast() {
        let swapping = BudgetSchedulerSignals(roomMb: 50_000, swapMbPerSecond: 35.5, swapping: true)
        #expect(run(queue: [waiter("w", .fast)], signals: swapping).admissions.count == 1)

        for lane in [BudgetLane.default, .idle] {
            let result = run(queue: [waiter("w", lane)], signals: swapping)
            #expect(result.admissions.isEmpty)
            #expect(result.waiting["w"] == BudgetWaitReason(reason: .swapping, swapMbPerSecond: 35.5))
        }
    }

    @Test func theSpareCpuGateBlocksOnlyTheIdleLane() {
        let busy = BudgetSchedulerSignals(cpuIdlePercent: 12.5, cpuSpare: false, roomMb: 50_000)
        #expect(run(queue: [waiter("f", .fast)], signals: busy).admissions.count == 1)
        #expect(run(queue: [waiter("d", .default)], signals: busy).admissions.count == 1)

        let idle = run(queue: [waiter("i", .idle)], signals: busy)
        #expect(idle.admissions.isEmpty)
        #expect(idle.waiting["i"] == BudgetWaitReason(cpuIdlePercent: 12.5, reason: .cpuBusy))
    }

    @Test func lanesAdmitInStrictPriorityOrderWhateverTheArrivalOrder() {
        let result = run(
            queue: [waiter("idle", .idle), waiter("default", .default), waiter("fast", .fast)],
            signals: BudgetSchedulerSignals(roomMb: 50_000))
        #expect(result.admissions.map(\.waiterId) == ["fast", "default", "idle"])
    }

    @Test func aLaneAdmitsInArrivalOrderUntilRoomRunsOut() {
        let result = run(
            queue: [waiter("a", .default), waiter("b", .default), waiter("c", .default)],
            signals: BudgetSchedulerSignals(roomMb: 5_000))
        #expect(result.admissions.map(\.waiterId) == ["a", "b"])
        #expect(result.waiting == ["c": BudgetWaitReason(reason: .room, roomMb: 904)])
    }

    @Test func eachAdmissionSubtractsItsPlaceholderSoOneRoomIsNeverSpentTwice() {
        let result = run(
            queue: [waiter("a", .fast), waiter("b", .fast)], signals: BudgetSchedulerSignals(roomMb: 3_000))
        #expect(result.admissions.map(\.waiterId) == ["a"])
        #expect(result.waiting == ["b": BudgetWaitReason(reason: .room, roomMb: 952)])

        let mixed = run(
            queue: [waiter("f", .fast), waiter("d", .default)], signals: BudgetSchedulerSignals(roomMb: 4_000))
        #expect(mixed.admissions.map(\.waiterId) == ["f"])
        #expect(mixed.waiting == ["d": BudgetWaitReason(reason: .room, roomMb: 1_952)])
    }

    @Test func aHeadBlockedByItsOwnGateKeepsTheWaitersBehindItWaiting() {
        let result = run(
            queue: [waiter("f1", .fast), waiter("f2", .fast), waiter("d", .default)],
            signals: BudgetSchedulerSignals(roomMb: 1_000))
        #expect(result.admissions.isEmpty)
        #expect(
            result.waiting == [
                "d": BudgetWaitReason(reason: .room, roomMb: 1_000),
                "f1": BudgetWaitReason(reason: .room, roomMb: 1_000),
                "f2": BudgetWaitReason(reason: .room, roomMb: 1_000),
            ])
    }

    @Test func aLoneRunPassesRoomSwappingSpareCpuAndTheDiskFloor() {
        let strained = BudgetSchedulerSignals(
            cpuSpare: false, freeDiskMb: 500, roomMb: -2_000, swapMbPerSecond: 60, swapping: true)
        for lane in BudgetLane.allCases {
            let result = run(liveLeaseCount: 0, queue: [waiter("w", lane)], signals: strained)
            #expect(result.admissions == [BudgetAdmission(lane: lane, waiterId: "w")])
        }
    }

    @Test func theLoneRunExceptionGoesToTheHighestPriorityHeadAndEndsOnceItIsAdmitted() {
        let strained = BudgetSchedulerSignals(cpuSpare: false, roomMb: 0)
        let ordered = run(
            liveLeaseCount: 0, queue: [waiter("i", .idle), waiter("d", .default)], signals: strained)
        #expect(ordered.admissions.map(\.waiterId) == ["d"])
        #expect(ordered.waiting["i"] == BudgetWaitReason(reason: .room, roomMb: -2_048))

        let same = run(
            liveLeaseCount: 0, queue: [waiter("a", .fast), waiter("b", .fast)], signals: strained)
        #expect(same.admissions.map(\.waiterId) == ["a"])
        #expect(same.waiting["b"] == BudgetWaitReason(reason: .room, roomMb: -2_048))
    }

    @Test func aPassOnASampleWithNoRatesAdmitsOnlyTheLoneRun() {
        let unrated = BudgetSchedulerSignals(hasRates: false, roomMb: 50_000)
        let queue = [waiter("a", .fast), waiter("b", .fast), waiter("c", .default)]

        let lone = run(liveLeaseCount: 0, queue: queue, signals: unrated)
        #expect(lone.admissions == [BudgetAdmission(lane: .fast, waiterId: "a")])
        #expect(
            lone.waiting == [
                "b": BudgetWaitReason(reason: .turn),
                "c": BudgetWaitReason(reason: .turn),
            ])

        let live = run(liveLeaseCount: 1, queue: queue, signals: unrated)
        #expect(live.admissions.isEmpty)
        #expect(
            live.waiting == [
                "a": BudgetWaitReason(reason: .turn),
                "b": BudgetWaitReason(reason: .turn),
                "c": BudgetWaitReason(reason: .turn),
            ])

        let rated = run(liveLeaseCount: 1, queue: queue, signals: BudgetSchedulerSignals(roomMb: 50_000))
        #expect(rated.admissions.map(\.waiterId) == ["a", "b", "c"])
    }

    @Test func aClosedGateStillNamesItselfOnASampleWithNoRates() {
        let unrated = BudgetSchedulerSignals(hasRates: false, roomMb: 100)
        let result = run(liveLeaseCount: 1, queue: [waiter("a", .default)], signals: unrated)
        #expect(result.admissions.isEmpty)
        #expect(result.waiting["a"] == BudgetWaitReason(reason: .room, roomMb: 100))
    }

    @Test func aDefaultHeadWaitingTheAgingWindowGoesBeforeFast() {
        let signals = BudgetSchedulerSignals(roomMb: 3_000)

        let notYet = run(
            queue: [waiter("f", .fast), waiter("d", .default, queuedAt: at(-179.9))], signals: signals)
        #expect(notYet.admissions.map(\.waiterId) == ["f"])

        let aged = run(
            queue: [waiter("f", .fast), waiter("d", .default, queuedAt: at(-180))], signals: signals)
        #expect(aged.admissions.map(\.waiterId) == ["d"])
        #expect(aged.waiting["f"] == BudgetWaitReason(reason: .room, roomMb: 952))
    }

    @Test func agingAppliesToTheDefaultLaneOnly() {
        let result = run(
            queue: [waiter("i", .idle, queuedAt: at(-1_000)), waiter("f", .fast)],
            signals: BudgetSchedulerSignals(roomMb: 5_000))
        #expect(result.admissions.map(\.waiterId) == ["f"])
    }

    @Test func anAgedDefaultHeadBlockedOnlyBySwappingStillLetsFastBeEvaluated() {
        let swapping = BudgetSchedulerSignals(roomMb: 50_000, swapMbPerSecond: 40, swapping: true)
        let result = run(
            queue: [waiter("d", .default, queuedAt: at(-400)), waiter("f", .fast), waiter("i", .idle)],
            signals: swapping)
        #expect(result.admissions.map(\.waiterId) == ["f"])
        #expect(result.waiting["d"] == BudgetWaitReason(reason: .swapping, swapMbPerSecond: 40))
        #expect(result.waiting["i"] == BudgetWaitReason(reason: .swapping, swapMbPerSecond: 40))
    }

    @Test func anAgedDefaultHeadBlockedBySwappingAndRoomLeavesFastWaitingOnTheSameRoom() {
        let result = run(
            queue: [waiter("d", .default, queuedAt: at(-400)), waiter("f", .fast)],
            signals: BudgetSchedulerSignals(roomMb: 1_000, swapping: true))
        #expect(result.admissions.isEmpty)
        #expect(result.waiting["d"] == BudgetWaitReason(reason: .room, roomMb: 1_000))
        #expect(result.waiting["f"] == BudgetWaitReason(reason: .room, roomMb: 1_000))
    }

    @Test func anAgedDefaultHeadStillMeetsTheCriticalGate() {
        let result = run(
            queue: [waiter("d", .default, queuedAt: at(-400)), waiter("f", .fast)],
            signals: BudgetSchedulerSignals(critical: true, criticalPressureLevel: 4, roomMb: 50_000))
        #expect(result.admissions.isEmpty)
    }

    @Test func anAgedDefaultHeadBlockedOnlyBySwappingTakesTheLoneRunException() {
        let result = run(
            liveLeaseCount: 0,
            queue: [waiter("f", .fast), waiter("d", .default, queuedAt: at(-400))],
            signals: BudgetSchedulerSignals(roomMb: 50_000, swapping: true))
        #expect(result.admissions.map(\.waiterId) == ["d", "f"])
    }

    @Test func waitingReasonsCarryOnlyTheReadingsBehindEachReason() {
        let signals = BudgetSchedulerSignals(
            cpuIdlePercent: 11.5, cpuSpare: false, critical: true, criticalPressureLevel: 4,
            criticalSwapMbPerSecond: 190, freeDiskMb: 9_000, roomMb: 100, swapMbPerSecond: 190, swapping: true)
        #expect(
            run(queue: [waiter("w", .idle)], signals: signals).waiting["w"]
                == BudgetWaitReason(pressureLevel: 4, reason: .critical, swapMbPerSecond: 190))

        var next = signals
        next.critical = false
        #expect(
            run(queue: [waiter("w", .idle)], signals: next).waiting["w"]
                == BudgetWaitReason(freeDiskMb: 9_000, reason: .diskLow))
        next.freeDiskMb = nil
        #expect(
            run(queue: [waiter("w", .idle)], signals: next).waiting["w"]
                == BudgetWaitReason(reason: .room, roomMb: 100))
        next.roomMb = 50_000
        #expect(
            run(queue: [waiter("w", .idle)], signals: next).waiting["w"]
                == BudgetWaitReason(reason: .swapping, swapMbPerSecond: 190))
        next.swapping = false
        #expect(
            run(queue: [waiter("w", .idle)], signals: next).waiting["w"]
                == BudgetWaitReason(cpuIdlePercent: 11.5, reason: .cpuBusy))
    }

    @Test func anEmptyQueueSchedulesNothing() {
        #expect(run(queue: [], signals: BudgetSchedulerSignals(roomMb: 50_000)) == BudgetScheduleResult(admissions: []))
    }

    @Test func bypassAndLeasedEnvironmentCarryTheLeaseKey() {
        #expect(BudgetPolicy.shouldBypass(environment: ["DIRECTA_BUDGET_LEASE": "abc"]))
        #expect(BudgetPolicy.shouldBypass(environment: ["CI": "1"]))
        #expect(!BudgetPolicy.shouldBypass(environment: ["DIRECTA_BUDGET_LEASE": "", "CI": ""]))
        #expect(!BudgetPolicy.shouldBypass(environment: [:]))
        #expect(
            BudgetPolicy.leasedEnvironment(inherited: ["PATH": "/usr/bin"], leaseId: "l1")
                == ["DIRECTA_BUDGET_LEASE": "l1", "PATH": "/usr/bin"])
    }

    @Test func numbersAndAgesFormatForPeople() {
        #expect(BudgetPolicy.formatAge(seconds: 65) == "1m 5s")
        #expect(BudgetPolicy.formatAge(seconds: 9.9) == "9s")
        #expect(BudgetPolicy.formatAge(seconds: -3) == "0s")
        #expect(BudgetPolicy.formatGb(mb: 8_192) == "8")
        #expect(BudgetPolicy.formatGb(mb: 9_216) == "9")
        #expect(BudgetPolicy.formatGb(mb: 11_596) == "11.3")
        #expect(BudgetPolicy.formatTenths(3) == "3.0")
        #expect(BudgetPolicy.formatTenths(33.33) == "33.3")
        #expect(BudgetPolicy.formatTenths(-0.5) == "-0.5")
    }

    private func waitingEvent(
        lane: BudgetLane = .default,
        leases: [BudgetLeaseInfo] = [],
        registeredCheckout: Bool? = nil,
        why: BudgetWaitReason
    ) -> BudgetWaitingEvent {
        BudgetWaitingEvent(
            lane: lane, leases: leases, now: t0, registeredCheckout: registeredCheckout, why: why)
    }

    @Test func waitLineNamesTheLaneLeasesStoppedHeadAndSanitizesControlCharacters() {
        let event = BudgetWaitingEvent(
            head: BudgetWaiterInfo(
                checkout: "/Users/me/code/app",
                kind: "browser",
                label: "pnpm\u{001B}[31m test\n",
                lane: .fast,
                pid: 4321,
                queuedAt: at(-90),
                stopped: true,
                waiterId: "w-head"),
            lane: .default,
            leases: [
                BudgetLeaseInfo(
                    chargeMb: 2_048,
                    checkout: "/Users/me/code/pirl",
                    kind: "typecheck",
                    label: "pnpm typecheck",
                    lane: .fast,
                    leaseId: "l1",
                    pid: 1111,
                    startedAt: at(-65),
                    warming: true)
            ],
            now: t0,
            why: BudgetWaitReason(reason: .turn))
        #expect(
            BudgetWaitLine.format(kind: "test", label: "pnpm test", event: event)
                == #"directa budget: waiting to run test "pnpm test" (default lane): another run is first in line. Live leases: typecheck in pirl (age 1m 5s, 2048 MB, warming). First in line: browser "pnpm test" (pid 4321, fast lane, stopped). A stopped run holds the line: resume it with fg or end it with kill 4321 then kill -CONT 4321. Nothing to do: this run starts by itself when it can."#
        )
    }

    @Test func waitLineExplainsEachReasonWithItsReadings() {
        let tail = #" Live leases: none. Nothing to do: this run starts by itself when it can."#
        let cases: [(BudgetLane, BudgetWaitReason, String)] = [
            (
                .fast, BudgetWaitReason(reason: .room, roomMb: 952),
                #"directa budget: waiting to run test "t" (fast lane): 952 MB of room is left for new runs, and the fast lane needs 2048 MB."#
            ),
            (
                .default, BudgetWaitReason(reason: .room, roomMb: -300),
                #"directa budget: waiting to run test "t" (default lane): 0 MB of room is left for new runs, and the default lane needs 2048 MB."#
            ),
            (
                .idle, BudgetWaitReason(reason: .swapping, swapMbPerSecond: 35.5),
                #"directa budget: waiting to run test "t" (idle lane): the Mac is swapping (35.5 MB/s), and this lane waits until swap traffic stays quiet for 30 seconds."#
            ),
            (
                .default, BudgetWaitReason(reason: .swapping),
                #"directa budget: waiting to run test "t" (default lane): the Mac is swapping, and this lane waits until swap traffic stays quiet for 30 seconds."#
            ),
            (
                .idle, BudgetWaitReason(cpuIdlePercent: 12.3, reason: .cpuBusy),
                #"directa budget: waiting to run test "t" (idle lane): CPU is not spare (12.3% idle), and idle runs wait until it stays above 25% idle for 30 seconds."#
            ),
            (
                .idle, BudgetWaitReason(reason: .cpuBusy),
                #"directa budget: waiting to run test "t" (idle lane): CPU is not spare (busy), and idle runs wait until it stays above 25% idle for 30 seconds."#
            ),
            (
                .fast, BudgetWaitReason(pressureLevel: 4, reason: .critical),
                #"directa budget: waiting to run test "t" (fast lane): memory pressure is critical, so every run waits, a lone run too."#
            ),
            (
                .fast, BudgetWaitReason(pressureLevel: 2, reason: .critical, swapMbPerSecond: 180),
                #"directa budget: waiting to run test "t" (fast lane): swap traffic is 180.0 MB/s, over the 150 MB/s limit, so every run waits, a lone run too."#
            ),
            (
                .default, BudgetWaitReason(freeDiskMb: 9_216, reason: .diskLow),
                #"directa budget: waiting to run test "t" (default lane): free disk is 9 GB, under the 10 GB floor, while other runs hold leases."#
            ),
        ]
        for (lane, why, head) in cases {
            #expect(
                BudgetWaitLine.format(kind: "test", label: "t", event: waitingEvent(lane: lane, why: why))
                    == head + tail)
        }
    }

    @Test func diskLowWaitLineIncludesCleanupHintOnlyForRegisteredProjects() {
        let why = BudgetWaitReason(freeDiskMb: 9_216, reason: .diskLow)
        let registered = BudgetWaitLine.format(
            kind: "guardrails", label: "pnpm guardrails",
            event: waitingEvent(registeredCheckout: true, why: why))
        #expect(
            registered
                == #"directa budget: waiting to run guardrails "pnpm guardrails" (default lane): free disk is 9 GB, under the 10 GB floor, while other runs hold leases. Live leases: none. Low disk: free space within this project (remove finished worktrees or rebuildable build/test caches, or run directa doctor --fix). This run starts by itself once free disk rises above 10 GB."#
        )

        let unregistered = BudgetWaitLine.format(
            kind: "guardrails", label: "pnpm guardrails",
            event: waitingEvent(registeredCheckout: nil, why: why))
        #expect(
            unregistered
                == #"directa budget: waiting to run guardrails "pnpm guardrails" (default lane): free disk is 9 GB, under the 10 GB floor, while other runs hold leases. Live leases: none. Nothing to do: this run starts by itself when it can."#
        )
    }

    @Test func waitLineJoinsWarmedAndWarmingLeasesAndNamesAHeadThatIsNotStopped() {
        let event = BudgetWaitingEvent(
            head: BudgetWaiterInfo(
                checkout: "/Users/me/code/app",
                kind: "browser",
                label: "e2e",
                lane: .fast,
                pid: 4321,
                queuedAt: at(-90),
                stopped: false,
                waiterId: "w-head"),
            lane: .idle,
            leases: [
                BudgetLeaseInfo(
                    chargeMb: 3_000, checkout: "/Users/me/code/pirl", kind: "typecheck", label: "pnpm typecheck",
                    lane: .default, leaseId: "l1", peakMb: 3_000, pid: 1111, startedAt: at(-65), warming: false),
                BudgetLeaseInfo(
                    chargeMb: 2_048, checkout: "/Users/me/code/app", kind: "build", label: "pnpm build",
                    lane: .fast, leaseId: "l2", pid: 2222, startedAt: at(-10), warming: true),
            ],
            now: t0,
            why: BudgetWaitReason(reason: .room, roomMb: 1_500))
        #expect(
            BudgetWaitLine.format(kind: "test", label: "t", event: event)
                == #"directa budget: waiting to run test "t" (idle lane): 1500 MB of room is left for new runs, and the idle lane needs 4096 MB. Live leases: typecheck in pirl (age 1m 5s, 3000 MB); build in app (age 10s, 2048 MB, warming). First in line: browser "e2e" (pid 4321, fast lane). Nothing to do: this run starts by itself when it can."#
        )
    }

    @Test func statusFormatterRendersAQuietMachineWithEveryFigureInRange() {
        let status = BudgetStatusResult(
            cpuIdlePercent: 40,
            cpuSpare: false,
            critical: false,
            devServerMb: 512,
            freeDiskMb: 10_240,
            governedMb: 4_096,
            leases: [
                BudgetLeaseInfo(
                    chargeMb: 0, checkout: "/tmp/app", kind: "test", label: "warmed", lane: .default,
                    leaseId: "l1", pid: 100, startedAt: at(-65), warming: false),
                BudgetLeaseInfo(
                    chargeMb: 2_048, checkout: "/tmp/app", kind: "build", label: "warming", lane: .fast,
                    leaseId: "l2", pid: 101, startedAt: at(-10), warming: true),
            ],
            occupiedMb: 16_384,
            pendingMb: 0,
            physicalMb: 32_768,
            pressureLevel: 1,
            queue: [
                BudgetWaiterInfo(
                    checkout: "/tmp/app", kind: "browser", label: "e2e", lane: .fast, pid: 200,
                    queuedAt: at(-5), waiterId: "w1")
            ],
            roomMb: -500,
            sampledAt: t0,
            sharePercent: 50,
            swapMbPerSecond: 12.34,
            swapping: false,
            thresholdMb: 16_384)
        #expect(
            BudgetStatusFormatter.format(status, now: t0)
                == """
                Memory: 16 of 32 GB in use · pressure normal
                Governed: 4 of 16 GB (50% of RAM) · 0.5 GB dev servers · 0 GB pending · room 0 GB
                Load: swap 12.3 MB/s · CPU 40.0% idle
                Disk: 10 GB free
                Leases (2):
                  test "warmed" · app · default · pid 100 · age 1m 5s · 0 MB charged
                  build "warming" · app · fast · pid 101 · age 10s · 2048 MB charged [warming]
                Queue (1):
                  #1 browser "e2e" · app · fast · pid 200 · waiting 5s
                """)
    }

    @Test func statusFormatterRendersEveryFigureLeaseAndWaiter() {
        let status = BudgetStatusResult(
            cpuIdlePercent: 75,
            cpuSpare: true,
            critical: false,
            devServerMb: 1_500,
            freeDiskMb: 8_192,
            governedMb: 11_596,
            headroomMb: 16_396,
            leases: [
                BudgetLeaseInfo(
                    chargeMb: 2_048, checkout: "/tmp/app", kind: "test", label: "unit\n", lane: .default,
                    leaseId: "l1", peakMb: 1_500, pid: 100, startedAt: at(-10), warming: true)
            ],
            occupiedMb: 21_000,
            pendingMb: 3_096,
            physicalMb: 32_768,
            pressureLevel: 2,
            queue: [
                BudgetWaiterInfo(
                    checkout: "/tmp/app", kind: "browser", label: "e2e", lane: .fast, pid: 200,
                    queuedAt: at(-5), stopped: true, waiterId: "w1")
            ],
            roomMb: 12_980,
            sampledAt: t0,
            sharePercent: 75,
            swapMbPerSecond: 3,
            swapping: true,
            thresholdMb: 24_576)
        #expect(
            BudgetStatusFormatter.format(status, now: t0)
                == """
                Memory: 20.5 of 32 GB in use · pressure warning
                Governed: 11.3 of 24 GB (75% of RAM) · 1.4 GB dev servers · 3 GB pending · room 12.6 GB
                Load: swap 3.0 MB/s · CPU 75.0% idle · swapping, cpu spare
                Disk: 8 GB free (low: prune finished worktrees/caches in this project or run directa doctor --fix)
                Leases (1):
                  test "unit" · app · default · pid 100 · age 10s · 2048 MB charged, peak 1500 MB [warming]
                Queue (1):
                  #1 browser "e2e" · app · fast · pid 200 · waiting 5s [stopped]
                """)
    }

    @Test func statusFormatterNamesUnreadableFiguresAndEmptyTables() {
        let status = BudgetStatusResult(
            cpuSpare: false,
            critical: true,
            devServerMb: 0,
            governedMb: 0,
            leases: [],
            pendingMb: 0,
            physicalMb: 32_768,
            queue: [],
            roomMb: 24_576,
            sampledAt: t0,
            sharePercent: 75,
            swapping: false,
            thresholdMb: 24_576)
        #expect(
            BudgetStatusFormatter.format(status, now: t0)
                == """
                Memory: 32 GB installed, use unreadable · pressure unreadable
                Governed: 0 of 24 GB (75% of RAM) · 0 GB dev servers · 0 GB pending · room 24 GB
                Load: swap unmeasured · CPU unmeasured · critical
                Disk: unreadable
                Leases: none
                Queue: empty
                """)
    }
}
