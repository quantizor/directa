import Foundation
import os

/** System sleep awareness shared by every health monitor. Probes pause during
    sleep, and failures inside the wake grace window are ignored so lid-open does
    not flap every server unhealthy while they shake themselves awake. */
public final class PowerState: Sendable {
    public static let shared = PowerState()

    private struct State {
        var asleep = false
        var wakeGraceUntil: ContinuousClock.Instant?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public var isAsleep: Bool {
        state.withLock { $0.asleep }
    }

    public func recordSleep() {
        state.withLock { $0.asleep = true }
    }

    public func recordWake(graceSeconds: Double = 10) {
        let until = ContinuousClock.now.advanced(by: .seconds(graceSeconds))
        state.withLock {
            $0.asleep = false
            $0.wakeGraceUntil = until
        }
    }

    /** How the health loop should treat this moment. */
    public func probePolicy() -> ProbePolicy {
        let now = ContinuousClock.now
        return state.withLock { state in
            if state.asleep { return .skip }
            if let until = state.wakeGraceUntil {
                if now < until { return .ignoreFailures }
                state.wakeGraceUntil = nil
            }
            return .normal
        }
    }

    public enum ProbePolicy: Equatable, Sendable {
        case ignoreFailures
        case normal
        case skip
    }
}
