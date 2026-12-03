import DirectaKit
import Foundation
import os

public final class StatusChangeSignal: Sendable {
    private struct Waiter {
        let continuation: CheckedContinuation<AwaitChangeResult, Never>
        let timer: Task<Void, Never>
    }

    private struct State {
        var generation: UInt64 = 0
        var nextWaiterID: UInt64 = 0
        var waiters: [UInt64: Waiter] = [:]
    }

    public static let maxWaitSeconds: Double = 60

    private let bootID = UUID().uuidString
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    static func clampedWaitSeconds(_ seconds: Double) -> Double {
        min(ServerSupervisor.boundedTimeoutSeconds(seconds), maxWaitSeconds)
    }

    public var token: String {
        state.withLock { token(generation: $0.generation) }
    }

    public func bump() {
        let (released, generation) = state.withLock { state -> ([Waiter], UInt64) in
            state.generation &+= 1
            let released = Array(state.waiters.values)
            state.waiters.removeAll()
            return (released, state.generation)
        }
        guard !released.isEmpty else { return }

        let current = token(generation: generation)
        for waiter in released {
            waiter.timer.cancel()
            waiter.continuation.resume(returning: AwaitChangeResult(changed: true, token: current))
        }
    }

    public func wait(after: String?, timeoutSeconds: Double) async -> AwaitChangeResult {
        let deadline = ContinuousClock.now.advanced(by: .seconds(Self.clampedWaitSeconds(timeoutSeconds)))
        let id = state.withLock { state -> UInt64 in
            state.nextWaiterID &+= 1
            return state.nextWaiterID
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate = state.withLock { state -> AwaitChangeResult? in
                    let current = token(generation: state.generation)
                    guard after == current else { return AwaitChangeResult(changed: true, token: current) }
                    guard !Task.isCancelled else { return AwaitChangeResult(changed: false, token: current) }
                    let timer = Task {
                        do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                        expire(waiter: id)
                    }
                    state.waiters[id] = Waiter(continuation: continuation, timer: timer)
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        } onCancel: {
            expire(waiter: id)
        }
    }

    private func expire(waiter id: UInt64) {
        let (waiter, generation) = state.withLock { state -> (Waiter?, UInt64) in
            (state.waiters.removeValue(forKey: id), state.generation)
        }
        waiter?.timer.cancel()
        waiter?.continuation.resume(returning: AwaitChangeResult(changed: false, token: token(generation: generation)))
    }

    private func token(generation: UInt64) -> String {
        "\(bootID)-\(generation)"
    }
}
